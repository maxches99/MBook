import Foundation
import NaturalLanguage

// MARK: - Какие слова подсказывать (ADR-065)

/// Слово главы, над которым нужна подсказка.
public struct WordWiseCandidate: Sendable, Hashable {
    /// Где слово стоит в тексте главы в единицах читателя (UTF-16, без мягких
    /// переносов и вставленного перевода) — как `ReadingLocator.characterOffset`.
    public let plainOffset: Int
    public let plainLength: Int
    /// Слово так, как в тексте.
    public let surface: String
    /// Словарная форма: её переводят и по ней читатель отмечает «знаю».
    public let lemma: String

    /// Ключ в «знаю», кэше и словарике.
    public var key: String { WordWiseKey.make(lemma) }
}

/// Словарная форма слова. Отдельным протоколом, чтобы планировщик не зависел от
/// системы и проверялся тестами без языковых моделей.
public protocol WordLemmatizer: Sendable {
    /// Леммы слов по их диапазонам в тексте (UTF-16); nil — не нашлась.
    func lemmas(in text: String, at ranges: [NSRange], language: String) -> [String?]
}

/// Лемматизатор `NaturalLanguage`: смотрит на слово в предложении, а не отдельно,
/// поэтому «saw» глагол и «saw» пила получают каждый свою лемму.
public struct SystemLemmatizer: WordLemmatizer {
    public init() {}

    public func lemmas(in text: String, at ranges: [NSRange], language: String) -> [String?] {
        guard !ranges.isEmpty else { return [] }
        let tagger = NLTagger(tagSchemes: [.lemma])
        tagger.string = text
        tagger.setLanguage(NLLanguage(rawValue: language), range: text.startIndex..<text.endIndex)
        let string = text as NSString
        return ranges.map { range in
            guard range.location + range.length <= string.length else { return nil }
            let index = String.Index(utf16Offset: range.location, in: text)
            let tag = tagger.tag(at: index, unit: .word, scheme: .lemma).0
            let value = tag?.rawValue
            return value.flatMap { $0.isEmpty ? nil : $0 }
        }
    }
}

/// Планировщик: из текста главы — слова, над которыми пора писать подсказку. Работает
/// только с текстом, частотами и знаниями читателя; переводов не касается.
public struct WordWisePlanner: Sendable {
    /// Что читатель уже знает о словах: ключи — `WordWiseKey.make`.
    public struct Knowledge: Sendable, Equatable {
        /// Отмеченные «знаю».
        public var known: Set<String>
        /// Слова словарика, которые уже выучены (карточка отвечена верно несколько раз).
        public var learned: Set<String>
        /// Слова словарика, которые ещё учатся: подсказываются всегда, каким бы частым
        /// слово ни было, — пока не выучатся.
        public var learning: Set<String>

        public init(known: Set<String> = [], learned: Set<String> = [], learning: Set<String> = []) {
            self.known = known
            self.learned = learned
            self.learning = learning
        }
    }

    /// Короче слов не подсказываем: короткие слова почти всегда частые.
    public static let minimumLength = 4

    public let language: String
    public let frequency: WordFrequency
    public let level: WordWiseLevel
    public let density: WordWiseDensity
    public let lemmatizer: any WordLemmatizer

    public init(
        language: String, frequency: WordFrequency, level: WordWiseLevel, density: WordWiseDensity,
        lemmatizer: any WordLemmatizer = SystemLemmatizer()
    ) {
        self.language = language
        self.frequency = frequency
        self.level = level
        self.density = density
        self.lemmatizer = lemmatizer
    }

    /// Ранг, до которого слова считаются знакомыми, с учётом плотности.
    var threshold: Int { Int((Double(level.knownRank) * density.thresholdFactor).rounded()) }

    struct Token {
        let range: NSRange
        let surface: String
        let isCapitalized: Bool
        let startsSentence: Bool
    }

