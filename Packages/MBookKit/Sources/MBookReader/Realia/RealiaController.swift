import CoreGraphics
import Foundation
import MBookTypeset
import Observation

// MARK: - Комментарий к классике (ADR-120)

/// Комментарий к реалиям русской классики: точки под словом в строке, карточка с
/// пояснением и пересчётом, лист всех реалий до места чтения, Табель о рангах с
/// чинами персонажей. Только для книг по-русски и только если читатель включил
/// его у этой книги (книгам до 1931 года и классике — предлагаем).
@MainActor
@Observable
public final class RealiaController {
    /// Лист читалки.
    public enum Sheet: String, Identifiable, Sendable {
        case list, ladder, settings
        public var id: String { rawValue }
    }

    /// Реалии одной главы для листа «Реалии книги».
    public struct ChapterList: Sendable, Identifiable, Equatable {
        public struct Item: Sendable, Identifiable, Equatable {
            public let entry: RealiaEntry
            public let match: RealiaMatch
            public let count: Int
            public var id: String { entry.id }
        }

        public let spine: Int
        public let title: String
        public let items: [Item]
        public var id: Int { spine }
    }

    public private(set) var settings: RealiaSettings
    /// Разметка изменилась — страница перерисовывается без перевёрстки.
    public private(set) var revision = 0
    /// Язык книги (код, `ru`); nil — ещё не известен.
    public private(set) var language: String?
    public let year: Int?
    public var card: RealiaCard?
    public var sheet: Sheet?
    public var explanation: RealiaExplanation?
    /// Лист «Реалии книги»: nil — ещё собирается.
    public private(set) var list: [ChapterList]?
    /// Персонажи с чинами из прочитанного.
    public private(set) var persons: [RankedPerson] = []
    public private(set) var personsLoaded = false

    // Читалка подключает источники после создания.
    @ObservationIgnored var chapterText: (@Sendable (Int) async -> String)?
    @ObservationIgnored var chapterTitle: ((Int) -> String)?
    @ObservationIgnored var names: (@Sendable () async -> [NameIndex.Entry])?
    @ObservationIgnored var limit: (() -> RecapLimit?)?
    @ObservationIgnored var detectLanguage: (() async -> String?)?
    /// Модель на устройстве; подменяется в тестах.
    @ObservationIgnored var model: () -> (any RecapLanguageModel)? = { RecapModels.system() }
    @ObservationIgnored var availability: () -> RecapAvailability = {
        let system = RecapModels.systemAvailability
        guard system.isAvailable else { return system }
        return RecapModels.supportedLanguages.contains("ru") ? .available : .unsupportedLanguage("ru")
    }

    private let bookID: UUID
    private let defaults: UserDefaults
    private let tags: [String]
    private let authors: [String]
    private let loadDictionary: @Sendable () -> RealiaDictionary?
    private let lemmatizer: (any WordLemmatizer)?
    @ObservationIgnored private var dictionaryLoaded = false
    @ObservationIgnored public private(set) var dictionary: RealiaDictionary?
    // Разметка — по `revision`: страница перерисовывается по одному счётчику.
    @ObservationIgnored private var matches: [Int: [RealiaMatch]] = [:]
    @ObservationIgnored private var marks: [Int: [RealiaMatch]] = [:]
    @ObservationIgnored private var tasks: [Int: Task<Void, Never>] = [:]
    @ObservationIgnored private var explainTask: Task<Void, Never>?
    @ObservationIgnored private var currentSpine: Int?
    @ObservationIgnored private var languageTask: Task<Void, Never>?
    @ObservationIgnored private var dictionaryTask: Task<Void, Never>?
    /// Граница прочитанного, по которой считались чины героев.
    @ObservationIgnored private var personsLimit: RecapLimit?
    private static let keptChapters = 8

    public init(
        bookID: UUID,
        language: String?,
        year: Int?,
        tags: [String] = [],
        authors: [String] = [],
        defaults: UserDefaults = .standard,
        lemmatizer: (any WordLemmatizer)? = SystemLemmatizer(),
        dictionary: @escaping @Sendable () -> RealiaDictionary? = { RealiaDictionary.bundled }
    ) {
        self.bookID = bookID
        self.year = year
        self.tags = tags
        self.authors = authors
        self.defaults = defaults
        self.lemmatizer = lemmatizer
        loadDictionary = dictionary
        settings = RealiaSettings.load(book: bookID, defaults: defaults)
        self.language = language.flatMap { WordFrequency.baseLanguage($0) }
    }

