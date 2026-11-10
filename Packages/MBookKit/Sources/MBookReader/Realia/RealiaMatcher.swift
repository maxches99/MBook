import Foundation

// MARK: - Поиск реалий в тексте (ADR-120)

/// Реалия в тексте главы: смещения в единицах читателя (UTF-16 текста без мягких
/// переносов), как у поиска и пересказа.
public struct RealiaMatch: Sendable, Hashable {
    public let plainOffset: Int
    public let plainLength: Int
    public let entryID: String
    /// Слова так, как стоят в тексте.
    public let surface: String
    /// Сколько: «пять вёрст» — 5, «полверсты» — 0,5; nil — число не названо.
    public let quantity: Double?
    /// Число так, как написано: «пять», «полтора», «10».
    public let quantitySurface: String?

    public init(plainOffset: Int, plainLength: Int, entryID: String, surface: String,
                quantity: Double? = nil, quantitySurface: String? = nil) {
        self.plainOffset = plainOffset
        self.plainLength = plainLength
        self.entryID = entryID
        self.surface = surface
        self.quantity = quantity
        self.quantitySurface = quantitySurface
    }

    public var range: NSRange { NSRange(location: plainOffset, length: plainLength) }
}

/// Слово текста для сопоставления.
struct RealiaToken: Sendable, Hashable {
    let range: NSRange
    /// Как в словаре: строчные, «е» вместо «ё», без ударений.
    let normalized: String
    let isCapitalized: Bool
    let isAllCaps: Bool
    let isSentenceStart: Bool
}

/// Находит реалии словаря в тексте. Главное — формы из словаря (основа и перечень
/// окончаний, как у ёфикатора): так ловятся сочетания («действительный статский
/// советник»), слова через дефис («штабс-капитан») и редкие слова, которых не знает
/// лемматизатор. Чего в перечне нет — добирает лемма `NLTagger` (если она есть):
/// «червонцами» → «червонец». Омонимы осторожно: стоп-слова сами по себе не
/// размечаются, слово с заглавной посреди фразы — имя, а не реалия.
public struct RealiaMatcher: Sendable {
    public let dictionary: RealiaDictionary
    let lemmatizer: (any WordLemmatizer)?

    public init(dictionary: RealiaDictionary, lemmatizer: (any WordLemmatizer)? = SystemLemmatizer()) {
        self.dictionary = dictionary
        self.lemmatizer = lemmatizer
    }

    /// Все реалии текста по порядку — каждое вхождение, без учёта плотности.
    public func matches(in text: String) -> [RealiaMatch] {
        let string = text as NSString
        let tokens = Self.tokens(in: string)
        guard !tokens.isEmpty else { return [] }
        var result: [RealiaMatch] = []
        var leftovers: [Int] = []
        var index = 0
        while index < tokens.count {
            if let found = phraseMatch(at: index, tokens: tokens, string: string) {
                result.append(found.match)
                index += found.length
                continue
            }
            if let match = halfMatch(at: index, tokens: tokens, string: string) {
                result.append(match)
            } else {
                leftovers.append(index)
            }
            index += 1
        }
        result += lemmaMatches(leftovers, tokens: tokens, text: text, string: string)
        return result.sorted { $0.plainOffset < $1.plainOffset }
    }

    // MARK: Сочетания и формы

    private func phraseMatch(at index: Int, tokens: [RealiaToken], string: NSString) -> (match: RealiaMatch, length: Int)? {
        guard let candidates = dictionary.phrases[tokens[index].normalized] else { return nil }
        for phrase in candidates {
            let count = phrase.words.count
            guard index + count <= tokens.count else { continue }
            var fits = true
            for offset in 1..<max(count, 1) where fits {
                fits = tokens[index + offset].normalized == phrase.words[offset]
                    && Self.isWordGap(between: tokens[index + offset - 1], and: tokens[index + offset], in: string)
            }
            guard fits else { continue }
            let entry = dictionary.entries[phrase.entry]
            guard accepts(entry, first: index, last: index + count - 1, tokens: tokens, string: string, single: count == 1)
            else { continue }
            return (makeMatch(entry, first: index, last: index + count - 1, tokens: tokens, string: string), count)
        }
        return nil
    }

