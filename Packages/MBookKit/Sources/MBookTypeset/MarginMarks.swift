import CoreGraphics
import CoreText
import Foundation

/// Значок на полях (ADR-098): кружок цвета друга с инициалом или реакцией у первой
/// строки пометки; число — сколько ответов в ветке. Как и подсветка, выводится из
/// диапазона в строке главы заново при каждой отрисовке.
public struct MarginMark: @unchecked Sendable, Equatable {
    public enum Side: Sendable { case left, right }

    public let id: UUID
    public let range: NSRange
    public let label: String
    public let color: CGColor
    public let replies: Int
    /// Текст пометки подчёркнут цветом друга — тап по нему тоже открывает ветку.
    public let underline: Bool

    public init(id: UUID, range: NSRange, label: String, color: CGColor, replies: Int = 0, underline: Bool = false) {
        self.id = id
        self.range = range
        self.label = label
        self.color = color
        self.replies = replies
        self.underline = underline
    }
}

extension PageLayout {
    /// Где стоят значки на этой странице — в координатах колонки (ось Y вверх):
    /// в поле с нужной стороны, по середине первой видимой строки пометки. Значки
    /// одной строки не налезают друг на друга: следующий отходит дальше от текста,
    /// а когда поле кончилось — ниже.
    public func marginPlacements(_ marks: [MarginMark], side: MarginMark.Side, margin: CGFloat) -> [(mark: MarginMark, rect: CGRect)] {
        guard !marks.isEmpty, margin > 8 else { return [] }
        let visible = visibleRange
        let diameter = Self.markDiameter(margin: margin)
        var placed: [(mark: MarginMark, rect: CGRect)] = []
        for mark in marks.sorted(by: { $0.range.location < $1.range.location }) {
            var shown = NSIntersectionRange(mark.range.length > 0 ? mark.range : NSRange(location: mark.range.location, length: 1), visible)
            guard shown.length > 0 || NSLocationInRange(mark.range.location, visible) else { continue }
            if shown.length == 0 { shown = NSRange(location: mark.range.location, length: 1) }
            guard let line = rects(for: NSRange(location: shown.location, length: 1)).first ?? rects(for: shown).first else { continue }
            let step = diameter + 3
            var x = side == .left ? -margin / 2 - diameter / 2 : columnSize.width + margin / 2 - diameter / 2
            var y = line.midY - diameter / 2
            var rect = CGRect(x: x, y: y, width: diameter, height: diameter)
            var attempts = 0
            while placed.contains(where: { $0.rect.insetBy(dx: -1, dy: -1).intersects(rect) }), attempts < 12 {
                attempts += 1
                let outward = side == .left ? x - step : x + step
                let fits = side == .left ? outward >= -margin + 1 : outward + diameter <= columnSize.width + margin - 1
                if fits { x = outward } else { y -= step }
                rect = CGRect(x: x, y: y, width: diameter, height: diameter)
            }
            placed.append((mark, rect))
        }
        return placed
    }

    static func markDiameter(margin: CGFloat) -> CGFloat {
        min(20, max(margin - 8, 12))
    }
}

extension PageRenderer {
    /// Значки на полях — поверх всего; контекст в координатах колонки (ось Y вверх).
    public func drawMarginMarks(_ placed: [(mark: MarginMark, rect: CGRect)], in context: CGContext, theme: ReaderTheme) {
        guard !placed.isEmpty else { return }
        context.saveGState()
        context.textMatrix = .identity
        for (mark, rect) in placed {
            context.setFillColor(mark.color)
            context.fillEllipse(in: rect)
            let isLetters = mark.label.unicodeScalars.allSatisfy { CharacterSet.letters.contains($0) || $0 == "?" }
            drawCentered(mark.label, in: rect, size: rect.height * (isLetters ? (mark.label.count > 1 ? 0.42 : 0.52) : 0.6),
                         color: CGColor(gray: 1, alpha: 1), bold: true, context: context)
            if mark.replies > 0 {
                let badge = CGRect(x: rect.maxX - rect.width * 0.38, y: rect.maxY - rect.height * 0.38,
                                   width: rect.width * 0.55, height: rect.height * 0.55)
                context.setFillColor(theme.foreground)
                context.fillEllipse(in: badge)
                drawCentered(mark.replies > 9 ? "9+" : "\(mark.replies)", in: badge, size: badge.height * 0.62,
                             color: theme.background, bold: true, context: context)
            }
        }
        context.restoreGState()
    }

    private func drawCentered(_ text: String, in rect: CGRect, size: CGFloat, color: CGColor, bold: Bool, context: CGContext) {
        let font = CTFontCreateUIFontForLanguage(bold ? .emphasizedSystem : .system, size, nil)
            ?? CTFontCreateWithName("Helvetica-Bold" as CFString, size, nil)
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        let width = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, nil))
        context.textPosition = CGPoint(x: rect.midX - width / 2, y: rect.midY - (ascent - descent) / 2)
        CTLineDraw(line, context)
    }
}
