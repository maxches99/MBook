import Foundation

// MARK: - Подстрочник: предложения главы и их единицы (ADR-107)

/// Предложение главы, готовое к переводу: слова, выражения и единицы глосс.
public struct GlossSentence: Sendable, Hashable {
    /// Где предложение в тексте главы, в единицах читателя (как `ReadingLocator`).
    public var range: NSRange
    public var text: String
    /// Слова; диапазоны — внутри предложения.
    public var tokens: [GlossToken]
    public var units: [GlossUnit]

    /// Ключ в кэше: отпечаток текста и версия правил разбора.
    public var key: String { "\(GlossPlanner.version)|\(RecapText.hash(text))" }

    /// Где слово единицы стоит в главе: всё выражение, если слова подряд, иначе первое слово.
    public func plainRange(of unit: GlossUnit) -> NSRange {
        let first = tokens[unit.tokens[0]].range
        let last = tokens[unit.tokens[unit.tokens.count - 1]].range
        let contiguous = zip(unit.tokens, unit.tokens.dropFirst()).allSatisfy { $1 == $0 + 1 }
        let end = contiguous ? last.location + last.length : first.location + first.length
        return NSRange(location: range.location + first.location, length: end - first.location)
    }

    /// Слова единицы как в тексте; не подряд — через «…».
    public func surface(of unit: GlossUnit) -> String {
        var parts: [String] = []
        for (number, index) in unit.tokens.enumerated() {
            if number > 0, index != unit.tokens[number - 1] + 1 { parts.append("…") }
            parts.append(tokens[index].surface)
        }
        return parts.joined(separator: " ")
    }
}

/// Сколько слов подписывать: от «только незнакомые» (как Word Wise — по уровню
/// читателя, «знаю» и словарику) до «каждое слово». Между ними — порог частоты:
/// не подписывать N самых частых слов языка.
public enum GlossDensity: Int, Sendable, Codable, CaseIterable, Hashable {
    case unknownOnly = 0, rare, uncommon, mostWords, everyWord

    /// Слова с рангом до этого числа не подписываются; nil — подписываются все.
    public func skippedRank(level: WordWiseLevel) -> Int? {
        switch self {
        case .unknownOnly: level.knownRank
        case .rare: 1000
        case .uncommon: 300
        case .mostWords: 50
        case .everyWord: nil
        }
    }

    public var title: String {
        switch self {
        case .unknownOnly: String(localized: "Только незнакомые слова")
        case .rare: String(localized: "Кроме тысячи частых слов")
        case .uncommon: String(localized: "Кроме трёхсот частых слов")
        case .mostWords: String(localized: "Кроме пятидесяти самых частых")
        case .everyWord: String(localized: "Каждое слово")
        }
    }
}

/// Разбор главы на предложения и единицы подстрочника. Чистая функция текста:
/// перевода и настроек не касается — плотность применяется при показе.
public struct GlossPlanner: Sendable {
    /// Версия правил разбора: входит в ключ кэша, сменим правила — старые глоссы не годятся.
    public static let version = 1

    public let language: String
    public let tagger: any GlossTagger

    public init(language: String, tagger: any GlossTagger = SystemGlossTagger()) {
        self.language = language
        self.tagger = tagger
    }

    public func plan(_ text: String) -> [GlossSentence] {
        let all = GlossText.tokens(in: text, language: language, tagger: tagger)
        guard !all.isEmpty else { return [] }
        let names = Self.names(all, text: text as NSString, language: language)
        let string = text as NSString
        var result: [GlossSentence] = []
        var cursor = 0
        for sentenceRange in GlossText.sentences(in: text, language: language) {
            let end = sentenceRange.location + sentenceRange.length
            while cursor < all.count, all[cursor].range.location < sentenceRange.location { cursor += 1 }
            var tokens: [GlossToken] = []
            var index = cursor
            while index < all.count, all[index].range.location + all[index].range.length <= end {
                var token = all[index]
                token.range.location -= sentenceRange.location
                tokens.append(token)
                index += 1
            }
            cursor = index
            guard !tokens.isEmpty else { continue }
            let sentenceText = string.substring(with: sentenceRange)
            let units = Self.units(tokens, sentence: sentenceText, language: language, names: names)
            guard !units.isEmpty else { continue }
            result.append(GlossSentence(range: sentenceRange, text: sentenceText, tokens: tokens, units: units))
        }
        return result
    }

