import Foundation
import MBookLibrary
import MBookTypeset
import NaturalLanguage
import Observation

// MARK: - Подсказки над строкой (ADR-065)

/// Подсказки над трудными словами книги на иностранном языке — как Word Wise в
/// Kindle. Контроллер решает, какие слова главы трудны (частоты, уровень читателя,
/// «знаю», словарик), переводит их пакетами в фоне и отдаёт странице готовые
/// подсказки. Вёрстку он трогает один раз — включая и выключая режим: подсказки
/// рисуются поверх страницы, в зазоре, который вёрстка держит открытым сама, поэтому
/// приход перевода ничего не перевёрстывает.
@MainActor
@Observable
public final class WordWiseController {
    public enum Status: Equatable {
        case off
        /// Книга уже на языке читателя.
        case sameLanguage
        /// Для языка книги нет частотного списка.
        case unsupportedLanguage
        /// Язык книги определить не удалось.
        case unknownLanguage
        case working(done: Int, total: Int)
        case ready
        case failed(String)
    }

    /// Функция перевода: по умолчанию — системный переводчик через `broker`.
    public typealias Translate = InterlinearController.Translate

    /// Режим есть только там, где есть системный перевод с сессией (iOS 18, macOS 15).
    public static var isSupported: Bool { InterlinearController.isSupported }

    /// Слов в пакете: первый маленький — подсказки у читателя появляются сразу.
    static let firstBatch = 16
    static let batch = 40

    public private(set) var settings: WordWiseSettings
    public private(set) var status: Status = .off
    /// Растёт, когда подсказки изменились: страница перерисуется без перевёрстки.
    public private(set) var revision = 0
    /// Сколько слов отмечено «знаю» на языке книги.
    public private(set) var knownCount = 0
    /// Язык книги: из метаданных или определённый по тексту.
    public private(set) var language: String?
    /// Язык подсказок — язык читателя.
    public let targetLanguage: String
    public let broker: InterlinearBroker
    /// Подстрочник (ADR-107): тот же зазор, переводчик и кэш слов, глосса над каждым словом.
    /// Включённый, он заменяет подсказки на странице.
    public let gloss: GlossController

    /// Включили или выключили режим: место под подсказки в вёрстке изменилось.
    var onLayoutChanged: (() async -> Void)?

    private let bookID: UUID
    private let declaredLanguage: String?
    private let service: TypesetService
    private let cache: WordTranslationCache
    private let known: WordWiseKnown
    private let defaults: UserDefaults
    private var translate: Translate
    private var translateIsInjected = false
    private let lemmatizer: any WordLemmatizer
    private let frequencyFor: @Sendable (String?) -> WordFrequency?

    private var frequency: WordFrequency?
    private var knownWords: Set<String> = []
    private var vocabulary = WordWisePlanner.Knowledge()
    private var vocabularyTexts: [String: String] = [:]
    /// Слова главы, над которыми нужна подсказка, по номерам глав.
    private var plans: [Int: [WordWiseCandidate]] = [:]
    /// Ключ слова → подсказка; пустая — перевода нет.
    private var translations: [String: String] = [:]
    private var translationsLoadedFor: String?
    private var progress: [Int: (done: Int, total: Int)] = [:]
    private var failure: String?
    private var queue: [Int] = []
    private var worker: Task<Void, Never>?
    private var currentSpine = 0
    private var focusOffset = 0
    /// Растёт при смене настроек и знаний: работа со старым планом бросается.
    private var epoch = 0
    /// Читалка уже показала главу: до того планировать нечего — вёрстка ещё не готова.
    private var hasShownChapter = false
    private static let keptPlans = 6

    public init(
        bookID: UUID,
        sourceLanguage: String?,
        service: TypesetService,
        broker: InterlinearBroker,
        targetLanguage: String = InterlinearSettings.readerLanguage,
        cache: WordTranslationCache = WordTranslationCache(),
        defaults: UserDefaults = .standard,
        translate: Translate? = nil,
        lemmatizer: any WordLemmatizer = SystemLemmatizer(),
        frequency: @escaping @Sendable (String?) -> WordFrequency? = { WordFrequency.bundled(for: $0) }
    ) {
        self.bookID = bookID
        declaredLanguage = sourceLanguage
        self.service = service
        self.broker = broker
        self.targetLanguage = targetLanguage
        self.cache = cache
        self.defaults = defaults
        known = WordWiseKnown(defaults: defaults)
        self.lemmatizer = lemmatizer
        frequencyFor = frequency
        settings = WordWiseSettings.load(book: bookID, defaults: defaults)
        translateIsInjected = translate != nil
        let translator: Translate = translate ?? { texts, source, target in
            try await broker.translate(texts, from: source, to: target)
        }
        self.translate = translator
        // Кэш глосс — рядом с кэшем слов: `Caches/gloss` у `Caches/wordwise`.
        let glossRoot = cache.root.lastPathComponent == "wordwise"
            ? cache.root.deletingLastPathComponent().appendingPathComponent("gloss", isDirectory: true)
            : cache.root.appendingPathComponent("gloss", isDirectory: true)
        gloss = GlossController(
            bookID: bookID, sourceLanguage: sourceLanguage, service: service, targetLanguage: targetLanguage,
            translate: translator, wordCache: cache, defaults: defaults, cacheRoot: glossRoot
        )
        if translate != nil { gloss.useTranslator(translator) }
        adopt(language: WordFrequency.baseLanguage(sourceLanguage))
        gloss.onChange = { [weak self] in self?.revision += 1 }
        gloss.onLayoutNeeded = { [weak self] in
            guard let self else { return }
            if await self.applyLayout() { await self.onLayoutChanged?() }
        }
    }

