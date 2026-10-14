import Foundation
import MBookTypeset
import NaturalLanguage
import Observation

// MARK: - Подстрочник (ADR-107)

/// Подстрочник: глосса над каждым словом (или над каждым незнакомым — по плотности),
/// для выражений — одна на несколько слов. Режим подсказок Word Wise (ADR-065), только
/// гуще: то же место в вёрстке (зазор над строкой), тот же системный переводчик и
/// очередь, тот же кэш переводов слов. Своё — перевод в контексте: предложение
/// переводится целиком, а глосса слова берётся из перевода предложения
/// (`GlossAligner`); где выравнивание не удалось, предложение досматривает модель на
/// устройстве, если она есть.
@MainActor
@Observable
public final class GlossController {
    public enum Status: Equatable {
        case off
        case sameLanguage
        case unknownLanguage
        case working(done: Int, total: Int)
        case ready
        case failed(String)
    }

    public typealias Translate = InterlinearController.Translate

    /// Предложений в пакете: первый маленький — глоссы у читателя появляются сразу.
    static let firstBatch = 6
    static let batch = 16
    /// Сколько предложений главы досматривает модель: она медленная, а глава длинная.
    static let maxRefinedPerChapter = 60

    public private(set) var settings: GlossSettings
    public private(set) var status: Status = .off
    public private(set) var revision = 0
    public private(set) var language: String?
    public let targetLanguage: String
    /// Модель на устройстве: доступна ли и почему нет.
    public private(set) var modelAvailability: RecapAvailability = .unsupportedSystem
    /// Сколько предложений главы на экране уточнила модель.
    public private(set) var refinedCount = 0

    /// Глоссы изменились — страница перерисовывается без перевёрстки.
    var onChange: (() -> Void)?
    /// Режим включили или выключили — зазор между строками нужен или нет.
    var onLayoutNeeded: (() async -> Void)?

    private let bookID: UUID
    private let declaredLanguage: String?
    private let service: TypesetService
    private let defaults: UserDefaults
    private let wordCache: WordTranslationCache
    private let cacheRoot: URL?
    private let tagger: any GlossTagger
    private var translate: Translate
    private var translateIsInjected = false
    /// Подменённая модель (тесты); nil — системная, если доступна.
    private let injectedModel: (@Sendable (String?) -> (any RecapLanguageModel)?)?
    private var model: (any RecapLanguageModel)?
    private var modelBroken = false

    private var cache: GlossSentenceCache?
    private var plans: [Int: [GlossSentence]] = [:]
    private var results: [String: GlossedSentence] = [:]
    /// Перевод слова или выражения отдельно (короткий, как подсказка Word Wise): ключ → текст.
    private var words: [String: String] = [:]
    private var wordsLoadedFor: String?
    private var progress: [Int: (done: Int, total: Int)] = [:]
    private var failure: String?
    private var queue: [Int] = []
    private var worker: Task<Void, Never>?
    private var currentSpine = 0
    private var focusOffset = 0
    private var epoch = 0
    private var hasShownChapter = false
    private static let keptPlans = 6

    init(
        bookID: UUID,
        sourceLanguage: String?,
        service: TypesetService,
        targetLanguage: String,
        translate: @escaping Translate,
        wordCache: WordTranslationCache,
        defaults: UserDefaults,
        cacheRoot: URL? = nil,
        tagger: any GlossTagger = SystemGlossTagger(),
        model: (@Sendable (String?) -> (any RecapLanguageModel)?)? = nil
    ) {
        self.bookID = bookID
        declaredLanguage = sourceLanguage
        self.service = service
        self.targetLanguage = targetLanguage
        self.translate = translate
        self.wordCache = wordCache
        self.defaults = defaults
        self.cacheRoot = cacheRoot
        self.tagger = tagger
        injectedModel = model
        settings = GlossSettings.load(book: bookID, defaults: defaults)
        adopt(language: WordFrequency.baseLanguage(sourceLanguage))
    }

    /// Для тестов: своя модель или никакой (не звать системную).
    func useModel(_ model: (any RecapLanguageModel)?) {
        self.model = model
        modelAvailability = model == nil ? .unsupportedSystem : .available
    }

