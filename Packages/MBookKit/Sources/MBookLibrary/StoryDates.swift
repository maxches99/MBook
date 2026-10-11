import Foundation

/// Число и месяц из текста книги — «3 мая», «May 3rd», «Апреля 8» (ADR-102). Года в
/// романах в письмах обычно нет («17—»), поэтому только день и месяц.
public struct StoryDate: Codable, Hashable, Comparable, Sendable {
    public var month: Int
    public var day: Int

    public init(month: Int, day: Int) {
        self.month = month
        self.day = day
    }

    public static func < (lhs: StoryDate, rhs: StoryDate) -> Bool {
        (lhs.month, lhs.day) < (rhs.month, rhs.day)
    }

    /// Бывает ли такое число хоть в каком-нибудь году: 29 февраля — да, 31 апреля — нет.
    public var isValid: Bool {
        guard (1...12).contains(month) else { return false }
        return (1...StoryDate.maxDays[month - 1]).contains(day)
    }

    static let maxDays = [31, 29, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
}

/// Дата в начале строки: заголовок письма или записи («Bistritz, 3 May.», «Апреля 8.»,
/// «Отчёт 5 — 7 марта») или первые слова абзаца («_3 May. Bistritz._—Left Munich…»).
/// Ищем только в начале: дата посреди абзаца — это рассказ, а не новая запись.
public enum StoryDateParser {
    public struct Match: Hashable, Sendable {
        public var date: StoryDate
        /// Слова перед датой без последнего разделителя: «Bistritz», «Отчёт 5» — бывает подписью записи.
        public var prefix: String
        /// Что идёт после даты (и года, если он есть), без разделителей в начале.
        public var rest: String
    }

    /// Сколько знаков строки смотреть: дата записи стоит в первых словах.
    static let headLength = 100
    /// Слов перед датой не больше — «St. Petersburgh,», «Later: the Morning of».
    static let maxPrefixWords = 4

    public static func match(_ line: String) -> Match? {
        let head = String(line.prefix(headLength))
        let tokens = tokenize(head)
        for (index, token) in tokens.enumerated() {
            guard case .word(let word, let original) = token.kind, let month = month(word, original: original) else { continue }
            guard let found = day(around: index, in: tokens) else { continue }
            let date = StoryDate(month: month, day: found.day)
            guard date.isValid else { continue }
            let start = min(found.start, index)
            guard prefixAllowed(tokens[..<start]) else { return nil }
            let end = max(found.end, index)
            let prefixText = start > 0 ? String(head[tokens[0].range.lowerBound..<tokens[start - 1].range.upperBound]) : ""
            var restStart = tokens[end].range.upperBound
            // Год после даты («3 May 1893», «Dec. 11th, 17—») — часть даты, не подпись.
            var next = end + 1
            while next < tokens.count, tokens[next].isSeparator { next += 1 }
            if next < tokens.count, case .number(let value) = tokens[next].kind {
                let dash = next + 1 < tokens.count && ["—", "–", "-"].contains(tokens[next + 1].text)
                if value > 31 || dash { restStart = tokens[dash ? next + 1 : next].range.upperBound }
            }
            let rest = String(line[restStart...]).trimmingCharacters(in: trimSet)
            return Match(date: date, prefix: prefixText.trimmingCharacters(in: trimSet), rest: rest)
        }
        return nil
    }

    public static func date(in line: String) -> StoryDate? { match(line)?.date }

    // MARK: - Разбор

    struct Token {
        enum Kind {
            /// Слово в нижнем регистре и как в тексте.
            case word(String, String)
            case number(Int)
            case separator
        }

        var kind: Kind
        var range: Range<String.Index>
        var text: String

        var isSeparator: Bool { if case .separator = kind { true } else { false } }
        var isWord: Bool { if case .word = kind { true } else { false } }
    }

    /// Не слова и не знаки: оформление (курсив Гутенберга `_…_`, кавычки, скобки).
    static let ignored: Set<Character> = ["_", "*", "«", "»", "\"", "“", "”", "„", "'", "‘", "’", "(", ")", "[", "]", "№", "#"]
    static let separators: Set<Character> = [",", ".", ";", ":", "—", "–", "-", "!", "?"]
    static let trimSet = CharacterSet.whitespacesAndNewlines
        .union(CharacterSet(charactersIn: "_*«»\"“”„'‘’()[],.;:—–-!?"))

