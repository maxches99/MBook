import Foundation
import MBookDomain
import MBookTypeset

/// Слово текста: где стоит (в UTF-16, как `NSRange`) и как выглядит после свёртки.
public struct SearchToken: Sendable, Equatable {
    public let range: NSRange
    public let folded: String
}

/// Свёртка для поиска по библиотеке. Слова режутся так же, как их режет
/// токенизатор SQLite `unicode61`: буквы, цифры и диакритические знаки — слово,
/// остальное — разделитель («из-за» — два слова, «don’t» — тоже).
public enum SearchFolding {
    /// Регистр, «ё» → «е» и латинская диакритика («café» → «cafe»). «й» остаётся
    /// собой: это другая буква, а не «и» с чёрточкой.
    public static func fold(_ word: some StringProtocol) -> String {
        var result = String.UnicodeScalarView()
        for scalar in word.lowercased().unicodeScalars {
            switch scalar.value {
            case 0x0451: result.append("е")
            case 0x0300...0x036F: continue
            case 0x00C0...0x024F, 0x1E00...0x1EFF:
                result.append(contentsOf: String(scalar).folding(options: .diacriticInsensitive, locale: nil).unicodeScalars)
            default: result.append(scalar)
            }
        }
        return String(result)
    }

    /// Текст для индекса: «ё» → «е», остальное свернёт сам SQLite. Замена буква в
    /// букву — длина не меняется, смещения совпадений те же, что в тексте главы.
    static func indexText(_ text: String) -> String {
        guard text.unicodeScalars.contains(where: { $0.value == 0x0451 || $0.value == 0x0401 }) else { return text }
        var result = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x0451: result.append("е")
            case 0x0401: result.append("Е")
            default: result.append(scalar)
            }
        }
        return String(result)
    }

    static func isWordScalar(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
             .decimalNumber, .letterNumber, .otherNumber, .privateUse, .nonspacingMark:
            true
        default:
            false
        }
    }

    public static func tokens(in text: String) -> [SearchToken] {
        var tokens: [SearchToken] = []
        var offset = 0
        var start: Int?
        var word = String.UnicodeScalarView()
        func flush() {
            if let begin = start {
                tokens.append(SearchToken(range: NSRange(location: begin, length: offset - begin), folded: fold(String(word))))
            }
            start = nil
            word.removeAll(keepingCapacity: true)
        }
        for scalar in text.unicodeScalars {
            if isWordScalar(scalar) {
                if start == nil { start = offset }
                word.append(scalar)
            } else {
                flush()
            }
            offset += scalar.utf16.count
        }
        flush()
        return tokens
    }
}

/// Запрос поиска по библиотеке. Слова ищутся по основе с начала слова:
/// «Наташу» — это «наташ*», и находятся «Наташа», «Наташей», «Наташенька».
/// Фраза в кавычках — слова подряд и ровно такие (регистр и «ё» не в счёт).
/// Слова запроса должны встретиться в одном фрагменте текста (абзаце).
public struct LibraryQuery: Sendable, Hashable {
    public enum Term: Sendable, Hashable {
        /// Основа: слово текста начинается с неё.
        case prefix(String)
        /// Слова подряд, каждое — целиком.
        case phrase([String])
    }

    public let terms: [Term]

    public init(terms: [Term]) {
        self.terms = terms
    }

    /// Разбор строки поиска: фразы в «ёлочках», "лапках" или „…“, остальное — слова.
    /// Однобуквенные слова вне кавычек («и», «в») не ищутся: они есть везде.
    public init(_ text: String) {
        var terms: [Term] = []
        var outside = ""
        var phrase: String?
        let opening: Set<Character> = ["\"", "«", "„", "“"]
        let closing: Set<Character> = ["\"", "»", "“", "”"]
        for character in text {
            if var current = phrase {
                if closing.contains(character) {
                    terms.append(contentsOf: Self.phraseTerm(current))
                    phrase = nil
                } else {
                    current.append(character)
                    phrase = current
                }
            } else if opening.contains(character) {
                outside.append(" ")
                phrase = ""
            } else {
                outside.append(character)
            }
        }
        // Незакрытая кавычка — фраза до конца строки.
        if let phrase { terms.append(contentsOf: Self.phraseTerm(phrase)) }
        for token in SearchFolding.tokens(in: outside) where token.folded.count >= 2 {
            let term = Term.prefix(Self.stem(token.folded))
            if !terms.contains(term) { terms.append(term) }
        }
        self.terms = terms
    }

    /// Основа слова — та же, что у «Имён» (`BookSearch.stem`): отрезается падежное
    /// окончание, если остаётся не меньше четырёх букв. Короткому слову можно
    /// отрезать одну букву при трёх оставшихся («окна» → «окн»), но не две:
    /// «страх» — не «стр» + «ах».
    static func stem(_ word: String) -> String {
        let long = BookSearch.stem(word)
        guard long == word else { return SearchFolding.fold(long) }
        let short = BookSearch.stem(word, minimumStem: 3)
        return SearchFolding.fold(word.count - short.count == 1 ? short : word)
    }

    private static func phraseTerm(_ text: String) -> [Term] {
        let words = SearchFolding.tokens(in: text).map(\.folded)
        return words.isEmpty ? [] : [.phrase(words)]
    }

