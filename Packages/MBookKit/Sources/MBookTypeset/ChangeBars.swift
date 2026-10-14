import CoreGraphics
import CoreText
import Foundation

/// Пометка изменения на полях (ADR-111): тонкая полоса вдоль строк абзаца, который
/// изменился в новой версии книги, или короткий штрих там, где абзац удалили. Как и
/// подсветка, выводится из диапазона в строке главы при каждой отрисовке; что за ней
/// стоит — у читалки, по `id`.
public struct ChangeBar: Hashable, Sendable {
    public enum Kind: Sendable, Hashable {
        /// Абзац изменён или переписан.
        case changed
        /// Абзаца не было, или вся глава новая.
        case inserted
        /// Здесь стоял удалённый абзац.
        case deleted
        /// Только пунктуация — показывается, если включили мелкие правки.
        case minor
    }

    public let id: Int
    /// Диапазон абзаца в строке вёрстки; у удалённого — длина 0.
    public let range: NSRange
    public let kind: Kind

    public init(id: Int, range: NSRange, kind: Kind) {
        self.id = id
        self.range = range
        self.kind = kind
    }
}

/// Полоса на этой странице.
public struct ChangeBarPlacement: Sendable {
    public let bar: ChangeBar
    /// В координатах колонки CoreText (ось Y вверх), слева от текста.
    public let rect: CGRect
}

extension PageLayout {
    public static let changeBarWidth: CGFloat = 3

    /// Где стоят полосы этой страницы: в поле слева (`margin` — его ширина), ближе к
    /// тексту, чем знаки прошлого прочтения, — от верха первой видимой строки абзаца
    /// до низа последней. Абзац, начатый на прошлой странице, тянется с первой строки.
    public func changeBarPlacements(_ bars: [ChangeBar], margin: CGFloat) -> [ChangeBarPlacement] {
        guard !bars.isEmpty, margin > 4 else { return [] }
        let visible = visibleRange
        let width = Self.changeBarWidth
        let x = -min(max(margin * 0.3, 5), 12) - width
        var result: [ChangeBarPlacement] = []
        for bar in bars {
            if bar.range.length == 0 {
                guard NSLocationInRange(bar.range.location, visible) || bar.range.location == NSMaxRange(visible),
                      let line = rects(for: NSRange(location: min(bar.range.location, max(NSMaxRange(visible) - 1, 0)), length: 1)).first
                else { continue }
                // Удалённый абзац — штрих у верхнего края строки, где он стоял.
                let top = bar.range.location >= NSMaxRange(visible) ? line.minY : line.maxY
                result.append(ChangeBarPlacement(bar: bar, rect: CGRect(x: x - 3, y: top - 1.5, width: width + 6, height: 3)))
                continue
            }
            let shown = NSIntersectionRange(bar.range, visible)
            guard shown.length > 0 else { continue }
            let lines = rects(for: shown)
            guard let top = lines.map(\.maxY).max(), let bottom = lines.map(\.minY).min() else { continue }
            result.append(ChangeBarPlacement(bar: bar, rect: CGRect(x: x, y: bottom, width: width, height: max(top - bottom, 4))))
        }
        return result
    }

    /// Полоса под точкой колонки — с запасом под палец.
    public func changeBar(at point: CGPoint, among bars: [ChangeBar], margin: CGFloat) -> ChangeBarPlacement? {
        changeBarPlacements(bars, margin: margin).first { $0.rect.insetBy(dx: -14, dy: -6).contains(point) }
    }
}

extension PageRenderer {
    /// Полосы на полях: изменённое — тёплым, вставленное — зелёным, удалённое —
    /// красным штрихом, мелкая правка — бледно цветом текста.
    public func drawChangeBars(_ placements: [ChangeBarPlacement], in context: CGContext, theme: ReaderTheme) {
        guard !placements.isEmpty else { return }
        context.saveGState()
        for placement in placements {
            context.setFillColor(Self.changeColor(placement.bar.kind, theme: theme))
            let path = CGPath(roundedRect: placement.rect, cornerWidth: 1.5, cornerHeight: 1.5, transform: nil)
            context.addPath(path)
            context.fillPath()
        }
        context.restoreGState()
    }

    public static func changeColor(_ kind: ChangeBar.Kind, theme: ReaderTheme) -> CGColor {
        let dark = theme.isDarkContent
        switch kind {
        case .changed: return CGColor(red: 0.93, green: 0.6, blue: 0.1, alpha: dark ? 0.85 : 0.9)
        case .inserted: return CGColor(red: 0.2, green: 0.68, blue: 0.35, alpha: dark ? 0.85 : 0.9)
        case .deleted: return CGColor(red: 0.86, green: 0.25, blue: 0.22, alpha: 0.9)
        case .minor: return theme.foreground.copy(alpha: 0.3) ?? theme.foreground
        }
    }
}
