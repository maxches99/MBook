import Foundation
import Observation

// MARK: - Разбор предложения (ADR-107)

/// Что модель сказала о предложении — в кэше лежит только это: разметка системы и
/// перевод считаются заново за миллисекунды или берутся из подстрочника.
public struct SentenceModelNotes: Sendable, Codable, Equatable {
    public struct Word: Sendable, Codable, Equatable {
        public var lemma: String
        public var partOfSpeech: String
        public var form: String
    }

    public struct Note: Sendable, Codable, Equatable, Hashable {
        public var title: String
        public var text: String
    }

    /// Номер слова (с нуля) → что о нём сказала модель.
    public var words: [Int: Word]
    public var grammar: [Note]
    public var idioms: [Note]
    public var translation: String?

    init(_ parsed: GlossParser.Analysis) {
        words = parsed.words.mapValues { Word(lemma: $0.lemma, partOfSpeech: $0.partOfSpeech, form: $0.form) }
        grammar = parsed.grammar.map { Note(title: $0.topic, text: $0.text) }
        idioms = parsed.idioms.map { Note(title: $0.phrase, text: $0.meaning) }
        translation = parsed.translation
    }

    var isEmpty: Bool { words.isEmpty && grammar.isEmpty && idioms.isEmpty }
}

/// Разбор одного предложения для листа «Разбор». Сразу — то, что знает система без
/// сети и модели: слова, леммы, части речи (`NLTagger`) и выражения по правилам
/// подстрочника. Потом — перевод (из подстрочника или у системного переводчика) и, если
/// есть модель на устройстве, формы слов, объяснение грамматики на уровне читателя и
/// идиомы. Модели нет — лист честно говорит, что объяснений не будет.
@MainActor
@Observable
public final class SentenceAnalysisSession: Identifiable {
    public struct Word: Identifiable, Sendable, Equatable {
        public let id: Int
        public let surface: String
        public let lemma: String?
        public let wordClass: GlossWordClass
        /// Место в главе (единицы читателя) — для «В словарик».
        public let plainRange: NSRange
        public var gloss: String?
        public var partOfSpeech: String?
        public var form: String?
    }

    public struct Phrase: Identifiable, Sendable, Equatable {
        public let id: String
        public let text: String
        public let kind: String
        public var meaning: String?
        /// Где выражение в главе; nil — модель назвала то, чего в тексте дословно нет.
        public let plainRange: NSRange?
    }

    public enum ModelPhase: Equatable, Sendable {
        case idle
        case working
        case done
        /// Модели нет или она не знает языка: почему — для читателя.
        case unavailable(String)
        case failed(String)
    }

    public nonisolated let id = UUID()
    public let sentence: String
    public let language: String
    public let targetLanguage: String
    public let level: WordWiseLevel
    public private(set) var words: [Word]
    public private(set) var phrases: [Phrase]
    public private(set) var grammar: [SentenceModelNotes.Note] = []
    public private(set) var translation: String?
    public private(set) var translationFailed: String?
    public private(set) var modelPhase: ModelPhase = .idle
    /// Ключи того, что уже легло в словарик из этого листа.
    public private(set) var added: Set<String> = []

    public typealias Translate = InterlinearController.Translate
    /// Слово или выражение в словарик: место в главе и перевод; false — не вышло.
    public typealias AddToVocabulary = @MainActor (NSRange, String?) -> Bool

    private let sentenceOffset: Int
    private let translate: Translate?
    private let model: (any RecapLanguageModel)?
    private let modelUnavailable: String?
    private let answerLanguage: String
    private let cache: GlossFileCache<SentenceModelNotes>?
    private let addToVocabulary: AddToVocabulary?
    private var started = false

    /// Кэш разборов: `Caches/gloss/analysis.json`, по отпечатку предложения, уровню и языку ответа.
    public static func defaultCache() -> GlossFileCache<SentenceModelNotes> {
        GlossFileCache(fileURL: GlossFileCache<SentenceModelNotes>.defaultRoot.appendingPathComponent("analysis.json"), maxEntries: 600)
    }