    // MARK: Состояние

    /// Книга по-русски: пункты меню есть.
    public var isAvailable: Bool { RealiaSuggestion.isRussian(language) }

    /// Комментарий включён у этой книги и словарь на месте.
    public var isActive: Bool { isAvailable && settings.enabled == true && resolvedDictionary != nil }

    /// Предложить включить: книга, похожая на классику, а читатель ещё не решал.
    public var shouldSuggest: Bool {
        isAvailable && settings.enabled == nil && !settings.suggestionDismissed
            && RealiaSuggestion.isLikely(language: language, year: year, tags: tags, authors: authors)
    }

    private var resolvedDictionary: RealiaDictionary? {
        if !dictionaryLoaded {
            dictionaryLoaded = true
            dictionary = loadDictionary()
        }
        return dictionary
    }

    private var matcher: RealiaMatcher? {
        resolvedDictionary.map { RealiaMatcher(dictionary: $0, lemmatizer: lemmatizer) }
    }

    public var ladder: RankLadder? { resolvedDictionary.map { RankLadder.make(dictionary: $0, year: year) } }

    // MARK: Настройки

    public func setEnabled(_ enabled: Bool) {
        settings.enabled = enabled
        settings.save(book: bookID, defaults: defaults)
        if !enabled { card = nil }
        changed()
        if enabled, let currentSpine { chapterShown(currentSpine) }
    }

    public func dismissSuggestion() {
        settings.suggestionDismissed = true
        settings.save(book: bookID, defaults: defaults)
    }

    public func setDensity(_ density: Int) {
        let value = min(max(density, RealiaSettings.densities.lowerBound), RealiaSettings.densities.upperBound)
        guard value != settings.density else { return }
        settings.density = value
        settings.save(book: bookID, defaults: defaults)
        remark()
    }

    /// «Скрыть это слово»: больше не размечается ни в одной книге.
    public func hide(_ entryID: String) {
        settings.hidden.insert(entryID)
        settings.save(book: bookID, defaults: defaults)
        if card?.entry.id == entryID { card = nil }
        remark()
    }

    public func unhideAll() {
        guard !settings.hidden.isEmpty else { return }
        settings.hidden = []
        settings.save(book: bookID, defaults: defaults)
        remark()
    }

    /// Скрытые слова — заголовками статей, для настроек.
    public var hiddenTitles: [String] {
        settings.hidden.compactMap { resolvedDictionary?.entry($0)?.title ?? $0 }.sorted()
    }

    private func remark() {
        guard let dictionary = resolvedDictionary else { return }
        for (spine, found) in matches {
            marks[spine] = RealiaSelection.marks(found, dictionary: dictionary, density: settings.density, hidden: settings.hidden)
        }
        changed()
    }

    private func changed() { revision &+= 1 }

    // MARK: Главы

    /// Глава на экране: язык книги, если не известен, и разметка главы.
    /// `text` — текст главы в единицах читателя, если он уже есть под рукой.
    public func chapterShown(_ spine: Int, text: String? = nil) {
        currentSpine = spine
        resolveLanguage()
        guard isAvailable, settings.enabled == true else { return }
        // Словарь (16 тысяч форм) разбираем не на главном потоке — открытие книги не дёргается.
        if !dictionaryLoaded {
            preloadDictionary(spine: spine, text: text)
            return
        }
        guard isActive, matches[spine] == nil, tasks[spine] == nil, let matcher else { return }
        let source = chapterText
        tasks[spine] = Task { [weak self] in
            var chapter = text
            if chapter == nil { chapter = await source?(spine) }
            guard let chapter, !Task.isCancelled else {
                self?.tasks[spine] = nil
                return
            }
            let found = await Task.detached(priority: .utility) { matcher.matches(in: chapter) }.value
            self?.store(found, spine: spine)
        }
    }