    static func tokenize(_ text: String) -> [Token] {
        var tokens: [Token] = []
        var index = text.startIndex
        while index < text.endIndex {
            let char = text[index]
            if char.isWhitespace || ignored.contains(char) {
                index = text.index(after: index)
                continue
            }
            if char.isNumber, char.isASCII {
                let start = index
                while index < text.endIndex, text[index].isNumber, text[index].isASCII { index = text.index(after: index) }
                let digits = String(text[start..<index])
                // Окончание порядкового: 3rd, 2d, 5-го, 7-е.
                var suffixEnd = index
                if suffixEnd < text.endIndex, text[suffixEnd] == "-" { suffixEnd = text.index(after: suffixEnd) }
                let letters = suffixEnd
                while suffixEnd < text.endIndex, text[suffixEnd].isLetter { suffixEnd = text.index(after: suffixEnd) }
                let suffix = text[letters..<suffixEnd].lowercased()
                if ["st", "nd", "rd", "th", "d", "го", "е", "ое", "ого", "ье"].contains(suffix) { index = suffixEnd }
                tokens.append(Token(kind: .number(Int(digits.prefix(6)) ?? 0), range: start..<index, text: String(text[start..<index])))
                continue
            }
            if char.isLetter {
                let start = index
                while index < text.endIndex {
                    let next = text[index]
                    if next.isLetter { index = text.index(after: index); continue }
                    // Дефис внутри слова: twenty-first, двадцать-первое.
                    if next == "-", text.index(after: index) < text.endIndex, text[text.index(after: index)].isLetter,
                       index > start {
                        index = text.index(after: index)
                        continue
                    }
                    break
                }
                // Сокращение месяца с точкой: Dec., сент. — точка часть слова.
                let word = String(text[start..<index])
                var end = index
                if end < text.endIndex, text[end] == ".", abbreviations[word.lowercased()] != nil {
                    end = text.index(after: end)
                }
                tokens.append(Token(kind: .word(word.lowercased(), word), range: start..<end, text: String(text[start..<end])))
                index = end
                continue
            }
            if separators.contains(char) {
                tokens.append(Token(kind: .separator, range: index..<text.index(after: index), text: String(char)))
            }
            index = text.index(after: index)
        }
        return tokens
    }

    /// Месяц — полное название в любом падеже или сокращение. Английское May —
    /// только с большой буквы: «may» — это глагол.
    static func month(_ word: String, original: String) -> Int? {
        if word == "may", original.first?.isUppercase != true { return nil }
        if let month = names[word] { return month }
        return abbreviations[word]
    }

    static let names: [String: Int] = {
        var names: [String: Int] = [:]
        let english = ["january", "february", "march", "april", "may", "june", "july", "august", "september",
                       "october", "november", "december"]
        for (index, name) in english.enumerated() { names[name] = index + 1 }
        let russian: [[String]] = [
            ["январь", "января", "январе", "январю", "январём"],
            ["февраль", "февраля", "феврале", "февралю", "февралём"],
            ["март", "марта", "марте", "марту", "мартом"],
            ["апрель", "апреля", "апреле", "апрелю", "апрелем"],
            ["май", "мая", "мае", "маю", "маем"],
            ["июнь", "июня", "июне", "июню", "июнем"],
            ["июль", "июля", "июле", "июлю", "июлем"],
            ["август", "августа", "августе", "августу", "августом"],
            ["сентябрь", "сентября", "сентябре", "сентябрю", "сентябрём"],
            ["октябрь", "октября", "октябре", "октябрю", "октябрём"],
            ["ноябрь", "ноября", "ноябре", "ноябрю", "ноябрём"],
            ["декабрь", "декабря", "декабре", "декабрю", "декабрём"],
        ]
        for (index, forms) in russian.enumerated() {
            for form in forms {
                names[form] = index + 1
                names[form.replacingOccurrences(of: "ё", with: "е")] = index + 1
            }
        }
        return names
    }()

    /// Сокращения: «Dec. 11th», «Sept. 2», «12 сент.», «окт.».
    static let abbreviations: [String: Int] = [
        "jan": 1, "feb": 2, "mar": 3, "apr": 4, "jun": 6, "jul": 7, "aug": 8, "sep": 9, "sept": 9, "oct": 10,
        "nov": 11, "dec": 12,
        "янв": 1, "фев": 2, "февр": 2, "апр": 4, "авг": 8, "сен": 9, "сент": 9, "окт": 10, "нояб": 11, "дек": 12,
    ]

    /// Число рядом с месяцем: перед ним («3 May», «the 3rd of May», «третьего мая») или
    /// после («May 3rd», «Апреля 8», «May the third»). Сначала — перед: «Отчёт 5 — 7 марта».
    static func day(around month: Int, in tokens: [Token]) -> (day: Int, start: Int, end: Int)? {
        // Перед месяцем, пропуская of / the.
        var before = month - 1
        if before >= 0, case .word(let word, _) = tokens[before].kind, word == "of" { before -= 1 }
        if before >= 0, let value = dayValue(endingAt: before, in: tokens) {
            var start = value.start
            if start > 0, case .word(let word, _) = tokens[start - 1].kind, word == "the" { start -= 1 }
            return (value.day, start, month)
        }
        var after = month + 1
        if after < tokens.count, case .word(let word, _) = tokens[after].kind, word == "the" { after += 1 }
        if after < tokens.count, let value = dayValue(startingAt: after, in: tokens) {
            return (value.day, month, value.end)
        }
        return nil
    }