    /// Для тестов: переводить своей функцией и считать режим поддержанным.
    func useTranslator(_ translate: @escaping Translate) {
        self.translate = translate
        translateIsInjected = true
        gloss.useTranslator(translate)
    }

    /// Режим действует: включён, поддержан, язык известен, список есть, и книга не на языке читателя.
    public var isActive: Bool {
        settings.isEnabled && (Self.isSupported || translateIsInjected)
            && frequency != nil && language != nil
            && !InterlinearSettings.sameLanguage(language, targetLanguage)
    }

    private func adopt(language: String?) {
        self.language = language
        frequency = frequencyFor(language)
        knownWords = language.map { known.words(language: $0) } ?? []
        knownCount = knownWords.count
        translations = [:]
        translationsLoadedFor = nil
    }

    // MARK: - Настройки

    /// Новые настройки: сохраняются; при включении и выключении меняется вёрстка,
    /// при смене уровня и плотности — только набор подсказок.
    public func update(_ new: WordWiseSettings) async {
        guard new != settings else { return }
        settings = new
        settings.save(book: bookID, defaults: defaults)
        if new.isEnabled, language == nil { await resolveLanguage(spine: currentSpine) }
        epoch += 1
        plans.removeAll()
        progress.removeAll()
        failure = nil
        // Место под подсказки меняется, только когда режим включился или выключился.
        if await applyLayout() { await onLayoutChanged?() }
        refreshStatus()
        revision += 1
        chapterShown(currentSpine)
    }

    /// Перед первой главой: язык книги и место под подсказки в вёрстке — чтобы
    /// книга открылась сразу с зазором, а не перевёрстывалась на глазах.
    func prepare(spine: Int) async {
        currentSpine = spine
        await gloss.prepare(spine: spine)
        if settings.isEnabled { await resolveLanguage(spine: spine) }
        await applyLayout()
        refreshStatus()
    }

    /// Зазор между строками нужен подсказкам и подстрочнику — одно место на двоих.
    @discardableResult
    private func applyLayout() async -> Bool {
        await service.update(wordWise: isActive || gloss.isActive)
    }

    /// Язык книги, если метаданные его не назвали: по тексту первых абзацев.
    private func resolveLanguage(spine: Int) async {
        guard language == nil else { return }
        let units = (try? await service.translationUnits(at: spine, granularity: .paragraph)) ?? []
        let sample = units.prefix(60).joined(separator: "\n")
        guard sample.count > 40 else { return }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(sample)
        if let found = recognizer.dominantLanguage {
            adopt(language: WordFrequency.baseLanguage(found.rawValue))
        }
    }

    // MARK: - Слова главы

    /// Читатель на главе `spine`: подготовить её подсказки и следующей — чтобы переход
    /// через границу главы не ждал переводчика.
    func chapterShown(_ spine: Int) {
        hasShownChapter = true
        currentSpine = spine
        gloss.chapterShown(spine)
        refreshStatus()
        // Подстрочник подписывает и трудные слова — подсказкам работы нет.
        guard isActive, !gloss.isActive else { return }
        queue.removeAll { $0 == spine || $0 == spine + 1 }
        queue.insert(contentsOf: [spine, spine + 1], at: 0)
        guard worker == nil else { return }
        worker = Task { [weak self] in
            while let self, let next = self.queue.first {
                self.queue.removeFirst()
                await self.ensure(next)
            }
            self?.worker = nil
        }
    }

    /// Читатель перешёл к другому месту главы: переводить в первую очередь то, что
    /// впереди, а не то, что он уже пролистал.
    public func focus(plainOffset: Int) {
        focusOffset = plainOffset
        gloss.focus(plainOffset: plainOffset)
    }

    private func isWanted(_ spine: Int) -> Bool {
        spine == currentSpine || spine == currentSpine + 1
    }

