import Foundation
import NaturalLanguage

// MARK: - Подстрочник: слова и предложения (ADR-107)

/// Часть речи слова — как её называет `NLTagger(.lexicalClass)`. `unknown` — система
/// не знает (для немецкого и французского на части устройств нет модели разметки).
public enum GlossWordClass: String, Sendable, Codable, Hashable, CaseIterable {
    case noun, verb, adjective, adverb, pronoun, determiner, preposition, conjunction
    case particle, number, interjection, unknown

    init(tag: NLTag?) {
        switch tag {
        case .noun?: self = .noun
        case .verb?: self = .verb
        case .adjective?: self = .adjective
        case .adverb?: self = .adverb
        case .pronoun?: self = .pronoun
        case .determiner?: self = .determiner
        case .preposition?: self = .preposition
        case .conjunction?: self = .conjunction
        case .particle?: self = .particle
        case .number?: self = .number
        case .interjection?: self = .interjection
        default: self = .unknown
        }
    }

    /// Слово со своим значением: его перевод выравнивается обязательно.
    public var isContent: Bool {
        switch self {
        case .noun, .verb, .adjective, .adverb, .number: true
        default: false
        }
    }

    /// Служебное слово: глоссу получает, только если нашлось в переводе предложения, —
    /// «to» или «of» сами по себе переводятся наугад.
    public var isFunction: Bool {
        switch self {
        case .pronoun, .determiner, .preposition, .conjunction, .particle: true
        default: false
        }
    }

    /// Название для читателя — в разборе предложения.
    public var title: String {
        switch self {
        case .noun: String(localized: "существительное")
        case .verb: String(localized: "глагол")
        case .adjective: String(localized: "прилагательное")
        case .adverb: String(localized: "наречие")
        case .pronoun: String(localized: "местоимение")
        case .determiner: String(localized: "артикль или определитель")
        case .preposition: String(localized: "предлог")
        case .conjunction: String(localized: "союз")
        case .particle: String(localized: "частица")
        case .number: String(localized: "числительное")
        case .interjection: String(localized: "междометие")
        case .unknown: String(localized: "часть речи не определена")
        }
    }
}

/// Слово предложения: где стоит, как написано, словарная форма и часть речи.
public struct GlossToken: Sendable, Hashable, Codable {
    /// Диапазон в тексте, по которому размечали (UTF-16).
    public var range: NSRange
    public var surface: String
    /// Словарная форма; nil — система не дала (de, fr — см. ADR-065).
    public var lemma: String?
    public var wordClass: GlossWordClass

    public init(range: NSRange, surface: String, lemma: String? = nil, wordClass: GlossWordClass = .unknown) {
        self.range = range
        self.surface = surface
        self.lemma = lemma
        self.wordClass = wordClass
    }

    /// Форма для перевода и ключа: лемма, если она одно слово, иначе как в тексте.
    public var base: String { WordWisePlanner.usable(lemma) ?? surface }

    /// Ключ слова в кэше переводов, «знаю» и словарике — как у Word Wise.
    public var key: String { WordWiseKey.make(base) }

    public var lower: String { surface.lowercased() }
}

/// Разметка слов: лемма и часть речи по месту в предложении. Отдельным протоколом,
/// чтобы подстрочник проверялся тестами без языковых моделей системы.
public protocol GlossTagger: Sendable {
    /// Лемма и часть речи для каждого диапазона `ranges` текста `text`.
    func tag(_ text: String, ranges: [NSRange], language: String) -> [(lemma: String?, wordClass: GlossWordClass)]
}

/// `NLTagger` с двумя схемами: лемма и часть речи.
public struct SystemGlossTagger: GlossTagger {
    public init() {}

    public func tag(_ text: String, ranges: [NSRange], language: String) -> [(lemma: String?, wordClass: GlossWordClass)] {
        guard !ranges.isEmpty else { return [] }
        let tagger = NLTagger(tagSchemes: [.lemma, .lexicalClass])
        tagger.string = text
        tagger.setLanguage(NLLanguage(rawValue: language), range: text.startIndex..<text.endIndex)
        let length = (text as NSString).length
        return ranges.map { range in
            guard range.location + range.length <= length else { return (nil, .unknown) }
            let index = String.Index(utf16Offset: range.location, in: text)
            let lemma = tagger.tag(at: index, unit: .word, scheme: .lemma).0?.rawValue
            let wordClass = GlossWordClass(tag: tagger.tag(at: index, unit: .word, scheme: .lexicalClass).0)
            return (lemma.flatMap { $0.isEmpty ? nil : $0 }, wordClass)
        }
    }
}