    public var isEmpty: Bool { terms.isEmpty }

    /// Выражение FTS5: `"наташ"* "ростов"*`, фраза — `"война и мир"`. В словах
    /// только буквы и цифры, кавычкам внутри взяться неоткуда.
    public var matchExpression: String {
        terms.map { term in
            switch term {
            case .prefix(let stem): "\"\(stem)\"*"
            case .phrase(let words): "\"\(words.joined(separator: " "))\""
            }
        }
        .joined(separator: " ")
    }

    /// Все совпадения всех слов запроса в тексте, по порядку, — для подсветки.
    /// Пусто, если хоть одного слова в тексте нет: так же решает и индекс.
    public func matches(in text: String) -> [NSRange] {
        matches(in: SearchFolding.tokens(in: text))
    }

    func matches(in tokens: [SearchToken]) -> [NSRange] {
        var all: [NSRange] = []
        for term in terms {
            var found: [NSRange] = []
            switch term {
            case .prefix(let stem):
                for token in tokens where token.folded.hasPrefix(stem) { found.append(token.range) }
            case .phrase(let words):
                guard tokens.count >= words.count else { return [] }
                var index = 0
                while index + words.count <= tokens.count {
                    if (0..<words.count).allSatisfy({ tokens[index + $0].folded == words[$0] }) {
                        let first = tokens[index].range
                        let last = tokens[index + words.count - 1].range
                        found.append(NSRange(location: first.location, length: last.location + last.length - first.location))
                        index += words.count
                    } else {
                        index += 1
                    }
                }
            }
            guard !found.isEmpty else { return [] }
            all.append(contentsOf: found)
        }
        return all.sorted { $0.location < $1.location }
    }
}

/// Кусок главы в индексе: абзац или несколько коротких подряд. `start` — смещение
/// в тексте главы без переносов, в тех же единицах, что `ReadingLocator`.
public struct TextChunk: Sendable, Equatable {
    public let start: Int
    public let text: String
}

public enum TextChunker {
    /// Короткие абзацы (реплики диалога) склеиваются до этой длины: строк в
    /// индексе меньше, а совпадение всё равно видно в пределах абзаца.
    static let target = 400
    /// Абзац длиннее — режется по пробелу (TXT без переводов строк, страницы DjVu).
    static let limit = 2000

    public static func chunks(of text: String) -> [TextChunk] {
        let string = text as NSString
        var result: [TextChunk] = []
        var pending: NSRange?

        func emit(_ range: NSRange) {
            let piece = string.substring(with: range)
            guard piece.unicodeScalars.contains(where: SearchFolding.isWordScalar) else { return }
            result.append(TextChunk(start: range.location, text: piece))
        }
        func push(_ range: NSRange) {
            if let current = pending {
                let merged = NSRange(location: current.location, length: range.location + range.length - current.location)
                if merged.length <= target {
                    pending = merged
                    return
                }
                emit(current)
            }
            pending = range
            if range.length >= target {
                emit(range)
                pending = nil
            }
        }

        var location = 0
        while location < string.length {
            var end = string.range(of: "\n", options: .literal, range: NSRange(location: location, length: string.length - location)).location
            if end == NSNotFound { end = string.length }
            var start = location
            // Длинный абзац — кусками не длиннее предела, по пробелам.
            while end - start > limit {
                var cut = start + limit
                let space = string.range(of: " ", options: [.literal, .backwards],
                                         range: NSRange(location: start + limit / 2, length: limit / 2)).location
                if space != NSNotFound { cut = space + 1 }
                // Не резать суррогатную пару.
                if cut < string.length, UTF16.isTrailSurrogate(string.character(at: cut)) { cut += 1 }
                push(NSRange(location: start, length: cut - start))
                start = cut
            }
            if end > start { push(NSRange(location: start, length: end - start)) }
            location = end + 1
        }
        if let pending { emit(pending) }
        return result
    }
}

/// Кусок текста вокруг совпадения с подсветкой всех слов запроса в нём.
public enum SearchSnippet {
    static let radius = 60

    public static func make(text: String, around match: NSRange, highlights: [NSRange]) -> (text: String, highlights: [NSRange]) {
        let string = text as NSString
        var start = max(0, match.location - radius)
        var end = min(string.length, match.location + match.length + radius)
        // Не начинать и не кончать обрывком слова.
        if start > 0 {
            let space = string.range(of: " ", options: .literal, range: NSRange(location: start, length: match.location - start)).location
            if space != NSNotFound { start = space + 1 }
        }
        if end < string.length {
            let tail = match.location + match.length
            let space = string.range(of: " ", options: [.literal, .backwards], range: NSRange(location: tail, length: end - tail)).location
            if space != NSNotFound { end = space }
        }
        var snippet = string.substring(with: NSRange(location: start, length: end - start))
        var shift = -start
        if start > 0 {
            snippet = "…" + snippet
            shift += 1
        }
        if end < string.length { snippet += "…" }
        let inside = highlights.compactMap { range -> NSRange? in
            guard range.location >= start, range.location + range.length <= end else { return nil }
            return NSRange(location: range.location + shift, length: range.length)
        }
        return (snippet.replacingOccurrences(of: "\n", with: " "), inside)
    }
}