    private func preloadDictionary(spine: Int, text: String?) {
        guard dictionaryTask == nil else { return }
        let load = loadDictionary
        dictionaryTask = Task { [weak self] in
            let loaded = await Task.detached(priority: .userInitiated) { load() }.value
            guard let self else { return }
            self.dictionaryTask = nil
            if !self.dictionaryLoaded {
                self.dictionary = loaded
                self.dictionaryLoaded = true
            }
            self.changed()
            if let current = self.currentSpine { self.chapterShown(current, text: current == spine ? text : nil) }
        }
    }

    private func store(_ found: [RealiaMatch], spine: Int) {
        tasks[spine] = nil
        guard let dictionary = resolvedDictionary else { return }
        matches[spine] = found
        marks[spine] = RealiaSelection.marks(found, dictionary: dictionary, density: settings.density, hidden: settings.hidden)
        // Держим несколько глав вокруг текущей: остальные пересчитаются при возврате.
        if matches.count > Self.keptChapters, let current = currentSpine {
            for key in matches.keys.sorted(by: { abs($0 - current) > abs($1 - current) }).prefix(matches.count - Self.keptChapters) {
                matches[key] = nil
                marks[key] = nil
            }
        }
        changed()
    }

    private func resolveLanguage() {
        guard language == nil, languageTask == nil, let detectLanguage else { return }
        languageTask = Task { [weak self] in
            let detected = await detectLanguage()
            guard let self else { return }
            self.language = detected.flatMap { WordFrequency.baseLanguage($0) }
            if self.isActive, let spine = self.currentSpine { self.chapterShown(spine) }
            self.changed()
        }
    }

    /// Размеченные реалии главы (после плотности и скрытых), по порядку.
    public func marks(forSpine spine: Int) -> [RealiaMatch] {
        guard isActive else { return [] }
        return marks[spine] ?? []
    }

    /// Точки под словами страницы: `range` — видимая часть строки вёрстки.
    public func highlights(in typeset: TypesetChapter, range: NSRange, color: CGColor) -> [PageHighlight] {
        let list = marks(forSpine: typeset.spineIndex)
        guard !list.isEmpty else { return [] }
        let from = typeset.plainOffset(for: range.location)
        let to = typeset.plainOffset(for: range.location + range.length)
        return list.compactMap { match in
            guard match.plainOffset + match.plainLength > from, match.plainOffset < to,
                  let placed = typeset.typesetRange(plainOffset: match.plainOffset, plainLength: match.plainLength)
            else { return nil }
            return PageHighlight(range: placed, color: color, style: .dotted)
        }
    }

    /// Диапазоны размеченных слов в строке вёрстки — для попадания пальцем или мышью.
    public func markedRanges(in typeset: TypesetChapter, range: NSRange) -> [NSRange] {
        highlights(in: typeset, range: range, color: CGColor(gray: 0, alpha: 1)).map(\.range)
    }

    /// Реалия под знаком строки вёрстки.
    public func mark(atTypesetIndex index: Int, in typeset: TypesetChapter) -> RealiaMatch? {
        let offset = typeset.plainOffset(for: index)
        return marks(forSpine: typeset.spineIndex).first { offset >= $0.plainOffset && offset < $0.plainOffset + $0.plainLength }
    }

    // MARK: Карточка

    /// Карточка для вхождения — показать её или положить в лист.
    public func card(for match: RealiaMatch) -> RealiaCard? {
        guard let entry = resolvedDictionary?.entry(match.entryID) else { return nil }
        return RealiaCard(entry: entry, match: match, facts: RealiaFacts.make(entry: entry, match: match, year: year, ladder: ladder),
                          year: year)
    }

    public func open(_ match: RealiaMatch) {
        guard let card = card(for: match) else { return }
        self.card = card
        if card.entry.rank != nil { Task { await refreshPersons() } }
    }

    // MARK: Лист и чины