    public func plan(_ text: String, knowledge: Knowledge = Knowledge()) -> [WordWiseCandidate] {
        let tokens = Self.tokens(in: text, language: language)
        guard !tokens.isEmpty else { return [] }

        // Имена: слово с заглавной буквы посреди предложения, которого нигде нет строчным.
        // У немецкого заглавные — все существительные, там имён так не отличить.
        var names: Set<String> = []
        if language != "de" {
            var lowercase: Set<String> = []
            var capitalized: Set<String> = []
            for token in tokens {
                let key = token.surface.lowercased()
                if !token.isCapitalized { lowercase.insert(key) } else if !token.startsSentence { capitalized.insert(key) }
            }
            names = capitalized.subtracting(lowercase)
        }

        let threshold = self.threshold
        var survivors: [Token] = []
        for token in tokens {
            let key = WordWiseKey.make(token.surface)
            if knowledge.learned.contains(key) || knowledge.known.contains(key) { continue }
            if names.contains(token.surface.lowercased()) { continue }
            if Self.isShouting(token.surface) { continue }
            let learning = knowledge.learning.contains(key)
            if !learning {
                if token.range.length < Self.minimumLength { continue }
                if let rank = frequency.rank(of: token.surface), rank <= threshold { continue }
            }
            survivors.append(token)
        }
        guard !survivors.isEmpty else { return [] }

        // Лемма — только для тех, кто дошёл сюда: слова из головы списка её не требуют.
        let lemmas = lemmatizer.lemmas(in: text, at: survivors.map(\.range), language: language)
        var lastShown: [String: Int] = [:]
        var result: [WordWiseCandidate] = []
        for (token, found) in zip(survivors, lemmas) {
            let lemma = Self.usable(found) ?? token.surface
            let key = WordWiseKey.make(lemma)
            let surfaceKey = WordWiseKey.make(token.surface)
            if knowledge.learned.contains(key) || knowledge.known.contains(key) { continue }
            let learning = knowledge.learning.contains(key) || knowledge.learning.contains(surfaceKey)
            if !learning {
                // Форма редкая, а начальная — частая («ran» → «run»): слово знакомо.
                if let rank = frequency.rank(of: lemma), rank <= threshold { continue }
                if token.range.length < Self.minimumLength { continue }
            }
            if let last = lastShown[key], token.range.location - last < density.repeatDistance { continue }
            lastShown[key] = token.range.location
            result.append(WordWiseCandidate(
                plainOffset: token.range.location, plainLength: token.range.length,
                surface: token.surface, lemma: lemma
            ))
        }
        return result
    }

    /// Лемма годится, если это одно слово: система иногда отвечает фразой или мусором.
    static func usable(_ lemma: String?) -> String? {
        guard let lemma = lemma?.trimmingCharacters(in: .whitespacesAndNewlines), !lemma.isEmpty,
              !lemma.contains(where: \.isWhitespace) else { return nil }
        return lemma
    }

    /// «NASA», «HELLO»: аббревиатура или крик — переводить нечего.
    static func isShouting(_ word: String) -> Bool {
        let letters = word.filter(\.isLetter)
        return letters.count >= 2 && letters == letters.uppercased() && letters != letters.lowercased()
    }

    // MARK: Слова

    /// Слова текста: буквы, а внутри слова — дефис и апостроф. У французского и
    /// итальянского апостроф — граница («l'homme», «un'altra»), у остальных он часть
    /// слова, а слова с ним («don't») слишком частые, чтобы их подсказывать. Подстрочнику
    /// (ADR-107) нужны все слова — `keepApostrophes` их оставляет.
    static func tokens(in text: String, language: String, keepApostrophes: Bool = false) -> [Token] {
        let string = text as NSString
        let length = string.length
        let splitsApostrophe = language == "fr" || language == "it"
        var tokens: [Token] = []
        var index = 0
        while index < length {
            guard isLetter(string.character(at: index)) else {
                index += 1
                continue
            }
            let start = index
            var hasApostrophe = false
            while index < length {
                let unit = string.character(at: index)
                if isLetter(unit) {
                    index += 1
                } else if index + 1 < length, isLetter(string.character(at: index + 1)), index > start,
                          unit == 0x2D || unit == 0x2010 || unit == 0x27 || unit == 0x2019 {
                    if unit == 0x27 || unit == 0x2019 {
                        if splitsApostrophe { break }
                        hasApostrophe = true
                    }
                    index += 1
                } else {
                    break
                }
            }
            let range = NSRange(location: start, length: index - start)
            // Апостроф французского и итальянского остаётся за словом слева.
            if splitsApostrophe, index < length, [0x27, 0x2019].contains(string.character(at: index)) { index += 1 }
            guard keepApostrophes || !hasApostrophe else { continue }
            let surface = string.substring(with: range)
            // «aujourd'hui» — одно слово, хотя апостроф в нём режет остальные.
            if splitsApostrophe, surface.lowercased() == "aujourd" { continue }
            let first = string.character(at: start)
            tokens.append(Token(
                range: range, surface: surface,
                isCapitalized: isUppercase(first),
                startsSentence: startsSentence(string, before: start)
            ))
        }
        return tokens
    }

    private static let letters = CharacterSet.letters.union(.nonBaseCharacters)

    private static func isLetter(_ unit: unichar) -> Bool {
        guard let scalar = Unicode.Scalar(unit) else { return false }
        return letters.contains(scalar)
    }

    private static func isUppercase(_ unit: unichar) -> Bool {
        guard let scalar = Unicode.Scalar(unit) else { return false }
        return CharacterSet.uppercaseLetters.contains(scalar)
    }

    /// Слово в начале предложения: до него — начало текста, конец абзаца или знак конца
    /// предложения, возможно с открывающей кавычкой или тире.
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
}