    /// Единицы предложения: выражения целиком, остальные слова по одному. Артикли и
    /// имена глосс не получают.
    static func units(_ tokens: [GlossToken], sentence: String, language: String, names: Set<String>) -> [GlossUnit] {
        let phrases = GlossPhrases.find(in: tokens, sentence: sentence, language: language)
        var owner: [Int: GlossPhrase] = [:]
        for phrase in phrases { for index in phrase.tokens { owner[index] = phrase } }
        var units: [GlossUnit] = []
        var done = Set<Int>()
        for (index, token) in tokens.enumerated() where !done.contains(index) {
            if let phrase = owner[index] {
                done.formUnion(phrase.tokens)
                let wordClass: GlossWordClass = phrase.kind == .idiom ? tokens[phrase.tokens[0]].wordClass : .verb
                units.append(GlossUnit(tokens: phrase.tokens, lookup: phrase.canonical, phrase: phrase.kind, wordClass: wordClass))
                continue
            }
            done.insert(index)
            if GlossText.articles[language]?.contains(token.lower) == true { continue }
            if names.contains(token.lower) { continue }
            if WordWisePlanner.isShouting(token.surface) { continue }
            units.append(GlossUnit(tokens: [index], lookup: token.base, wordClass: token.wordClass))
        }
        return units
    }

    /// Имена: с заглавной посреди предложения и нигде в главе строчными. У немецкого
    /// заглавные — все существительные, там так не отличить (как у Word Wise).
    static func names(_ tokens: [GlossToken], text: NSString, language: String) -> Set<String> {
        guard language != "de" else { return [] }
        var lowercase: Set<String> = []
        var capitalized: Set<String> = []
        for token in tokens {
            guard let first = token.surface.first else { continue }
            if !first.isUppercase {
                lowercase.insert(token.lower)
            } else if !startsSentence(text, before: token.range.location) {
                capitalized.insert(token.lower)
            }
        }
        return capitalized.subtracting(lowercase)
    }

    private static func startsSentence(_ string: NSString, before start: Int) -> Bool {
        var index = start - 1
        let openers: Set<unichar> = [0x22, 0x27, 0x28, 0x5B, 0xAB, 0x201C, 0x201E, 0x2018, 0x2014, 0x2013, 0x2D]
        while index >= 0 {
            let unit = string.character(at: index)
            if unit == 0x0A || unit == 0x0D || unit == 0x2028 || unit == 0x2029 { return true }
            if unit == 0x20 || unit == 0xA0 || unit == 0x09 || openers.contains(unit) {
                index -= 1
                continue
            }
            return [0x2E, 0x21, 0x3F, 0x2026, 0x3A].contains(unit)
        }
        return true
    }

    // MARK: Плотность

    /// Что читатель знает: ключи — `WordWiseKey.make`, как у Word Wise.
    public typealias Knowledge = WordWisePlanner.Knowledge

    /// Подписывать ли единицу при этой плотности. Выражения подписываются всегда (их и
    /// не понять по словам), слова словарика, которые ещё учатся, — тоже; «знаю» и
    /// выученные — только в режиме «каждое слово».
    public static func shows(
        _ unit: GlossUnit, in sentence: GlossSentence, density: GlossDensity, level: WordWiseLevel,
        frequency: WordFrequency?, knowledge: Knowledge
    ) -> Bool {
        let key = unit.key
        let surfaceKey = WordWiseKey.make(sentence.tokens[unit.tokens[0]].surface)
        if knowledge.learning.contains(key) || knowledge.learning.contains(surfaceKey) { return true }
        guard density != .everyWord else { return true }
        if knowledge.known.contains(key) || knowledge.learned.contains(key) || knowledge.known.contains(surfaceKey) { return false }
        if unit.isPhrase { return true }
        guard let skipped = density.skippedRank(level: level), let frequency else { return true }
        let ranks = [frequency.rank(of: sentence.tokens[unit.tokens[0]].surface), frequency.rank(of: unit.lookup)].compactMap { $0 }
        guard let rank = ranks.min() else { return true }
        return rank > skipped
    }
}
