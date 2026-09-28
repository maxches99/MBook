import Foundation
import MBookDomain

/// Найденное вхождение. Смещение — в символах нормализованного текста главы,
/// то есть ровно в тех же единицах, что и `ReadingLocator.characterOffset`.
public struct SearchHit: Sendable, Hashable, Identifiable {
    public let spineIndex: Int
    public let characterOffset: Int
    public let length: Int
    public let snippet: String
    /// Диапазон совпадения внутри `snippet` — для подсветки в списке.
    public let highlight: NSRange

    public init(spineIndex: Int, characterOffset: Int, length: Int, snippet: String, highlight: NSRange) {
        self.spineIndex = spineIndex
        self.characterOffset = characterOffset
        self.length = length
        self.snippet = snippet
        self.highlight = highlight
    }

    public var id: String { "\(spineIndex):\(characterOffset)" }

    public var locator: ReadingLocator {
        ReadingLocator(spineIndex: spineIndex, characterOffset: characterOffset)
    }
}

/// Сам поиск: чистая функция над текстом главы. Индекса нет и не будет —
/// на книге в 3 млн символов линейный проход занимает десятки миллисекунд,
/// а индекс пришлось бы инвалидировать при каждой правке парсера (ARCHITECTURE §6).
public enum BookSearch {
    /// Регистр и диакритика игнорируются: «ё» находится по «е», «Мороз» по «мороз».
    static let options: NSString.CompareOptions = [.caseInsensitive, .diacriticInsensitive]

    static let snippetRadius = 44

    public static func hits(
        in text: String, query: String, spineIndex: Int, limit: Int = .max
    ) -> [SearchHit] {
        let needle = query.trimmed
        guard needle.count >= 2, limit > 0 else { return [] }

        let haystack = text as NSString
        var results: [SearchHit] = []
        var searchStart = 0

        while searchStart < haystack.length, results.count < limit {
            let remaining = NSRange(location: searchStart, length: haystack.length - searchStart)
            let found = haystack.range(of: needle, options: options, range: remaining)
            guard found.location != NSNotFound else { break }

            let fragment = snippet(for: found, in: haystack)
            results.append(SearchHit(
                spineIndex: spineIndex,
                characterOffset: found.location,
                length: found.length,
                snippet: fragment.text,
                highlight: fragment.highlight
            ))
            searchStart = found.location + max(found.length, 1)
        }
        return results
    }

    /// Основа имени для поиска упоминаний: «Наташу» → «Наташ», «Магнусом» →
    /// «Магнус», «Болконский» → «Болконск». Русские имена склоняются, а поиск —
    /// по подстроке: отрезаем одно падежное окончание (самое длинное из
    /// подходящих), если основа остаётся не короче четырёх букв. Несколько слов
    /// («Андрей Болконский») ищем как есть. `minimumStem` — сколько букв должно
    /// остаться: для имён 4, поиск по библиотеке берёт 3 («окна» → «окн»).
    public static func stem(_ name: String, minimumStem: Int = 4) -> String {
        let trimmed = name.trimmed.trimmingCharacters(in: .punctuationCharacters)
        guard !trimmed.contains(" ") else { return trimmed }
        let lower = trimmed.lowercased()
        for ending in caseEndings where lower.hasSuffix(ending) && trimmed.count - ending.count >= minimumStem {
            return String(trimmed.dropLast(ending.count))
        }
        return trimmed
    }

    /// Падежные окончания имён и прилагательных, длинные — первыми.
    static let caseEndings: [String] = [
        "ому", "ему", "ого", "его", "ами", "ями", "ыми", "ими",
        "ые", "ие", "ов", "ев", "ом", "ем", "ём", "ой", "ей", "ым", "им", "ых", "их", "ах", "ях", "ую", "юю", "ая", "яя", "ое", "ее", "ый", "ий",
        "а", "я", "о", "е", "ё", "и", "ы", "у", "ю", "й", "ь",
    ]

    /// Совпадение с начала слова: «Анна» не должна находиться в «Жанна».
    public static func startsWord(_ hit: SearchHit) -> Bool {
        let snippet = hit.snippet as NSString
        guard hit.highlight.location > 0, hit.highlight.location <= snippet.length else { return true }
        let before = snippet.character(at: hit.highlight.location - 1)
        return !(Character(UnicodeScalar(before) ?? " ").isLetter)
    }

    /// Кусок текста вокруг совпадения, обрезанный по границам слов.
    static func snippet(for match: NSRange, in haystack: NSString) -> (text: String, highlight: NSRange) {
        let start = max(0, match.location - snippetRadius)
        let end = min(haystack.length, match.location + match.length + snippetRadius)
        var range = NSRange(location: start, length: end - start)

        if start > 0, let wordStart = boundary(after: start, in: haystack, limit: match.location) {
            range = NSRange(location: wordStart, length: range.location + range.length - wordStart)
        }
        var text = haystack.substring(with: range)
        var highlight = NSRange(location: match.location - range.location, length: match.length)

        if range.location > 0 {
            text = "…" + text
            highlight.location += 1
        }
        if range.location + range.length < haystack.length {
            text += "…"
        }
        return (text.replacingOccurrences(of: "\n", with: " "), highlight)
    }

    /// Ближайшее начало слова после позиции — чтобы фрагмент не начинался с обрывка.
    private static func boundary(after location: Int, in haystack: NSString, limit: Int) -> Int? {
        var index = location
        while index < limit {
            let character = haystack.character(at: index)
            if character == 0x20 || character == 0x0A { return index + 1 }
            index += 1
        }
        return nil
    }
}
