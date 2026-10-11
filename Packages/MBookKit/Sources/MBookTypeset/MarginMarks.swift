import CoreGraphics
import CoreText
import Foundation

/// Знак на поле страницы у строки (ADR-099: «здесь вы остановились на 5 дн.» и заметки
/// прошлого прочтения). Вёрстка знает только где строка и какой знак; что за ним стоит —
/// у читалки, по `id`.
public struct MarginMark: Hashable, Sendable {
    public let id: Int
    /// Позиция в строке главы: знак ставится у строки, где она.
    public let index: Int
    /// Один короткий знак: «‖», «»», «✎».
    public let glyph: String

    public init(id: Int, index: Int, glyph: String) {
        self.id = id
        self.index = index
        self.glyph = glyph
    }
}

/// Знаки у одной строки: рисуется первый, раскрываются все.
public struct MarginPlacement: Sendable {
    public let marks: [MarginMark]
    /// Прямоугольник знака в координатах колонки CoreText (ось Y вверх), слева от неё.
    public let rect: CGRect
}

extension PageLayout {
    /// Сторона знака на поле.
    public static let marginMarkSize: CGFloat = 14

    /// Где стоят знаки этой страницы: на левом поле (`margin` — его ширина) против
    /// строки, на которую приходится позиция; несколько на одной строке — один знак.
    /// Позиции вне страницы пропускаются.
    public func marginPlacements(_ marks: [MarginMark], margin: CGFloat) -> [MarginPlacement] {
        let visible = visibleRange
        var lines: [(rect: CGRect, marks: [MarginMark])] = []
        for mark in marks.sorted(by: { ($0.index, $0.id) < ($1.index, $1.id) }) where NSLocationInRange(mark.index, visible) {
            guard let line = rects(for: NSRange(location: mark.index, length: 1)).first else { continue }
            if let at = lines.firstIndex(where: { abs($0.rect.midY - line.midY) < 2 }) {
                lines[at].marks.append(mark)
            } else {
                lines.append((line, [mark]))
            }
        }
        let size = Self.marginMarkSize
        // Середина поля, но не ближе к краю экрана, чем полсимвола.
        let center = -min(max(margin / 2, size / 2), max(margin, size / 2))
        return lines.map { line in
            MarginPlacement(
                marks: line.marks,
                rect: CGRect(x: center - size / 2, y: line.rect.midY - size / 2, width: size, height: size)
            )
        }
    }

    /// Знак под точкой колонки — с запасом под палец.
    public func marginMark(at point: CGPoint, among marks: [MarginMark], margin: CGFloat) -> MarginPlacement? {
        marginPlacements(marks, margin: margin).first { $0.rect.insetBy(dx: -10, dy: -8).contains(point) }
    }
}

extension PageRenderer {
    /// Знаки на полях — цветом текста, но бледнее: заметки карандашом на полях.
    /// Контекст — в координатах колонки CoreText.
    public func drawMarginMarks(_ placements: [MarginPlacement], in context: CGContext, color: CGColor) {
        guard !placements.isEmpty else { return }
        let font = CTFontCreateUIFontForLanguage(.system, 11, nil) ?? CTFontCreateWithName("Helvetica" as CFString, 11, nil)
        context.saveGState()
        context.textMatrix = .identity
        for placement in placements {
            guard let glyph = placement.marks.first?.glyph else { continue }
            let text = placement.marks.count > 1 ? glyph + "\u{2009}\(placement.marks.count)" : glyph
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
            ]))
            var ascent: CGFloat = 0, descent: CGFloat = 0
            let width = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, nil))
            context.textPosition = CGPoint(
                x: placement.rect.midX - width / 2,
                y: placement.rect.midY - (ascent - descent) / 2
            )
            CTLineDraw(line, context)
        }
        context.restoreGState()
    }
}