    /// «Полверсты», «пол-аршина», «полпуда»: половина меры.
    private func halfMatch(at index: Int, tokens: [RealiaToken], string: NSString) -> RealiaMatch? {
        let word = tokens[index].normalized
        guard word.hasPrefix("пол"), !word.hasPrefix("полу"), word.count > 5 else { return nil }
        var rest = String(word.dropFirst(3))
        if rest.hasPrefix("-") { rest.removeFirst() }
        guard let phrase = dictionary.phrases[rest]?.first(where: { $0.words.count == 1 }) else { return nil }
        let entry = dictionary.entries[phrase.entry]
        guard entry.measure != nil,
              accepts(entry, first: index, last: index, tokens: tokens, string: string, single: true) else { return nil }
        let token = tokens[index]
        return RealiaMatch(plainOffset: token.range.location, plainLength: token.range.length, entryID: entry.id,
                           surface: string.substring(with: token.range), quantity: 0.5, quantitySurface: nil)
    }

    // MARK: Лемма

    private func lemmaMatches(_ indices: [Int], tokens: [RealiaToken], text: String, string: NSString) -> [RealiaMatch] {
        guard let lemmatizer else { return [] }
        let candidates = indices.filter { index in
            let token = tokens[index]
            return token.normalized.count >= 4
                && !token.normalized.contains("-")
                && !token.normalized.contains(where: \.isNumber)
                && !dictionary.stopWords.contains(token.normalized)
                && (!token.isCapitalized || token.isSentenceStart)
                && dictionary.prefixes.contains(String(token.normalized.prefix(4)))
        }
        guard !candidates.isEmpty else { return [] }
        let lemmas = lemmatizer.lemmas(in: text, at: candidates.map { tokens[$0].range }, language: "ru")
        var result: [RealiaMatch] = []
        for (index, lemma) in zip(candidates, lemmas) {
            guard let lemma else { continue }
            let normalized = RealiaDictionary.normalize(lemma)
            guard normalized != tokens[index].normalized, !dictionary.stopWords.contains(normalized),
                  let phrase = dictionary.phrases[normalized]?.first(where: { $0.words.count == 1 }) else { continue }
            let entry = dictionary.entries[phrase.entry]
            guard accepts(entry, first: index, last: index, tokens: tokens, string: string, single: true) else { continue }
            result.append(makeMatch(entry, first: index, last: index, tokens: tokens, string: string))
        }
        return result
    }

    // MARK: Проверки

    private func accepts(_ entry: RealiaEntry, first: Int, last: Int, tokens: [RealiaToken], string: NSString, single: Bool) -> Bool {
        let head = tokens[first]
        // Заголовок или крик ЗАГЛАВНЫМИ — не размечаем.
        if head.isAllCaps, head.normalized.count > 1 { return false }
        // С заглавной посреди фразы — имя («Майор», «Катенька»), а не реалия.
        if head.isCapitalized, !head.isSentenceStart { return false }
        if entry.lowercaseOnly, head.isCapitalized { return false }
        if single, dictionary.stopWords.contains(head.normalized) { return false }
        if last + 1 < tokens.count, Self.isWordGap(between: tokens[last], and: tokens[last + 1], in: string) {
            let next = tokens[last + 1]
            if entry.standsAlone { return false }
            if entry.notBefore.contains(next.normalized) { return false }
        }
        return true
    }