    /// Для тестов: переводить своей функцией и считать режим поддержанным.
    func useTranslator(_ translate: @escaping Translate) {
        self.translate = translate
        translateIsInjected = true
    }

    /// Режим действует: включён, системный перевод есть, язык книги известен и не язык читателя.
    public var isActive: Bool {
        settings.isEnabled && (InterlinearController.isSupported || translateIsInjected)
            && language != nil && !InterlinearSettings.sameLanguage(language, targetLanguage)
    }

    private func adopt(language: String?) {
        self.language = language
        words = [:]
        wordsLoadedFor = nil
        results = [:]
        plans = [:]
        cache = language.map { GlossSentenceCache.forBook(bookID.uuidString, source: $0, target: targetLanguage, root: cacheRoot) }
        if let injectedModel {
            model = injectedModel(language)
            modelAvailability = model == nil ? .unsupportedSystem : .available
        } else {
            modelAvailability = GlossModels.availability(for: language)
            model = modelAvailability.isAvailable ? RecapModels.system() : nil
        }
    }

    // MARK: - Настройки

    public func update(_ new: GlossSettings) async {
        guard new != settings else { return }
        let wasEnabled = settings.isEnabled
        settings = new
        settings.save(book: bookID, defaults: defaults)
        if new.isEnabled, language == nil { await resolveLanguage(spine: currentSpine) }
        if wasEnabled != new.isEnabled {
            epoch += 1
            progress.removeAll()
            failure = nil
            await onLayoutNeeded?()
        }
        refreshStatus()
        changed()
        if new.isEnabled { chapterShown(currentSpine) }
    }

    /// Перед первой главой: язык книги — чтобы вёрстка сразу знала, нужен ли зазор.
    func prepare(spine: Int) async {
        currentSpine = spine
        if settings.isEnabled { await resolveLanguage(spine: spine) }
        refreshStatus()
    }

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

    // MARK: - Главы