    /// План главы и переводы его слов: с диска — что есть, остальное — у переводчика пакетами.
    func ensure(_ spine: Int) async {
        guard isActive, let language, let frequency else { return }
        let started = epoch
        if spine == currentSpine { failure = nil }
        loadTranslations(language: language)

        if plans[spine] == nil {
            guard let chapter = try? await service.chapter(at: spine), started == epoch else { return }
            // Текст формул (TeX) — не слова книги: подсказкам над ним делать нечего (ADR-073).
            var text = chapter.typeset.plainString
            let formulas = chapter.typeset.formulaPlainRanges
            if !formulas.isEmpty {
                let masked = NSMutableString(string: text)
                for range in formulas where NSMaxRange(range) <= masked.length {
                    masked.replaceCharacters(in: range, with: String(repeating: " ", count: range.length))
                }
                text = masked as String
            }
            let planner = WordWisePlanner(
                language: language, frequency: frequency, level: settings.level,
                density: settings.density, lemmatizer: lemmatizer
            )
            var knowledge = vocabulary
            knowledge.known = knownWords
            let plan = await Task.detached(priority: .utility) { planner.plan(text, knowledge: knowledge) }.value
            guard started == epoch else { return }
            plans[spine] = plan
            prunePlans()
            revision += 1
        }
        guard let plan = plans[spine] else { return }

        // Слова, у которых ещё нет перевода: по порядку от места читателя.
        func missing() -> [(key: String, text: String)] {
            let from = spine == currentSpine ? focusOffset : 0
            var seen: Set<String> = []
            var result: [(offset: Int, key: String, text: String)] = []
            for candidate in plan {
                let key = candidate.key
                guard translations[key] == nil, vocabularyTexts[key] == nil, !knownWords.contains(key),
                      seen.insert(key).inserted else { continue }
                let distance = candidate.plainOffset >= from ? candidate.plainOffset - from : candidate.plainOffset + 1_000_000_000
                result.append((distance, key, candidate.lemma))
            }
            return result.sorted { $0.offset < $1.offset }.map { ($0.key, $0.text) }
        }

        var batchSize = Self.firstBatch
        let total = Set(plan.map(\.key)).count
        while true {
            let todo = missing()
            if todo.isEmpty { break }
            guard !Task.isCancelled, started == epoch, isWanted(spine) else { return }
            progress[spine] = (total - todo.count, total)
            refreshStatus()
            let batch = Array(todo.prefix(batchSize))
            let result: [String: String]
            do {
                result = try await translate(batch.map(\.text), language, targetLanguage)
            } catch {
                guard started == epoch else { return }
                progress[spine] = nil
                if spine == currentSpine {
                    failure = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                }
                refreshStatus()
                return
            }
            guard started == epoch else { return }
            for item in batch {
                translations[item.key] = Self.hint(from: result[item.text], source: item.text)
            }
            cache.save(translations, source: language, target: targetLanguage)
            revision += 1
            batchSize = Self.batch
        }
        progress[spine] = nil
        refreshStatus()
    }

    /// Ответ переводчика → подсказка; пустая, если перевода по сути нет (то же слово).
    nonisolated static func hint(from raw: String?, source: String) -> String {
        guard let raw else { return "" }
        let text = WordWiseLayout.shorten(raw)
        let plain = text.trimmingCharacters(in: .punctuationCharacters)
        if plain.isEmpty || WordWiseKey.make(plain) == WordWiseKey.make(source) { return "" }
        return text
    }

    private func loadTranslations(language: String) {
        guard translationsLoadedFor != language else { return }
        translations = cache.load(source: language, target: targetLanguage)
        translationsLoadedFor = language
    }

    private func prunePlans() {
        guard plans.count > Self.keptPlans else { return }
        for spine in plans.keys.sorted(by: { abs($0 - currentSpine) > abs($1 - currentSpine) })
        where plans.count > Self.keptPlans && !isWanted(spine) {
            plans[spine] = nil
        }
    }

    // MARK: - Подсказки для страницы

    /// Подсказки, слова которых начинаются в `range` строки вёрстки `typeset`.
    /// Слова без перевода и отмеченные «знаю» не возвращаются.
    public func hints(in typeset: TypesetChapter, range: NSRange) -> [WordHint] {
        if gloss.isActive {
            var knowledge = vocabulary
            knowledge.known = gloss.language == language ? knownWords
                : gloss.language.map { known.words(language: $0) } ?? []
            return gloss.hints(in: typeset, range: range, level: settings.level, knowledge: knowledge)
        }
        guard isActive, let plan = plans[typeset.spineIndex], !plan.isEmpty else { return [] }
        let from = typeset.plainOffset(for: range.location)
        let to = typeset.plainOffset(for: range.location + range.length)
        var low = 0
        var high = plan.count
        while low < high {
            let middle = (low + high) / 2
            if plan[middle].plainOffset < from { low = middle + 1 } else { high = middle }
        }
        var result: [WordHint] = []
        var index = low
        while index < plan.count, plan[index].plainOffset < to {
            let candidate = plan[index]
            index += 1
            let key = candidate.key
            guard !knownWords.contains(key), let text = hintText(for: key), !text.isEmpty,
                  let placed = typeset.typesetRange(plainOffset: candidate.plainOffset, plainLength: candidate.plainLength)
            else { continue }
            result.append(WordHint(range: placed, text: text, lemma: candidate.lemma, surface: candidate.surface))
        }
        return result
    }