    private func makeMatch(_ entry: RealiaEntry, first: Int, last: Int, tokens: [RealiaToken], string: NSString) -> RealiaMatch {
        let start = tokens[first].range.location
        let end = tokens[last].range.location + tokens[last].range.length
        let range = NSRange(location: start, length: end - start)
        var quantity: (value: Double, surface: String)?
        if entry.measure != nil || entry.money != nil {
            quantity = RealiaQuantity.before(first, tokens: tokens, string: string)
        }
        return RealiaMatch(plainOffset: start, plainLength: range.length, entryID: entry.id,
                           surface: string.substring(with: range), quantity: quantity?.value,
                           quantitySurface: quantity?.surface)
    }

    // MARK: Слова

    /// Между словами — только пробелы (не перевод строки, не знак препинания).
    static func isWordGap(between left: RealiaToken, and right: RealiaToken, in string: NSString) -> Bool {
        let start = left.range.location + left.range.length
        let length = right.range.location - start
        guard length >= 1, length <= 3 else { return false }
        for offset in start..<right.range.location {
            switch string.character(at: offset) {
            case 0x20, 0xA0, 0x202F, 0x2009, 0x09: continue
            default: return false
            }
        }
        return true
    }

    /// Слова текста: буквы и цифры с дефисом внутри («штабс-капитан», «1-го»); знак
    /// ударения и мягкий перенос — часть слова.
    static func tokens(in string: NSString) -> [RealiaToken] {
        var result: [RealiaToken] = []
        let length = string.length
        var index = 0
        func isWordUnit(_ unit: unichar) -> Bool {
            guard let scalar = Unicode.Scalar(unit) else { return false }
            return scalar.properties.isAlphabetic || ("0"..."9").contains(scalar)
                || (0x0300...0x036F).contains(unit) || unit == 0x00AD
        }
        func isHyphen(_ unit: unichar) -> Bool { unit == 0x2D || unit == 0x2010 || unit == 0x2011 }

        while index < length {
            // Слово начинается с буквы или цифры, а не со знака ударения или переноса.
            let head = string.character(at: index)
            guard isWordUnit(head), !(0x0300...0x036F).contains(head), head != 0x00AD else {
                index += 1
                continue
            }
            let start = index
            while index < length {
                let unit = string.character(at: index)
                if isWordUnit(unit) {
                    index += 1
                } else if isHyphen(unit), index + 1 < length, isWordUnit(string.character(at: index + 1)), index > start {
                    index += 1
                } else {
                    break
                }
            }
            let range = NSRange(location: start, length: index - start)
            let word = string.substring(with: range)
            let letters = word.filter(\.isLetter)
            let first = word.first { $0.isLetter || $0.isNumber }
            result.append(RealiaToken(
                range: range,
                normalized: RealiaDictionary.normalize(word),
                isCapitalized: first?.isUppercase ?? false,
                isAllCaps: !letters.isEmpty && letters.allSatisfy(\.isUppercase),
                isSentenceStart: isSentenceStart(string, before: start)
            ))
        }
        return result
    }

    /// Начало предложения: перед словом (через пробелы и кавычки) — точка, вопрос,
    /// восклицание, многоточие, тире реплики, двоеточие, перевод строки или начало текста.
    static func isSentenceStart(_ string: NSString, before location: Int) -> Bool {
        var index = location - 1
        while index >= 0 {
            switch string.character(at: index) {
            case 0x20, 0xA0, 0x202F, 0x09, 0x00AB, 0x201E, 0x201C, 0x22, 0x27, 0x28:
                index -= 1
            case 0x2E, 0x21, 0x3F, 0x2026, 0x0A, 0x0D, 0x2028, 0x2029, 0x2014, 0x2013, 0x2D, 0x3A:
                return true
            default:
                return false
            }
        }
        return true
    }
}

// MARK: - Сколько

