import CoreGraphics
import CoreText
import Foundation

extension PageLayout {
    /// Строка страницы: её диапазон в строке вёрстки главы и прямоугольник в координатах
    /// колонки (ось Y вверх) — по высоте от спуска до подъёма, по ширине — набранная часть.
    public struct LineBox: Sendable, Equatable {
        public let range: NSRange
        public let rect: CGRect
    }

    /// Строки страницы сверху вниз — для взгляда (ADR-103): на какой строке глаза,
    /// какие строки последние, что подсветить.
    public var lineBoxes: [LineBox] {
        lines.enumerated().map { index, line in
            var ascent: CGFloat = 0
            var descent: CGFloat = 0
            let width = CTLineGetTypographicBounds(line, &ascent, &descent, nil)
            let range = CTLineGetStringRange(line)
            return LineBox(
                range: NSRange(location: range.location, length: range.length),
                rect: CGRect(x: origins[index].x, y: origins[index].y - descent, width: CGFloat(width), height: ascent + descent)
            )
        }
    }
}