    /// Подсказка слова: свой перевод из словарика важнее системного.
    private func hintText(for key: String) -> String? {
        if let own = vocabularyTexts[key] { return own }
        return translations[key]
    }

    // MARK: - «Знаю» и словарик

    /// «Знаю»: подсказки этому слову больше не показываются, в какой бы книге оно ни встретилось.
    public func markKnown(_ hint: WordHint) {
        // Язык подстрочника — если подсказки выключены и свой язык не определяли.
        guard let language = language ?? gloss.language else { return }
        known.insert(hint.lemma, language: language)
        if WordWiseKey.make(hint.surface) != WordWiseKey.make(hint.lemma) { known.insert(hint.surface, language: language) }
        if language == self.language { knownWords = known.words(language: language) }
        knownCount = knownWords.count
        revision += 1
    }

    /// Вернуть слово: снова подсказывать.
    public func unmarkKnown(_ hint: WordHint) {
        guard let language = language ?? gloss.language else { return }
        known.remove(hint.lemma, language: language)
        known.remove(hint.surface, language: language)
        knownWords = known.words(language: language)
        knownCount = knownWords.count
        epoch += 1
        plans.removeAll()
        revision += 1
        chapterShown(currentSpine)
    }

    /// Забыть все «знаю» на языке книги.
    public func resetKnown() {
        guard let language else { return }
        known.removeAll(language: language)
        knownWords = []
        knownCount = 0
        epoch += 1
        plans.removeAll()
        revision += 1
        chapterShown(currentSpine)
    }

    public func isKnown(_ hint: WordHint) -> Bool {
        knownWords.contains(WordWiseKey.make(hint.lemma))
    }

    /// Словарик книги изменился: выученные слова подсказок не получают, учимые —
    /// получают всегда и со своим переводом.
    public func setVocabulary(_ words: [VocabularyWord], now: Date = Date()) {
        var learned: Set<String> = []
        var learning: Set<String> = []
        var texts: [String: String] = [:]
        for word in words {
            if let wordLanguage = word.language,
               let base = WordFrequency.baseLanguage(wordLanguage), let language, base != language { continue }
            let key = word.key
            if word.card.isLearned {
                learned.insert(key)
            } else {
                learning.insert(key)
                if let own = word.translation.map(WordWiseLayout.shorten), !own.isEmpty { texts[key] = own }
            }
        }
        let fresh = WordWisePlanner.Knowledge(known: [], learned: learned, learning: learning)
        guard fresh != vocabulary || texts != vocabularyTexts else { return }
        let planChanged = fresh != vocabulary
        vocabulary = fresh
        vocabularyTexts = texts
        if planChanged, isActive, hasShownChapter {
            epoch += 1
            plans.removeAll()
            chapterShown(currentSpine)
        }
        revision += 1
    }

    /// Слово выучено, когда его вспомнили несколько раз подряд или интервал повторения
    /// перевалил за три недели.
    static let learnedRepetitions = ReviewCard.learnedRepetitions
    static let learnedInterval = ReviewCard.learnedInterval

    // MARK: - Состояние

    /// Скачать языки заранее — системный запрос на загрузку.
    public func downloadLanguages() {
        broker.prepare(from: language, to: targetLanguage)
    }

    private func refreshStatus() {
        let new: Status
        if !settings.isEnabled {
            new = .off
        } else if language == nil {
            new = .unknownLanguage
        } else if InterlinearSettings.sameLanguage(language, targetLanguage) {
            new = .sameLanguage
        } else if frequency == nil {
            new = .unsupportedLanguage
        } else if !isActive {
            new = .off
        } else if let failure {
            new = .failed(failure)
        } else if let current = progress[currentSpine] {
            new = .working(done: current.done, total: current.total)
        } else {
            new = plans[currentSpine] == nil ? .working(done: 0, total: 0) : .ready
        }
        if new != status { status = new }
    }

    /// Книгу закрыли.
    func stop() {
        gloss.stop()
        queue.removeAll()
        worker?.cancel()
        worker = nil
    }
}