    func chapterShown(_ spine: Int) {
        hasShownChapter = true
        currentSpine = spine
        refreshStatus()
        guard isActive else { return }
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

    public func focus(plainOffset: Int) {
        focusOffset = plainOffset
    }

    private func isWanted(_ spine: Int) -> Bool {
        spine == currentSpine || spine == currentSpine + 1
    }

    /// План главы, глоссы с диска и недостающие — у переводчика пакетами, затем модель
    /// по ненадёжным предложениям главы на экране.
    func ensure(_ spine: Int) async {
        guard isActive, let language, let cache else { return }
        let started = epoch
        if spine == currentSpine { failure = nil }
        loadWords(language: language)

        if plans[spine] == nil {
            guard let chapter = try? await service.chapter(at: spine), started == epoch else { return }
            var text = chapter.typeset.plainString
            let formulas = chapter.typeset.formulaPlainRanges
            if !formulas.isEmpty {
                let masked = NSMutableString(string: text)
                for range in formulas where NSMaxRange(range) <= masked.length {
                    masked.replaceCharacters(in: range, with: String(repeating: " ", count: range.length))
                }
                text = masked as String
            }
            let planner = GlossPlanner(language: language, tagger: tagger)
            let plan = await Task.detached(priority: .utility) { planner.plan(text) }.value
            guard started == epoch else { return }
            for sentence in plan where results[sentence.key] == nil {
                if let stored = await cache.value(sentence.key) { results[sentence.key] = stored }
            }
            guard started == epoch else { return }
            plans[spine] = plan
            prunePlans()
            changed()
        }
        guard let plan = plans[spine] else { return }

        func pending() -> [GlossSentence] {
            let from = spine == currentSpine ? focusOffset : 0
            return plan.filter { results[$0.key] == nil }
                .sorted { distance($0, from: from) < distance($1, from: from) }
        }

        var size = Self.firstBatch
        while true {
            let todo = pending()
            if todo.isEmpty { break }
            guard !Task.isCancelled, started == epoch, isWanted(spine) else { return }
            progress[spine] = (plan.count - todo.count, plan.count)
            refreshStatus()
            var batch: [GlossSentence] = []
            var seen = Set<String>()
            for sentence in todo where batch.count < size && seen.insert(sentence.key).inserted { batch.append(sentence) }
            do {
                try await glossBatch(batch, language: language, started: started)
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
            await cache.flush()
            changed()
            size = Self.batch
        }
        progress[spine] = nil
        refreshStatus()
        if spine == currentSpine { await refine(spine, plan: plan, language: language, started: started) }
    }

    private func distance(_ sentence: GlossSentence, from offset: Int) -> Int {
        let end = sentence.range.location + sentence.range.length
        return end > offset ? max(sentence.range.location - offset, 0) : 1_000_000_000 + offset - end
    }

    /// Один пакет: переводы слов, которых нет в кэше, переводы предложений и выравнивание.
    private func glossBatch(_ batch: [GlossSentence], language: String, started: Int) async throws {
        var lookups: [String: String] = [:]
        for sentence in batch {
            for unit in sentence.units where words[unit.key] == nil { lookups[unit.key] = unit.lookup }
        }
        if !lookups.isEmpty {
            let texts = Array(Set(lookups.values))
            let answer = try await translate(texts, language, targetLanguage)
            guard started == epoch else { return }
            var fresh: [String: String] = [:]
            for (key, text) in lookups {
                let hint = WordWiseController.hint(from: answer[text], source: text)
                words[key] = hint
                fresh[key] = hint
            }
            wordCache.merge(fresh, source: language, target: targetLanguage)
        }
        let sentences = try await translate(batch.map(\.text), language, targetLanguage)
        guard started == epoch else { return }

        let table = words
        let target = targetLanguage
        let tagger = tagger
        let aligned = await Task.detached(priority: .utility) {
            batch.map { sentence in
                Self.gloss(sentence, translation: sentences[sentence.text] ?? "", words: table, target: target, tagger: tagger)
            }
        }.value
        guard started == epoch, let cache else { return }
        for (sentence, result) in zip(batch, aligned) {
            results[sentence.key] = result
            await cache.store(result, for: sentence.key)
        }
    }

    /// Глоссы одного предложения по его переводу и переводам слов. Чистая функция.
    nonisolated static func gloss(
        _ sentence: GlossSentence, translation: String, words: [String: String], target: String, tagger: any GlossTagger
    ) -> GlossedSentence {
        func targets(_ text: String) -> [GlossAligner.Target] {
            GlossText.tokens(in: text, language: target, tagger: tagger).map { GlossAligner.Target(surface: $0.surface, lemma: $0.lemma) }
        }
        var dictionary: [String: [GlossAligner.Target]] = [:]
        for unit in sentence.units {
            if let text = words[unit.key], !text.isEmpty, dictionary[unit.key] == nil { dictionary[unit.key] = targets(text) }
        }
        let result = GlossAligner.align(
            units: sentence.units, dictionary: dictionary, shortDictionary: words, target: targets(translation)
        )
        var glosses: [String: GlossEntry] = [:]
        for (index, entry) in result.glosses {
            let unit = sentence.units[index]
            let text = WordWiseLayout.shorten(entry.text)
            // Перевод совпал со словом («hotel» — «hotel», имя): подписывать нечего.
            guard !text.isEmpty, WordWiseKey.make(text) != WordWiseKey.make(sentence.surface(of: unit)) else { continue }
            glosses[GlossedSentence.unitKey(unit)] = GlossEntry(text: text, source: entry.source)
        }
        return GlossedSentence(translation: translation, glosses: glosses, reliability: result.reliability)
    }

    /// Модель досматривает ненадёжные предложения главы на экране — по порядку от
    /// места читателя. Перевод модели заменяет словарные глоссы, найденные в
    /// переводе предложения остаются.
    private func refine(_ spine: Int, plan: [GlossSentence], language: String, started: Int) async {
        guard let model, !modelBroken, let cache else { return }
        let from = focusOffset
        let todo = plan.filter { results[$0.key].map { !$0.isReliable && !$0.refined } ?? false }
            .sorted { distance($0, from: from) < distance($1, from: from) }
            .prefix(Self.maxRefinedPerChapter)
        for sentence in todo {
            guard !Task.isCancelled, started == epoch, spine == currentSpine, var result = results[sentence.key] else { return }
            let request = GlossPrompts.refine(
                sentence: sentence.text, translation: result.translation,
                items: sentence.units.map { sentence.surface(of: $0) }, source: language, target: targetLanguage
            )
            do {
                let answer = GlossParser.numbered(try await model.respond(request))
                for (index, text) in answer where sentence.units.indices.contains(index) {
                    let unit = sentence.units[index]
                    let key = GlossedSentence.unitKey(unit)
                    if result.glosses[key]?.source == .aligned { continue }
                    let short = WordWiseLayout.shorten(text)
                    guard !short.isEmpty, WordWiseKey.make(short) != WordWiseKey.make(sentence.surface(of: unit)) else { continue }
                    result.glosses[key] = GlossEntry(text: short, source: .model)
                }
            } catch is CancellationError {
                return
            } catch RecapModelError.unsupportedLanguage, RecapModelError.unavailable {
                // Модель не берётся за эту пару языков — до конца сеанса не зовём.
                modelBroken = true
                return
            } catch {
                // Отказ или сбой на одном предложении — остаются системные глоссы.
            }
            guard started == epoch else { return }
            result.refined = true
            results[sentence.key] = result
            await cache.store(result, for: sentence.key)
            refinedCount += 1
            changed()
        }
        await cache.flush()
    }

    private func loadWords(language: String) {
        guard wordsLoadedFor != language else { return }
        words = wordCache.load(source: language, target: targetLanguage)
        wordsLoadedFor = language
    }

    private func prunePlans() {
        guard plans.count > Self.keptPlans else { return }
        for spine in plans.keys.sorted(by: { abs($0 - currentSpine) > abs($1 - currentSpine) })
        where plans.count > Self.keptPlans && !isWanted(spine) {
            plans[spine] = nil
        }
    }

    // MARK: - Глоссы для страницы

    /// Глоссы слов, которые начинаются в `range` строки вёрстки `typeset`.
    public func hints(
        in typeset: TypesetChapter, range: NSRange, level: WordWiseLevel, knowledge: GlossPlanner.Knowledge
    ) -> [WordHint] {
        guard isActive, let plan = plans[typeset.spineIndex], !plan.isEmpty else { return [] }
        let from = typeset.plainOffset(for: range.location)
        let to = typeset.plainOffset(for: range.location + range.length)
        var low = 0
        var high = plan.count
        while low < high {
            let middle = (low + high) / 2
            if plan[middle].range.location + plan[middle].range.length <= from { low = middle + 1 } else { high = middle }
        }
        let frequency = WordFrequency.bundled(for: language)
        var result: [WordHint] = []
        var index = low
        while index < plan.count, plan[index].range.location < to {
            let sentence = plan[index]
            index += 1
            guard let glossed = results[sentence.key] else { continue }
            for unit in sentence.units {
                guard let entry = glossed.gloss(for: unit),
                      GlossPlanner.shows(unit, in: sentence, density: settings.density, level: level,
                                         frequency: frequency, knowledge: knowledge) else { continue }
                let plain = sentence.plainRange(of: unit)
                guard plain.location >= from, plain.location < to,
                      let placed = typeset.typesetRange(plainOffset: plain.location, plainLength: plain.length) else { continue }
                result.append(WordHint(
                    range: placed, text: entry.text, lemma: unit.lookup, surface: sentence.surface(of: unit), isGloss: true
                ))
            }
        }
        return result
    }

    /// Сохранённые глоссы предложения — для разбора: перевод и глоссы уже есть, звать никого не нужно.
    public func glossed(_ text: String) -> GlossedSentence? {
        results["\(GlossPlanner.version)|\(RecapText.hash(text))"]
    }

    // MARK: - Состояние

    private func changed() {
        revision += 1
        onChange?()
    }

    private func refreshStatus() {
        let new: Status
        if !settings.isEnabled {
            new = .off
        } else if language == nil {
            new = .unknownLanguage
        } else if InterlinearSettings.sameLanguage(language, targetLanguage) {
            new = .sameLanguage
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

    func stop() {
        queue.removeAll()
        worker?.cancel()
        worker = nil
    }
}
