import Foundation
import MBookDomain
import MBookLibrary
import MBookReader
import Observation

/// Сложность книг на иностранном языке для читателя (ADR-087). Один на приложение:
/// полка, карточка книги, «Хочу прочитать» и умные полки iPhone, iPad и Mac смотрят
/// в одно место. Считает в фоне, по книге за раз: профиль текста — один раз на файл
/// (дорого: книга открывается и разбирается без вёрстки), оценка для читателя —
/// заново при смене уровня или знакомых слов (дёшево: по профилю с диска).
@MainActor
@Observable
public final class BookDifficultyCenter {
    public static let shared = BookDifficultyCenter()

    /// Сложность сменилась: умные полки пересчитывают отбор.
    public static let didChange = Notification.Name("MBookBookDifficultyDidChange")
    /// Метка сложности на обложках полки — по желанию, выключена по умолчанию.
    public static let shelfBadgeKey = "difficulty.shelfBadge"

    public enum State: Equatable {
        /// Родной язык, нет частотного списка, нет текста (скан, комикс, аудио).
        case unavailable
        case pending
        case ready(BookDifficulty)
    }

    /// Книга → оценка.
    public private(set) var results: [UUID: BookDifficulty] = [:]
    public private(set) var unavailable: Set<UUID> = []
    /// Какую книгу сейчас разбирают.
    public private(set) var working: UUID?
    public private(set) var level: WordWiseLevel
    /// Слова словарика по языкам — «уже в словарике» в карточке.
    public private(set) var knowledge = KnownVocabulary()

    @ObservationIgnored private let cache: BookDifficultyCache
    @ObservationIgnored private var summaries: [String: BookDifficultyCache.Summary]
    @ObservationIgnored private var store: LibraryStore?
    @ObservationIgnored private var books: [BookRecord] = []
    @ObservationIgnored private var priority: UUID?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var isDirty = false
    @ObservationIgnored private var knowledgeIsStale = true
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var refreshTask: Task<Void, Never>?

