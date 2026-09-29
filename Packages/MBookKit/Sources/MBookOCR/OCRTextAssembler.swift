import CoreGraphics
import Foundation

/// Строка, как её отдаёт распознаватель: текст и рамка в долях страницы, начало
/// координат — левый нижний угол (так считает Vision).
public struct RecognizedLine: Sendable, Equatable {
    public var text: String
    public var box: CGRect

    public init(text: String, box: CGRect) {
        self.text = text
        self.box = box
    }
}

/// Строки распознавателя → текст страницы: порядок чтения (в том числе две колонки),
/// абзацы по отступу, просвету и короткой последней строке, склеенные переносы слов.
/// Чистая функция — покрыта тестами без Vision.
public enum OCRTextAssembler {
    private struct Item {
        var text: String
        var minX: Double
        var maxX: Double
        /// Сверху вниз: 0 — верх страницы.
        var top: Double
        var bottom: Double
        var height: Double { bottom - top }
        var midY: Double { (top + bottom) / 2 }
    }

    private static let hyphens: Set<Character> = ["-", "\u{2010}", "\u{2011}", "\u{00AD}", "\u{00AC}"]
    private static let terminators: Set<Character> = [".", "!", "?", "…", "»", "\"", "”", "“", ":"]

    /// `aspect` — ширина страницы к высоте: рамки в долях, а отступ и просвет
    /// сравниваются с высотой строки в одних и тех же единицах.
    public static func assemble(_ raw: [RecognizedLine], aspect: Double = 0.7, languages: [String] = []) -> OCRPage {
        let items = raw.compactMap { line -> Item? in
            let text = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, line.box.height > 0 else { return nil }
            return Item(text: text, minX: line.box.minX, maxX: line.box.maxX,
                        top: 1 - line.box.maxY, bottom: 1 - line.box.minY)
        }
        guard !items.isEmpty else { return OCRPage(text: "", lines: [], languages: languages) }
        let ordered = readingOrder(items)
        let paragraphs = split(ordered, aspect: aspect)

        var text = ""
        var lines: [OCRPage.Line] = []
        var length = 0
        func append(_ string: String) {
            text += string
            length += string.utf16.count
        }
        for (paragraphIndex, paragraph) in paragraphs.enumerated() {
            if paragraphIndex > 0 { append("\n") }
            for (index, item) in paragraph.enumerated() {
                var piece = item.text
                var separator = ""
                if index + 1 < paragraph.count {
                    let next = paragraph[index + 1]
                    if let last = piece.last, hyphens.contains(last), piece.dropLast().last?.isLetter == true,
                       next.text.first?.isLetter == true {
                        // Перенос слова: дефис и пробел уходят, слово собирается. Перед заглавной —
                        // составное имя («Санкт-» / «Петербург»): дефис остаётся, пробела нет.
                        if next.text.first?.isLowercase == true { piece.removeLast() }
                    } else {
                        separator = " "
                    }
                }
                let start = length
                append(piece)
                lines.append(OCRPage.Line(start: start, length: length - start, x: item.minX, y: item.top,
                                          width: item.maxX - item.minX, height: item.height))
                append(separator)
            }
        }
        return OCRPage(text: text, lines: lines, languages: languages)
    }

    // MARK: - Порядок чтения

    private static func readingOrder(_ items: [Item]) -> [Item] {
        guard let gutter = gutter(of: items) else { return rows(items) }
        var result: [Item] = []
        var left: [Item] = []
        var right: [Item] = []
        func flush() {
            result += rows(left) + rows(right)
            left = []
            right = []
        }
        for item in rows(items) {
            if item.minX < gutter, item.maxX > gutter {
                // Строка через обе колонки (заголовок): всё, что выше, уже прочитано.
                flush()
                result.append(item)
            } else if item.maxX <= gutter {
                left.append(item)
            } else {
                right.append(item)
            }
        }
        flush()
        return result
    }

    /// Строки сверху вниз; куски одной строки, которые распознаватель разрезал, — слева направо.
    private static func rows(_ items: [Item]) -> [Item] {
        let sorted = items.sorted { $0.midY != $1.midY ? $0.midY < $1.midY : $0.minX < $1.minX }
        var result: [Item] = []
        var row: [Item] = []
        for item in sorted {
            if let first = row.first, abs(item.midY - first.midY) > 0.5 * min(item.height, first.height) {
                result += row.sorted { $0.minX < $1.minX }
                row = []
            }
            row.append(item)
        }
        return result + row.sorted { $0.minX < $1.minX }
    }

    /// Просвет между колонками: x, где почти нет строк и по обе стороны их много.
    private static func gutter(of items: [Item]) -> Double? {
        guard items.count >= 8 else { return nil }
        var best: (x: Double, crossing: Int)?
        var x = 0.35
        while x <= 0.65 {
            let crossing = items.filter { $0.minX < x && $0.maxX > x }.count
            if best == nil || crossing < best!.crossing { best = (x, crossing) }
            x += 0.01
        }
        guard let best else { return nil }
        let left = items.filter { $0.maxX <= best.x }.count
        let right = items.filter { $0.minX >= best.x }.count
        guard left >= 4, right >= 4, Double(best.crossing) <= 0.2 * Double(items.count) else { return nil }
        return best.x
    }

    // MARK: - Абзацы

    private static func split(_ items: [Item], aspect: Double) -> [[Item]] {
        let heights = items.map(\.height).sorted()
        let median = heights[heights.count / 2]
        var result: [[Item]] = []
        var current: [Item] = []
        for (index, item) in items.enumerated() {
            if index > 0, startsParagraph(item, after: items[index - 1], all: items, median: median, aspect: aspect) {
                result.append(current)
                current = []
            }
            current.append(item)
        }
        if !current.isEmpty { result.append(current) }
        return result
    }

    private static func startsParagraph(_ next: Item, after previous: Item, all: [Item], median: Double, aspect: Double) -> Bool {
        // Ушли вверх — другая колонка.
        if next.top < previous.top - 0.5 * median { return true }
        // Просвет больше строки.
        if next.top - previous.bottom > 0.75 * median { return true }
        // Красная строка: начало правее предыдущей больше чем на высоту строки.
        if (next.minX - previous.minX) * aspect / median > 1.0 { return true }
        // Предыдущая строка кончилась раньше края колонки и на знаке конца предложения.
        if let last = previous.text.last, terminators.contains(last) {
            let column = all.filter { other in
                let overlap = min(other.maxX, previous.maxX) - max(other.minX, previous.minX)
                return overlap > 0.5 * min(other.maxX - other.minX, previous.maxX - previous.minX)
            }.map(\.maxX).sorted()
            let right = column[min(Int(Double(column.count) * 0.9), column.count - 1)]
            if (right - previous.maxX) * aspect / median > 3 { return true }
        }
        return false
    }
}