    /// - Parameters:
    ///   - sentence: текст предложения; `sentenceOffset` — где оно начинается в главе.
    ///   - glossed: глоссы подстрочника, если предложение уже переведено.
    ///   - model: модель на устройстве; nil — `modelUnavailable` объясняет почему.
    public init(
        sentence: String, sentenceOffset: Int, language: String, targetLanguage: String, level: WordWiseLevel,
        glossed: GlossedSentence? = nil, translate: Translate?, model: (any RecapLanguageModel)?, modelUnavailable: String?,
        answerLanguage: String, tagger: any GlossTagger = SystemGlossTagger(),
        cache: GlossFileCache<SentenceModelNotes>? = nil, addToVocabulary: AddToVocabulary? = nil
    ) {
        self.sentence = sentence
        self.sentenceOffset = sentenceOffset
        self.language = language
        self.targetLanguage = targetLanguage
        self.level = level
        self.translate = translate
        self.model = model
        self.modelUnavailable = modelUnavailable
        self.answerLanguage = answerLanguage
        self.cache = cache
        self.addToVocabulary = addToVocabulary

        let tokens = GlossText.tokens(in: sentence, language: language, tagger: tagger)
        let units = GlossPlanner.units(tokens, sentence: sentence, language: language, names: [])
        let plan = GlossSentence(range: NSRange(location: sentenceOffset, length: (sentence as NSString).length),
                                 text: sentence, tokens: tokens, units: units)
        var glossByToken: [Int: String] = [:]
        if let glossed {
            for unit in units where unit.tokens.count == 1 {
                if let entry = glossed.gloss(for: unit) { glossByToken[unit.tokens[0]] = entry.text }
            }
            translation = glossed.translation.isEmpty ? nil : glossed.translation
        }
        words = tokens.enumerated().map { index, token in
            Word(
                id: index, surface: token.surface, lemma: token.lemma, wordClass: token.wordClass,
                plainRange: NSRange(location: sentenceOffset + token.range.location, length: token.range.length),
                gloss: glossByToken[index]
            )
        }
        phrases = units.filter(\.isPhrase).map { unit in
            Phrase(
                id: "rule-\(GlossedSentence.unitKey(unit))", text: plan.surface(of: unit),
                kind: GlossPhrase(tokens: unit.tokens, canonical: unit.lookup, kind: unit.phrase!).title,
                meaning: glossed?.gloss(for: unit)?.text, plainRange: Self.span(of: unit, in: plan)
            )
        }
    }

    /// Выражение в главе от первого слова до последнего, если слов не больше четырёх.
    private static func span(of unit: GlossUnit, in sentence: GlossSentence) -> NSRange? {
        let first = sentence.tokens[unit.tokens[0]].range
        let last = sentence.tokens[unit.tokens[unit.tokens.count - 1]].range
        guard unit.tokens.last! - unit.tokens[0] < ReaderViewModel.vocabularyMaxWords else { return nil }
        return NSRange(location: sentence.range.location + first.location, length: last.location + last.length - first.location)
    }

    /// Есть ли модель — от этого зависит, что лист обещает.
    public var hasModel: Bool { model != nil }

    // MARK: Работа

    /// Перевод и разбор моделью. Повторный вызов ничего не делает.
    public func start() async {
        guard !started else { return }
        started = true
        async let translated: Void = loadTranslation()
        await explain()
        await translated
    }

