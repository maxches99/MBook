import Foundation
import MBookLibrary

/// Привязка к тексту (ADR-110): модель называет цитату из куска, мы ищем её в самом
/// куске. Нашлась — вопрос или узел карты получает якорь на абзац; не нашлась —
/// выдумка или пересказ, такое отбрасывается. Сравнение — без регистра, лишних
/// пробелов, вида кавычек и тире: модель их меняет, смысл — нет.
public enum QuoteGrounding {
    /// Цитата короче — найдётся где угодно и ничего не докажет.
    static let minimumWords = 3
    static let minimumLength = 12
    /// Абзац длиннее — в источник берём окно вокруг цитаты.
    static let maximumSource = 700

    public struct Match: Sendable, Equatable {
        /// Абзац с цитатой — в координатах главы.
        public var anchor: TextAnchor
        /// Текст абзаца (или окно вокруг цитаты).
        public var source: String
    }

    /// Найти цитату `quote` в куске `chunk` главы `spine`, который начинается в главе
    /// с `chunkOffset`. nil — цитаты в куске нет или она слишком коротка.
    public static func ground(_ quote: String, in chunk: String, chunkOffset: Int, spine: Int) -> Match? {
        let cleaned = quote.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"'«»“”„`….")))
        let words = cleaned.split(whereSeparator: \.isWhitespace)
        guard words.count >= minimumWords || cleaned.count >= minimumLength * 2 else { return nil }
        guard cleaned.count >= minimumLength else { return nil }
        guard let range = locate(cleaned, in: chunk) else { return nil }
        let paragraph = paragraphRange(around: range, in: chunk as NSString)
        let text = chunk as NSString
        var sourceRange = paragraph
        if paragraph.length > maximumSource {
            // Огромный абзац: окно вокруг цитаты по границам слов.
            let center = range.location + range.length / 2
            var start = max(paragraph.location, center - maximumSource / 2)
            let end = min(paragraph.location + paragraph.length, start + maximumSource)
            start = max(paragraph.location, end - maximumSource)
            sourceRange = wordAligned(NSRange(location: start, length: end - start), in: text, within: paragraph)
        }
        let source = text.substring(with: sourceRange).trimmingCharacters(in: .whitespacesAndNewlines)
        let lead = leadingWhitespace(text, sourceRange)
        let anchor = TextAnchor(spine: spine, offset: chunkOffset + sourceRange.location + lead,
                                length: (source as NSString).length)
        return Match(anchor: anchor, source: sourceRange.length < paragraph.length ? "…" + source + "…" : source)
    }

    /// Диапазон цитаты в тексте (UTF-16). Сначала целиком; длинная цитата, которую
    /// модель слегка переврала к концу, — по первым восьми словам.
    static func locate(_ quote: String, in text: String) -> NSRange? {
        let haystack = Normalized(text)
        let needle = Normalized(quote).text
        guard !needle.isEmpty else { return nil }
        if let found = haystack.find(needle) { return found }
        let words = needle.split(separator: " ")
        if words.count > 10 {
            let head = words.prefix(8).joined(separator: " ")
            if let found = haystack.find(head) { return found }
        }
        return nil
    }

    /// Абзац вокруг диапазона: от перевода строки до перевода строки.
    static func paragraphRange(around range: NSRange, in text: NSString) -> NSRange {
        let before = text.rangeOfCharacter(from: .newlines, options: .backwards,
                                           range: NSRange(location: 0, length: range.location))
        let start = before.location == NSNotFound ? 0 : before.location + before.length
        let afterStart = range.location + range.length
        let after = text.rangeOfCharacter(from: .newlines, range: NSRange(location: afterStart, length: text.length - afterStart))
        let end = after.location == NSNotFound ? text.length : after.location
        return NSRange(location: start, length: max(end - start, 0))
    }

    static func wordAligned(_ range: NSRange, in text: NSString, within outer: NSRange) -> NSRange {
        var start = range.location
        var end = range.location + range.length
        while start > outer.location, start < end, !isSpace(text.character(at: start - 1)) { start += 1 }
        while end < outer.location + outer.length, end > start, !isSpace(text.character(at: end)) { end -= 1 }
        if end <= start { return range }
        return NSRange(location: start, length: end - start)
    }

    static func isSpace(_ unit: unichar) -> Bool {
        unit == 0x20 || unit == 0x0A || unit == 0x09 || unit == 0xA0 || unit == 0x0D
    }

    static func leadingWhitespace(_ text: NSString, _ range: NSRange) -> Int {
        var count = 0
        while count < range.length, isSpace(text.character(at: range.location + count)) { count += 1 }
        return count
    }

    /// Текст для сравнения и карта «знак сравнения → место в исходном UTF-16».
    struct Normalized {
        var text: String
        /// Для каждого UTF-16 знака `text` — смещение начала исходного знака.
        var origins: [Int]
        /// Конец исходного знака — чтобы диапазон захватывал его целиком.
        var ends: [Int]

        init(_ source: String) {
            var output: [UInt16] = []
            var origins: [Int] = []
            var ends: [Int] = []
            var lastWasSpace = true
            var offset = 0
            for scalar in source.unicodeScalars {
                let width = scalar.utf16.count
                defer { offset += width }
                let character: Character
                switch Self.map(scalar) {
                case .space:
                    if !lastWasSpace {
                        output.append(0x20)
                        origins.append(offset)
                        ends.append(offset + width)
                    }
                    lastWasSpace = true
                    continue
                case .drop:
                    continue
                case .keep(let kept):
                    character = kept
                }
                lastWasSpace = false
                for unit in String(character).lowercased().utf16 {
                    output.append(unit)
                    origins.append(offset)
                    ends.append(offset + width)
                }
            }
            while output.last == 0x20 {
                output.removeLast()
                origins.removeLast()
                ends.removeLast()
            }
            text = String(decoding: output, as: UTF16.self)
            self.origins = origins
            self.ends = ends
        }

        /// Пробелы и переводы строк — один пробел; кавычки, тире, мягкий перенос и
        /// знаки препинания по краям слов — убираем: модель их переставляет.
        enum Mapped { case space, drop, keep(Character) }

        static func map(_ scalar: Unicode.Scalar) -> Mapped {
            if CharacterSet.whitespacesAndNewlines.contains(scalar) { return .space }
            switch scalar {
            case "\u{00AD}", "\u{200B}": return .drop
            case "«", "»", "“", "”", "„", "\"", "'", "‘", "’", "`", "´": return .drop
            case "—", "–", "‒", "―", "-": return .space
            case ".", ",", ";", ":", "!", "?", "…", "(", ")", "[", "]": return .drop
            case "ё", "Ё": return .keep("е")
            default: return .keep(Character(scalar))
            }
        }

        func find(_ needle: String) -> NSRange? {
            let found = (text as NSString).range(of: needle)
            guard found.location != NSNotFound, found.length > 0 else { return nil }
            let start = origins[found.location]
            let end = ends[found.location + found.length - 1]
            return NSRange(location: start, length: end - start)
        }
    }
}
