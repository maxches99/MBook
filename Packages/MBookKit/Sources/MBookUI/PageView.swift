#if canImport(UIKit)
import CoreGraphics
import MBookTypeset
import UIKit

/// Одна страница книги. Ничего не хранит между отрисовками: страница — диапазон,
/// картинка выводится из него заново (ARCHITECTURE §4.3).
final class PageView: UIView {
    struct Content {
        let chapter: TypesetChapter
        let page: PageBox
        let images: [String: CGImage]
        let theme: ReaderTheme
        let insets: UIEdgeInsets
        /// Цитаты, выделение и найденное — в порядке отрисовки, снизу вверх.
        let highlights: [PageHighlight]
    }

    private let renderer = PageRenderer()

    var content: Content? {
        didSet {
            backgroundColor = UIColor(cgColor: content?.theme.background ?? UIColor.systemBackground.cgColor)
            updateAccessibility()
            setNeedsDisplay()
        }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = true
        contentMode = .redraw
        isAccessibilityElement = true
        accessibilityTraits = .staticText
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) не используется") }

    var columnSize: CGSize {
        guard let insets = content?.insets else { return bounds.size }
        return CGSize(
            width: bounds.width - insets.left - insets.right,
            height: bounds.height - insets.top - insets.bottom
        )
    }

    /// Раскладка текущей страницы: из неё и рисуем, и ищем сноску под пальцем.
    private(set) var layout: PageLayout?

    override func draw(_ rect: CGRect) {
        guard let content, let context = UIGraphicsGetCurrentContext() else { return }
        context.setFillColor(content.theme.background)
        context.fill(bounds)

        let column = columnSize
        guard column.width > 1, column.height > 1 else { return }
        let layout = currentLayout(for: content, column: column)

        // CoreText рисует в системе координат с осью Y вверх.
        context.textMatrix = .identity
        context.translateBy(x: 0, y: bounds.height)
        context.scaleBy(x: 1, y: -1)
        context.translateBy(x: content.insets.left, y: content.insets.bottom)

        renderer.draw(
            layout: layout,
            chapter: content.chapter,
            in: context,
            theme: content.theme,
            images: content.images,
            highlights: content.highlights
        )
    }

    /// Раскладку пересоздаём, только если сменилась страница или размер колонки:
    /// смена темы или подсветки её не трогает.
    private func currentLayout(for content: Content, column: CGSize) -> PageLayout {
        if let layout, layout.columnSize == column, layoutKey == LayoutKey(content) { return layout }
        let fresh = PageLayout(page: content.page, chapter: content.chapter, columnSize: column)
        layout = fresh
        layoutKey = LayoutKey(content)
        return fresh
    }

    private struct LayoutKey: Equatable {
        let chapter: ObjectIdentifier
        let page: PageBox
        init(_ content: Content) {
            chapter = ObjectIdentifier(content.chapter)
            page = content.page
        }
    }

    private var layoutKey: LayoutKey?

    // MARK: - Сноски

    struct FootnoteHit {
        let mark: FootnoteMark
        /// Прямоугольник маркера в координатах вьюхи — для стрелки поповера.
        let rect: CGRect
    }

    func footnote(at point: CGPoint) -> FootnoteHit? {
        guard let content, let layout else { return nil }
        guard let mark = layout.footnote(at: columnPoint(point, insets: content.insets), in: content.chapter) else {
            return nil
        }
        return FootnoteHit(mark: mark, rect: viewRect(mark.rect, insets: content.insets))
    }

    // MARK: - Выделение

    /// Позиция между символами под точкой вьюхи.
    func stringIndex(at point: CGPoint) -> Int? {
        guard let content, let layout else { return nil }
        return layout.stringIndex(at: columnPoint(point, insets: content.insets))
    }

    func wordRange(at point: CGPoint) -> NSRange? {
        guard let content, let layout else { return nil }
        return layout.wordRange(at: columnPoint(point, insets: content.insets), in: content.chapter)
    }

    /// Видимый диапазон страницы: выделение за его края не выходит.
    var visibleRange: NSRange? { layout?.visibleRange }

    /// Прямоугольники диапазона в координатах вьюхи, сверху вниз.
    func rects(for range: NSRange) -> [CGRect] {
        guard let content, let layout else { return [] }
        return layout.rects(for: range).map { viewRect($0, insets: content.insets) }
    }

    func link(at point: CGPoint) -> LinkMark? {
        guard let content, let layout else { return nil }
        return layout.link(at: columnPoint(point, insets: content.insets), in: content.chapter)
    }

    func footnotes() -> [FootnoteHit] {
        guard let content else { return [] }
        let column = columnSize
        guard column.width > 1, column.height > 1 else { return [] }
        let layout = currentLayout(for: content, column: column)
        return layout.footnotes(in: content.chapter).map {
            FootnoteHit(mark: $0, rect: viewRect($0.rect, insets: content.insets))
        }
    }

    /// Точка вьюхи (Y вниз) → координаты колонки CoreText (Y вверх).
    private func columnPoint(_ point: CGPoint, insets: UIEdgeInsets) -> CGPoint {
        CGPoint(x: point.x - insets.left, y: bounds.height - point.y - insets.bottom)
    }

    private func viewRect(_ rect: CGRect, insets: UIEdgeInsets) -> CGRect {
        CGRect(
            x: rect.minX + insets.left,
            y: bounds.height - insets.bottom - rect.maxY,
            width: rect.width,
            height: rect.height
        )
    }

    /// VoiceOver читает страницу как один элемент: текста диапазона достаточно,
    /// движок синтеза для этого не нужен (ARCHITECTURE §10).
    private func updateAccessibility() {
        guard let content else {
            accessibilityLabel = nil
            return
        }
        var text = (content.chapter.attributed.string as NSString)
            .substring(with: content.page.range)
            .replacingOccurrences(of: "\u{00AD}", with: "")

        // Картинка в тексте — один символ-заполнитель: подменяем его подписью,
        // иначе VoiceOver прочитает страницу с пропуском.
        content.chapter.attributed.enumerateAttribute(
            imageAltAttributeName, in: content.page.range
        ) { value, _, _ in
            guard let alt = value as? String else { return }
            text = text.replacingOccurrences(of: "\u{FFFC}", with: alt, options: [], range: nil)
        }
        accessibilityLabel = text.replacingOccurrences(of: "\u{FFFC}", with: " ")
    }
}
#endif