/// Число перед мерой или деньгами: цифрами или словами, включая составные
/// («двадцать пять», «две тысячи») и «полтора».
enum RealiaQuantity {
    static let words: [String: Double] = {
        var table: [String: Double] = [
            "один": 1, "одна": 1, "одно": 1, "одного": 1, "одной": 1, "одну": 1, "одним": 1, "одном": 1,
            "два": 2, "две": 2, "двух": 2, "двум": 2, "двумя": 2,
            "три": 3, "трех": 3, "трем": 3, "тремя": 3,
            "четыре": 4, "четырех": 4, "четырем": 4, "четырьмя": 4,
            "сорок": 40, "сорока": 40, "девяносто": 90, "девяноста": 90,
            "сто": 100, "ста": 100, "двести": 200, "двухсот": 200, "триста": 300, "трехсот": 300,
            "четыреста": 400, "четырехсот": 400,
            "тысяча": 1000, "тысячи": 1000, "тысяч": 1000, "тысячу": 1000, "тысячей": 1000,
            "полтора": 1.5, "полторы": 1.5, "полутора": 1.5, "полтораста": 150,
        ]
        // Числительные на -ь склоняются одинаково: «пять» — «пяти» — «пятью».
        let soft: [(String, Double)] = [
            ("пят", 5), ("шест", 6), ("сем", 7), ("десят", 10), ("одиннадцат", 11), ("двенадцат", 12),
            ("тринадцат", 13), ("четырнадцат", 14), ("пятнадцат", 15), ("шестнадцат", 16), ("семнадцат", 17),
            ("восемнадцат", 18), ("девятнадцат", 19), ("двадцат", 20), ("тридцат", 30), ("девят", 9),
        ]
        for (stem, value) in soft {
            table[stem + "ь"] = value
            table[stem + "и"] = value
            table[stem + "ью"] = value
        }
        table["восемь"] = 8; table["восьми"] = 8; table["восемью"] = 8; table["восьмью"] = 8
        for (word, value) in [("пятьдесят", 50.0), ("шестьдесят", 60), ("семьдесят", 70), ("восемьдесят", 80)] {
            table[word] = value
        }
        for (word, value) in [("пятидесяти", 50.0), ("шестидесяти", 60), ("семидесяти", 70), ("восьмидесяти", 80)] {
            table[word] = value
        }
        for (word, value) in [("пятьсот", 500.0), ("шестьсот", 600), ("семьсот", 700), ("восемьсот", 800), ("девятьсот", 900)] {
            table[word] = value
        }
        for (word, value) in [("пятисот", 500.0), ("шестисот", 600), ("семисот", 700), ("восьмисот", 800), ("девятисот", 900)] {
            table[word] = value
        }
        return table
    }()

    /// Значение одного слова-числа: «пять» — 5, «10» — 10, «10-ти» — 10.
    static func value(of word: String) -> Double? {
        if let value = words[word] { return value }
        let digits = word.prefix(while: \.isNumber)
        guard !digits.isEmpty, digits.count <= 7 else { return nil }
        let rest = word.dropFirst(digits.count)
        guard rest.isEmpty || rest.hasPrefix("-") else { return nil }
        return Double(String(digits))
    }

    /// Число из нескольких слов: «две тысячи пятьсот» — 2500, «двадцать пять» — 25.
    static func combine(_ values: [Double]) -> Double {
        var total = 0.0
        var group = 0.0
        for value in values {
            if value == 1000 {
                total += max(group, 1) * 1000
                group = 0
            } else {
                group += value
            }
        }
        return total + group
    }

    /// Число прямо перед словом с индексом `index` (через пробелы).
    static func before(_ index: Int, tokens: [RealiaToken], string: NSString) -> (value: Double, surface: String)? {
        var values: [Double] = []
        var first = index
        var cursor = index - 1
        while cursor >= 0, values.count < 5,
              RealiaMatcher.isWordGap(between: tokens[cursor], and: tokens[cursor + 1], in: string),
              let value = value(of: tokens[cursor].normalized) {
            values.insert(value, at: 0)
            first = cursor
            cursor -= 1
        }
        guard !values.isEmpty else { return nil }
        let start = tokens[first].range.location
        let end = tokens[index - 1].range.location + tokens[index - 1].range.length
        let surface = string.substring(with: NSRange(location: start, length: end - start))
        return (combine(values), surface)
    }
}