    /// Реалии книги по главам — от начала до места чтения, ни знака дальше.
    public func loadList() async {
        guard let dictionary = resolvedDictionary, let source = chapterText else {
            list = []
            return
        }
        let chapters = await readChapters(source)
        let matcher = RealiaMatcher(dictionary: dictionary, lemmatizer: lemmatizer)
        let found = await Task.detached(priority: .userInitiated) {
            chapters.map { chapter in (chapter.spine, matcher.matches(in: chapter.text)) }
        }.value
        list = found.compactMap { spine, matches -> ChapterList? in
            var order: [String] = []
            var first: [String: RealiaMatch] = [:]
            var counts: [String: Int] = [:]
            for match in matches {
                if first[match.entryID] == nil {
                    first[match.entryID] = match
                    order.append(match.entryID)
                }
                counts[match.entryID, default: 0] += 1
            }
            let items = order.compactMap { id -> ChapterList.Item? in
                guard let entry = dictionary.entry(id), let match = first[id] else { return nil }
                return ChapterList.Item(entry: entry, match: match, count: counts[id] ?? 1)
            }
            guard !items.isEmpty else { return nil }
            return ChapterList(spine: spine, title: chapterTitle?(spine) ?? "", items: items)
        }
    }

    /// Чины персонажей — заново, если читатель с прошлого раза продвинулся.
    public func refreshPersons() async {
        guard !personsLoaded || personsLimit != limit?() else { return }
        await loadPersons()
    }

    /// Чины персонажей из прочитанного — для лестницы и карточки чина.
    public func loadPersons() async {
        guard let dictionary = resolvedDictionary, let source = chapterText, let names else {
            personsLoaded = true
            return
        }
        personsLimit = limit?()
        let chapters = await readChapters(source)
        let known = await names()
        let matcher = RealiaMatcher(dictionary: dictionary, lemmatizer: nil)
        let year = year
        persons = await Task.detached(priority: .userInitiated) {
            RankAttribution.persons(chapters: chapters, names: known, matcher: matcher, year: year)
        }.value
        personsLoaded = true
    }

    /// Главы до места чтения; последняя — обрезана по нему.
    private func readChapters(_ source: @Sendable (Int) async -> String) async -> [(spine: Int, text: String)] {
        guard let limit = limit?() else { return [] }
        var result: [(spine: Int, text: String)] = []
        for spine in 0...max(limit.spineIndex, 0) {
            var text = await source(spine)
            if spine == limit.spineIndex {
                let string = text as NSString
                text = string.substring(to: min(limit.offset, string.length))
            }
            result.append((spine, text))
        }
        return result
    }

    // MARK: Объяснение модели

    /// «Объяснить реалию»: слово из словаря — карточка словаря; иначе — модель на
    /// устройстве с пометкой «объяснение модели»; модели нет — понятное сообщение.
    public func explain(word raw: String, context: String) {
        let word = raw.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        guard !word.isEmpty else { return }
        if let matcher, let found = matcher.matches(in: word).first, found.plainLength == (word as NSString).length {
            open(found)
            return
        }
        explainTask?.cancel()
        var explanation = RealiaExplanation(word: word)
        let availability = availability()
        guard availability.isAvailable, let model = model() else {
            explanation.state = .unavailable(availability.isAvailable ? RecapAvailability.unsupportedSystem.message : availability.message)
            self.explanation = explanation
            return
        }
        self.explanation = explanation
        let request = RealiaPrompts.explain(word: word, context: String(context.prefix(600)), year: year)
        let id = explanation.id
        explainTask = Task { [weak self] in
            do {
                for try await partial in model.stream(request) {
                    guard let self, self.explanation?.id == id else { return }
                    self.explanation?.text = partial.trimmingCharacters(in: .whitespacesAndNewlines)
                }
                guard let self, self.explanation?.id == id else { return }
                self.explanation?.state = (self.explanation?.text.isEmpty ?? true)
                    ? .failed(String(localized: "Модель ничего не ответила."))
                    : .done
            } catch is CancellationError {
                return
            } catch {
                guard let self, self.explanation?.id == id else { return }
                let message = (error as? RecapModelError) == .refused
                    ? String(localized: "Модель отказалась объяснять это слово.")
                    : String(localized: "Модель не смогла ответить. Попробуйте ещё раз.")
                self.explanation?.state = .failed(message)
            }
        }
    }

    public func stop() {
        for task in tasks.values { task.cancel() }
        tasks = [:]
        explainTask?.cancel()
        languageTask?.cancel()
        dictionaryTask?.cancel()
    }
}