    static func dayValue(endingAt index: Int, in tokens: [Token]) -> (day: Int, start: Int)? {
        switch tokens[index].kind {
        case .number(let value):
            return (1...31).contains(value) ? (value, index) : nil
        case .word(let word, let original):
            if index > 0, case .word(let first, _) = tokens[index - 1].kind, let value = wordDay(first + " " + word) {
                return (value, index - 1)
            }
            if let value = wordDay(word) ?? roman(original) { return (value, index) }
            return nil
        case .separator:
            return nil
        }
    }

    /// После месяца римских не берём: «May I…» — вопрос, а не первое мая.
    static func dayValue(startingAt index: Int, in tokens: [Token]) -> (day: Int, end: Int)? {
        switch tokens[index].kind {
        case .number(let value):
            return (1...31).contains(value) ? (value, index) : nil
        case .word(let word, _):
            if index + 1 < tokens.count, case .word(let second, _) = tokens[index + 1].kind,
               let value = wordDay(word + " " + second) {
                return (value, index + 1)
            }
            if let value = wordDay(word) { return (value, index) }
            return nil
        case .separator:
            return nil
        }
    }

    /// Перед датой — не больше четырёх слов, и кончаются они разделителем («Bistritz,»,
    /// «Отчёт 5 —») или связкой («the Morning of», «On»). Иначе дата — середина фразы.
    static func prefixAllowed(_ prefix: ArraySlice<Token>) -> Bool {
        guard let last = prefix.last else { return true }
        let words = prefix.filter { !$0.isSeparator }.count
        guard words <= maxPrefixWords else { return false }
        if last.isSeparator { return true }
        if case .word(let word, _) = last.kind, ["of", "on", "the", "в", "во", "на"].contains(word) { return true }
        return false
    }

    /// Римское число дня — только заглавными: «III мая»; «I may» — не дата.
    static func roman(_ text: String) -> Int? {
        guard !text.isEmpty, text.allSatisfy({ "IVXL".contains($0) }) else { return nil }
        let values: [Character: Int] = ["I": 1, "V": 5, "X": 10, "L": 50]
        var total = 0
        var previous = 0
        for char in text.reversed() {
            let value = values[char] ?? 0
            total += value < previous ? -value : value
            previous = max(previous, value)
        }
        // Проверка записи: обратно в римское должно дать то же самое.
        guard (1...31).contains(total), romanString(total) == text else { return nil }
        return total
    }

    static func romanString(_ value: Int) -> String {
        let table: [(Int, String)] = [(10, "X"), (9, "IX"), (5, "V"), (4, "IV"), (1, "I")]
        var rest = value
        var result = ""
        for (number, symbol) in table {
            while rest >= number {
                result += symbol
                rest -= number
            }
        }
        return result
    }

    /// Число словами: first … thirty-first, первое … тридцать первое (и «первого»).
    static func wordDay(_ text: String) -> Int? {
        wordDays[text.replacingOccurrences(of: "-", with: " ").replacingOccurrences(of: "ё", with: "е")]
    }

    static let wordDays: [String: Int] = {
        var days: [String: Int] = [:]
        let english = ["first", "second", "third", "fourth", "fifth", "sixth", "seventh", "eighth", "ninth", "tenth",
                       "eleventh", "twelfth", "thirteenth", "fourteenth", "fifteenth", "sixteenth", "seventeenth",
                       "eighteenth", "nineteenth", "twentieth"]
        for (index, word) in english.enumerated() { days[word] = index + 1 }
        for (index, word) in english.prefix(9).enumerated() { days["twenty " + word] = 21 + index }
        days["thirtieth"] = 30
        days["thirty first"] = 31
        // Русские порядковые: основа + окончания среднего рода и родительного падежа.
        let russian = ["перв", "втор", "трет", "четверт", "пят", "шест", "седьм", "восьм", "девят", "десят",
                       "одиннадцат", "двенадцат", "тринадцат", "четырнадцат", "пятнадцат", "шестнадцат",
                       "семнадцат", "восемнадцат", "девятнадцат", "двадцат"]
        func forms(_ stem: String) -> [String] {
            stem == "трет" ? ["третье", "третьего"] : [stem + "ое", stem + "ого"]
        }
        for (index, stem) in russian.enumerated() {
            for form in forms(stem) { days[form] = index + 1 }
        }
        for (index, stem) in russian.prefix(9).enumerated() {
            for form in forms(stem) { days["двадцать " + form] = 21 + index }
        }
        for form in ["тридцатое", "тридцатого"] { days[form] = 30 }
        for form in forms("перв") { days["тридцать " + form] = 31 }
        return days
    }()
}