    private func loadTranslation() async {
        guard translation == nil, let translate else { return }
        do {
            let answer = try await translate([sentence], language, targetLanguage)
            if let text = answer[sentence], !text.isEmpty { translation = text }
        } catch {
            translationFailed = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    private var cacheKey: String {
        "\(GlossPlanner.version)|\(level.rawValue)|\(answerLanguage)|\(RecapText.hash(sentence))"
    }

    private func explain() async {
        guard let model else {
            modelPhase = .unavailable(modelUnavailable ?? RecapAvailability.unsupportedSystem.message)
            return
        }
        if let cache, let stored = await cache.value(cacheKey) {
            apply(stored)
            modelPhase = .done
            return
        }
        modelPhase = .working
        // Длинное «предложение» (стихи без точек, перечень) — первые сорок слов: окно модели невелико.
        let listed = words.prefix(Self.maxModelWords).map(\.surface)
        let request = GlossPrompts.analysis(
            sentence: sentence, words: listed, translation: translation, source: language, answer: answerLanguage,
            target: targetLanguage, level: level
        )
        do {
            let notes = SentenceModelNotes(GlossParser.analysis(try await model.respond(request)))
            guard !notes.isEmpty else {
                modelPhase = .failed(String(localized: "Модель не дала разбора. Попробуйте ещё раз."))
                return
            }
            apply(notes)
            modelPhase = .done
            if let cache {
                await cache.store(notes, for: cacheKey)
                await cache.flush()
            }
        } catch is CancellationError {
            modelPhase = .idle
            started = false
        } catch RecapModelError.unsupportedLanguage {
            modelPhase = .unavailable(String(localized: "Модель на устройстве не работает с этим языком."))
        } catch RecapModelError.refused {
            modelPhase = .failed(String(localized: "Модель отказалась разбирать это предложение."))
        } catch {
            modelPhase = .failed((error as? LocalizedError)?.errorDescription ?? String(localized: "Модель не ответила."))
        }
    }

    static let maxModelWords = 40

    func apply(_ notes: SentenceModelNotes) {
        for (index, word) in notes.words where words.indices.contains(index) {
            words[index].partOfSpeech = word.partOfSpeech.isEmpty ? nil : word.partOfSpeech
            words[index].form = word.form.isEmpty ? nil : word.form
        }
        grammar = notes.grammar
        if translation == nil, let text = notes.translation, !text.isEmpty { translation = text }
        // Идиомы модели — к найденным правилами: то же выражение получает значение, новое — строку.
        let lowered = sentence.lowercased() as NSString
        for idiom in notes.idioms {
            let key = idiom.title.lowercased()
            if let index = phrases.firstIndex(where: { $0.text.lowercased() == key || $0.text.lowercased().replacingOccurrences(of: " … ", with: " ") == key }) {
                if phrases[index].meaning == nil { phrases[index].meaning = idiom.text }
                continue
            }
            let found = lowered.range(of: key)
            let range = found.location == NSNotFound ? nil : NSRange(location: sentenceOffset + found.location, length: found.length)
            phrases.append(Phrase(
                id: "model-\(phrases.count)-\(key)", text: idiom.title, kind: String(localized: "выражение"),
                meaning: idiom.text, plainRange: range
            ))
        }
    }

    // MARK: Словарик

    public var canAddToVocabulary: Bool { addToVocabulary != nil }

    public func add(_ word: Word) {
        guard let addToVocabulary, addToVocabulary(word.plainRange, word.gloss) else { return }
        added.insert("w\(word.id)")
    }

    public func add(_ phrase: Phrase) {
        guard let addToVocabulary, let range = phrase.plainRange, addToVocabulary(range, phrase.meaning) else { return }
        added.insert("p\(phrase.id)")
    }

    public func isAdded(_ word: Word) -> Bool { added.contains("w\(word.id)") }
    public func isAdded(_ phrase: Phrase) -> Bool { added.contains("p\(phrase.id)") }
}

// MARK: - «Упростить абзац»

/// Пересказ абзаца проще — на языке оригинала и на уровне читателя. Модель видит
/// только этот абзац и конец предыдущего: ей неоткуда взять, что будет дальше.
@MainActor
@Observable
public final class ParagraphSimplifySession: Identifiable {
    public enum Phase: Equatable, Sendable {
        case idle
        case working(String)
        case done(String)
        case unavailable(String)
        case failed(String)
    }

    public nonisolated let id = UUID()
    public let paragraph: String
    public let language: String
    public let level: WordWiseLevel
    public private(set) var phase: Phase = .idle
    /// Абзац длиннее того, что помещается в окно модели: упрощено начало.
    public let isTruncated: Bool

    private let before: String
    private let model: (any RecapLanguageModel)?
    private let modelUnavailable: String?
    private let cache: GlossFileCache<String>?

    /// Больше знаков в окно модели вместе с ответом не помещается.
    static let maxCharacters = 2400

    public static func defaultCache() -> GlossFileCache<String> {
        GlossFileCache(fileURL: GlossFileCache<String>.defaultRoot.appendingPathComponent("simplified.json"), maxEntries: 400)
    }

    public init(
        paragraph: String, before: String, language: String, level: WordWiseLevel,
        model: (any RecapLanguageModel)?, modelUnavailable: String?, cache: GlossFileCache<String>? = nil
    ) {
        let cut = Self.cut(paragraph)
        self.paragraph = cut.text
        isTruncated = cut.truncated
        self.before = String(before.suffix(400))
        self.language = language
        self.level = level
        self.model = model
        self.modelUnavailable = modelUnavailable
        self.cache = cache
    }

    /// Абзац по границе предложения не длиннее `maxCharacters`.
    static func cut(_ text: String) -> (text: String, truncated: Bool) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.utf16.count > maxCharacters else { return (trimmed, false) }
        let prefix = String(trimmed.utf16.prefix(maxCharacters)) ?? String(trimmed.prefix(maxCharacters))
        if let end = prefix.lastIndex(where: { ".!?…".contains($0) }), prefix.distance(from: prefix.startIndex, to: end) > maxCharacters / 2 {
            return (String(prefix[...end]), true)
        }
        return (prefix, true)
    }

    private var cacheKey: String { "\(level.rawValue)|\(language)|\(RecapText.hash(paragraph))" }

    public func start() async {
        guard phase == .idle else { return }
        guard let model else {
            phase = .unavailable(modelUnavailable ?? RecapAvailability.unsupportedSystem.message)
            return
        }
        if let cache, let stored = await cache.value(cacheKey) {
            phase = .done(stored)
            return
        }
        phase = .working("")
        let request = GlossPrompts.simplify(paragraph: paragraph, before: before, language: language, level: level)
        do {
            var last = ""
            for try await partial in model.stream(request) {
                last = partial
                phase = .working(partial)
            }
            let text = last.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else {
                phase = .failed(String(localized: "Модель не ответила."))
                return
            }
            phase = .done(text)
            if let cache {
                await cache.store(text, for: cacheKey)
                await cache.flush()
            }
        } catch is CancellationError {
            phase = .idle
        } catch RecapModelError.unsupportedLanguage {
            phase = .unavailable(String(localized: "Модель на устройстве не работает с этим языком."))
        } catch RecapModelError.refused {
            phase = .failed(String(localized: "Модель отказалась пересказывать этот абзац."))
        } catch {
            phase = .failed((error as? LocalizedError)?.errorDescription ?? String(localized: "Модель не ответила."))
        }
    }
}