    init(cache: BookDifficultyCache = BookDifficultyCache()) {
        self.cache = cache
        summaries = cache.summaries()
        level = WordWiseSettings.sharedLevel()
        let center = NotificationCenter.default
        for name in [WordWiseKnown.didChange, WordWiseSettings.levelDidChange, .syncDidUpdateBook] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.readerChanged() }
            })
        }
    }

    /// Сложность книги для умных полок.
    public var verdicts: [UUID: ReadingDifficulty] { results.mapValues(\.verdict) }

    public func state(for record: BookRecord) -> State {
        if let result = results[record.id] { return .ready(result) }
        if unavailable.contains(record.id) || !Self.isCandidate(record) { return .unavailable }
        return .pending
    }

    /// Оценка книги полки по хешу файла — для «Хочу прочитать».
    public func difficulty(hash: String) -> BookDifficulty? {
        guard let record = books.first(where: { $0.contentHash == hash }) else { return nil }
        return results[record.id]
    }

    public func isInVocabulary(_ word: BookDifficulty.Word, language: String) -> Bool {
        knowledge.inVocabulary[language]?.contains(word.id) ?? false
            || knowledge.inVocabulary[language]?.contains(WordWiseKey.make(word.surface)) ?? false
    }

    /// Книга, которую стоит разбирать: есть текст, файл на месте, язык не родной (если известен).
    static func isCandidate(_ record: BookRecord) -> Bool {
        guard BookPlainText.isSupported(record), !record.isOffloaded else { return false }
        if let language = record.language, !language.isEmpty {
            if InterlinearSettings.sameLanguage(language, InterlinearSettings.readerLanguage) { return false }
            if !WordFrequency.isSupported(language) { return false }
        }
        return true
    }

    // MARK: - Входы

    /// Полка обновилась: новые книги — в очередь.
    public func sync(store: LibraryStore, books: [BookRecord]) {
        self.store = store
        let changed = books.map { "\($0.id)\($0.contentHash)\($0.language ?? "")" }
            != self.books.map { "\($0.id)\($0.contentHash)\($0.language ?? "")" }
        self.books = books
        guard changed else { return }
        let ids = Set(books.map(\.id))
        results = results.filter { ids.contains($0.key) }
        unavailable = unavailable.filter { ids.contains($0) }
        start()
    }

    /// Открыли карточку книги: её — первой.
    public func prioritize(_ record: BookRecord, store: LibraryStore) {
        self.store = store
        if !books.contains(where: { $0.id == record.id }) { books.append(record) }
        guard results[record.id] == nil, !unavailable.contains(record.id) else { return }
        priority = record.id
        start()
    }

    public func setLevel(_ level: WordWiseLevel) {
        guard level != self.level else { return }
        WordWiseSettings.setSharedLevel(level)
    }

    /// Уровень, «знаю» или словарик изменились — пересчитать оценки (по профилям, дёшево).
    /// С задержкой: пачка правок словарика — один пересчёт.
    private func readerChanged() {
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, let self else { return }
            self.level = WordWiseSettings.sharedLevel()
            self.knowledgeIsStale = true
            self.start()
        }
    }

    // MARK: - Действия из карточки

    /// «Знаю»: слово знакомо во всех книгах этого языка, оценки пересчитаются.
    public func markKnown(_ word: BookDifficulty.Word, language: String) {
        let known = WordWiseKnown()
        known.insert(word.lemma, language: language)
        if WordWiseKey.make(word.surface) != word.id { known.insert(word.surface, language: language) }
    }

    /// «В словарик»: слово с предложением, где оно встретилось первым, — в словарик книги.
    public func addToVocabulary(_ word: BookDifficulty.Word, record: BookRecord, language: String) async {
        guard let store else { return }
        let url = await store.fileURL(for: record)
        var context = ""
        var contextOffset: Int?
        if let document = try? await BookPlainText.open(url, record: record) {
            let text = await BookPlainText.chapter(document, at: word.chapter)
            let found = VocabularyContext.sentence(in: text, around: NSRange(location: word.offset, length: word.length))
            context = found.text
            contextOffset = found.termRange.location
        }
        var annotations = await store.annotations(for: record.id)
        annotations.addWord(VocabularyWord(
            term: word.surface, context: context, contextOffset: contextOffset, spineIndex: word.chapter,
            characterOffset: word.offset, language: language
        ))
        try? await store.save(annotations, for: record.id)
        knowledge.inVocabulary[language, default: []].insert(WordWiseKey.make(word.surface))
        NotificationCenter.default.post(name: .syncDidUpdateBook, object: nil, userInfo: ["bookID": record.id])
    }

    // MARK: - Работа

    /// Проход уже идёт — следующий начнётся после него: разбор толстой книги не
    /// обрывается из-за каждой правки словарика.
    private func start() {
        isDirty = true
        guard task == nil else { return }
        task = Task { [weak self] in
            while let self, self.isDirty {
                self.isDirty = false
                await self.run()
            }
            self?.task = nil
        }
    }

    private func run() async {
        guard let store else { return }
        if knowledgeIsStale {
            knowledgeIsStale = false
            let records = books
            knowledge = await Task.detached(priority: .utility) {
                var words: [(word: VocabularyWord, bookLanguage: String?)] = []
                for record in records where !record.format.isAudio {
                    for word in await store.annotations(for: record.id).words { words.append((word, record.language)) }
                }
                return KnownVocabulary.collect(known: WordWiseKnown(), vocabulary: words)
            }.value
        }
        // Сначала — что уже посчитано: метки полки с первого прохода.
        var todo: [BookRecord] = []
        var changed = false
        for record in books {
            if !Self.isCandidate(record) {
                if unavailable.insert(record.id).inserted { changed = true }
                if results.removeValue(forKey: record.id) != nil { changed = true }
                continue
            }
            if let summary = summaries[record.contentHash] {
                if let difficulty = summary.difficulty {
                    if difficulty.isCurrent(level: level, knownVersion: knowledge.version(difficulty.language)) {
                        if results[record.id] != difficulty { results[record.id] = difficulty; changed = true }
                        unavailable.remove(record.id)
                        continue
                    }
                } else if !Self.shouldRetry(summary) {
                    if unavailable.insert(record.id).inserted { changed = true }
                    results.removeValue(forKey: record.id)
                    continue
                }
            }
            todo.append(record)
        }
        if changed { publish() }
        if let first = priority, let index = todo.firstIndex(where: { $0.id == first }) {
            todo.insert(todo.remove(at: index), at: 0)
        }
        priority = nil

        for record in todo {
            if isDirty, priority != nil { return }
            working = record.id
            let level = level
            let knowledge = knowledge
            let cache = cache
            let reader = InterlinearSettings.readerLanguage
            let url = await store.fileURL(for: record)
            let summary = await Task.detached(priority: .utility) { () -> BookDifficultyCache.Summary? in
                var profile = cache.profile(hash: record.contentHash)
                if profile == nil || (profile.map { !$0.isAnalyzed && Self.shouldRetry(.init(language: $0.language, difficulty: nil)) } ?? false) {
                    // Не открылась или книга-макет: без языка — повторно не пробуем до смены файла.
                    guard let document = try? await BookPlainText.open(url, record: record) else {
                        return .init(language: nil, difficulty: nil)
                    }
                    guard let built = try? await BookPlainText.profile(
                        document: document, declaredLanguage: record.language ?? document.metadata.language,
                        readerLanguage: reader
                    ) else { return nil }
                    cache.save(built, hash: record.contentHash)
                    profile = built
                }
                guard let profile else { return nil }
                let language = profile.language ?? ""
                let difficulty = BookDifficulty.evaluate(
                    profile, level: level, known: knowledge.known(language), knownVersion: knowledge.version(language)
                )
                return .init(language: profile.language, difficulty: difficulty)
            }.value
            working = nil
            guard let summary else { continue }
            summaries[record.contentHash] = summary
            if let difficulty = summary.difficulty {
                results[record.id] = difficulty
                unavailable.remove(record.id)
            } else {
                results.removeValue(forKey: record.id)
                unavailable.insert(record.id)
            }
            publish()
        }
        let hashes = Set(books.map(\.contentHash))
        summaries = summaries.filter { hashes.contains($0.key) }
        let table = summaries
        let cache = cache
        await Task.detached(priority: .utility) { cache.saveSummaries(table) }.value
    }

    /// Книгу без оценки стоит посмотреть снова, если язык теперь не родной и для него есть список
    /// (читатель сменил язык системы).
    nonisolated static func shouldRetry(_ summary: BookDifficultyCache.Summary) -> Bool {
        guard summary.difficulty == nil, let language = summary.language else { return false }
        return !InterlinearSettings.sameLanguage(language, InterlinearSettings.readerLanguage)
            && WordFrequency.isSupported(language)
    }

    private func publish() {
        NotificationCenter.default.post(name: Self.didChange, object: nil)
    }
}