/// Слова и предложения текста.
public enum GlossText {
    /// Языки, для которых подстрочник проверен: правила выражений и служебных слов есть.
    public static let languages: Set<String> = ["en", "de", "fr", "es", "ru"]

    /// Слова текста с разметкой. Апострофы внутри слова оставляем («don't» — одно слово),
    /// кроме французского, где «l'homme» — два.
    public static func tokens(in text: String, language: String, tagger: any GlossTagger) -> [GlossToken] {
        let raw = WordWisePlanner.tokens(in: text, language: language, keepApostrophes: true)
        let tags = tagger.tag(text, ranges: raw.map(\.range), language: language)
        return zip(raw, tags).map { token, tag in
            var wordClass = tag.wordClass
            if wordClass == .unknown, articles[language]?.contains(token.surface.lowercased()) == true {
                // Без модели разметки (de, fr) артикль всё равно узнаём по списку.
                wordClass = .determiner
            }
            return GlossToken(range: token.range, surface: token.surface, lemma: WordWisePlanner.usable(tag.lemma), wordClass: wordClass)
        }
    }

    /// Артикли: подстрочник их не переводит ни при какой плотности — у русского их нет,
    /// а «the» над каждым третьим словом только шумит.
    static let articles: [String: Set<String>] = [
        "en": ["the", "a", "an"],
        "de": ["der", "die", "das", "den", "dem", "des", "ein", "eine", "einen", "einem", "einer", "eines"],
        "fr": ["le", "la", "les", "l", "un", "une", "des", "du"],
        "es": ["el", "la", "los", "las", "un", "una", "unos", "unas", "lo"],
    ]

    /// Предложения текста: диапазоны (UTF-16) без пробелов по краям.
    public static func sentences(in text: String, language: String?) -> [NSRange] {
        guard !text.isEmpty else { return [] }
        let tokenizer = NLTokenizer(unit: .sentence)
        tokenizer.string = text
        if let language { tokenizer.setLanguage(NLLanguage(rawValue: language)) }
        var result: [NSRange] = []
        let string = text as NSString
        tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
            var nsRange = NSRange(range, in: text)
            // Абзацы — граница всегда, даже если токенизатор склеил заголовок с текстом.
            for piece in Self.splitLines(nsRange, in: string) {
                nsRange = trim(piece, in: string)
                if nsRange.length > 0 { result.append(nsRange) }
            }
            return true
        }
        return result
    }

    private static func splitLines(_ range: NSRange, in string: NSString) -> [NSRange] {
        var pieces: [NSRange] = []
        var start = range.location
        let end = range.location + range.length
        var index = start
        while index < end {
            let unit = string.character(at: index)
            if unit == 0x0A || unit == 0x0D || unit == 0x2028 || unit == 0x2029 {
                if index > start { pieces.append(NSRange(location: start, length: index - start)) }
                start = index + 1
            }
            index += 1
        }
        if end > start { pieces.append(NSRange(location: start, length: end - start)) }
        return pieces
    }

    private static func trim(_ range: NSRange, in string: NSString) -> NSRange {
        var start = range.location
        var end = range.location + range.length
        let spaces = CharacterSet.whitespacesAndNewlines
        while start < end, let scalar = Unicode.Scalar(string.character(at: start)), spaces.contains(scalar) { start += 1 }
        while end > start, let scalar = Unicode.Scalar(string.character(at: end - 1)), spaces.contains(scalar) { end -= 1 }
        return NSRange(location: start, length: end - start)
    }

    /// Предложение вокруг места (UTF-16) в тексте; nil — места в тексте нет.
    public static func sentence(around range: NSRange, in text: String, language: String?) -> NSRange? {
        let all = sentences(in: text, language: language)
        let touching = all.filter { NSIntersectionRange($0, range).length > 0 || NSLocationInRange(range.location, $0) }
        guard let first = touching.first, let last = touching.last else { return nil }
        return NSRange(location: first.location, length: last.location + last.length - first.location)
    }
}
