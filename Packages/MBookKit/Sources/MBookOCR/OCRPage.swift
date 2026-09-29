import CoreGraphics
import Foundation

/// Распознанная страница: текст и строки с рамками — по рамкам подсвечивается
/// найденное на самой странице скана.
public struct OCRPage: Codable, Sendable, Equatable {
    /// Строка страницы: где она в `text` (UTF-16, как у `NSRange`) и где на листе.
    public struct Line: Codable, Sendable, Equatable {
        public var start: Int
        public var length: Int
        /// Доли страницы, начало — левый верхний угол (так же, как рамки слов DjVu).
        public var x: Double
        public var y: Double
        public var width: Double
        public var height: Double

        public init(start: Int, length: Int, x: Double, y: Double, width: Double, height: Double) {
            self.start = start
            self.length = length
            self.x = x
            self.y = y
            self.width = width
            self.height = height
        }

        public var rect: CGRect { CGRect(x: x, y: y, width: width, height: height) }
    }

    /// Абзацы через «\n», переносы слов между строками склеены.
    public var text: String
    public var lines: [Line]
    /// На каких языках распознавали.
    public var languages: [String]

    public init(text: String, lines: [Line] = [], languages: [String] = []) {
        self.text = text
        self.lines = lines
        self.languages = languages
    }

    public var isEmpty: Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    /// Рамки строк, которых касается диапазон текста.
    public func rects(for range: NSRange) -> [CGRect] {
        lines.filter { $0.start < NSMaxRange(range) && $0.start + $0.length > range.location }.map(\.rect)
    }

    /// Рамки строк для каждого вхождения строки поиска (без учёта регистра и диакритики) —
    /// та же форма, что у `DjVuPageText.rects(matching:)`.
    public func rects(matching query: String) -> [[CGRect]] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return [] }
        var result: [[CGRect]] = []
        var searchRange = text.startIndex..<text.endIndex
        while let found = text.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive], range: searchRange) {
            result.append(rects(for: NSRange(found, in: text)))
            searchRange = found.upperBound..<text.endIndex
        }
        return result
    }
}
