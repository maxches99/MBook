#if os(macOS)
import AppKit
import MBookDomain
import MBookReader
import MBookTypeset
import SwiftUI

/// Страница книги на Mac: та же вёрстка CoreText, что на iPhone, в NSView.
/// Система координат AppKit — ось Y вверх, как у CoreText, поэтому переворачивать
/// ничего не нужно.
final class MacPageView: NSView {
    struct Content {
        let chapter: TypesetChapter
        let pages: [PageBox]
        let images: [String: CGImage]
        let theme: ReaderTheme
        let insets: NSEdgeInsets
        let gutter: CGFloat
        let columns: Int
        let highlights: [PageHighlight]
    }

    enum Click {
        case footnote(FootnoteMark, rect: CGRect)
        case link(LinkMark)
        case turn(forward: Bool)
        case none
    }

    var content: Content? {
        didSet {
            layouts = []
            needsDisplay = true
        }
    }

    var onClick: ((Click) -> Void)?
    var onTurn: ((Bool) -> Void)?

    private let renderer = PageRenderer()
    private var layouts: [PageLayout] = []
    private var scrollAccumulator: CGFloat = 0

    override var acceptsFirstResponder: Bool { true }
    override var isOpaque: Bool { true }

    var columnSize: CGSize {
        guard let content else { return bounds.size }
        let columns = CGFloat(max(content.columns, 1))
        let width = bounds.width - content.insets.left - content.insets.right - content.gutter * (columns - 1)
        return CGSize(width: width / columns, height: bounds.height - content.insets.top - content.insets.bottom)
    }

    private func columnOriginX(_ index: Int) -> CGFloat {
        guard let content else { return 0 }
        return content.insets.left + CGFloat(index) * (columnSize.width + content.gutter)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        guard let content else {
            NSColor.textBackgroundColor.setFill()
            bounds.fill()
            return
        }
        context.setFillColor(content.theme.background)
        context.fill(bounds)
        let column = columnSize
        guard column.width > 1, column.height > 1 else { return }
        if layouts.count != content.pages.count {
            layouts = content.pages.map { PageLayout(page: $0, chapter: content.chapter, columnSize: column) }
        }
        for (index, layout) in layouts.enumerated() {
            context.saveGState()
            context.textMatrix = .identity
            context.translateBy(x: columnOriginX(index), y: content.insets.bottom)
            renderer.draw(layout: layout, chapter: content.chapter, in: context, theme: content.theme,
                          images: content.images, highlights: content.highlights)
            context.restoreGState()
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        layouts = []
    }

    // MARK: - Мышь, клавиатура, трекпад

    override func mouseUp(with event: NSEvent) {
        simulateClick(at: convert(event.locationInWindow, from: nil))
    }

    /// Клик в точке вида — из мыши и из тестов.
    func simulateClick(at point: CGPoint) {
        onClick?(click(at: point))
    }

    private func click(at point: CGPoint) -> Click {
        if let content, let column = columnIndex(at: point) {
            let local = CGPoint(x: point.x - columnOriginX(column), y: point.y - content.insets.bottom)
            if let mark = layouts[column].footnote(at: local, in: content.chapter) {
                let rect = mark.rect.offsetBy(dx: columnOriginX(column), dy: content.insets.bottom)
                return .footnote(mark, rect: rect)
            }
            if let link = layouts[column].link(at: local, in: content.chapter) { return .link(link) }
        }
        if point.x < bounds.width * 0.2 { return .turn(forward: false) }
        if point.x > bounds.width * 0.8 { return .turn(forward: true) }
        return .none
    }

    private func columnIndex(at point: CGPoint) -> Int? {
        guard !layouts.isEmpty else { return nil }
        let width = columnSize.width
        return (0..<layouts.count).min {
            abs(columnOriginX($0) + width / 2 - point.x) < abs(columnOriginX($1) + width / 2 - point.x)
        }
    }

    override func keyDown(with event: NSEvent) {
        switch event.specialKey {
        case .rightArrow?, .downArrow?, .pageDown?: onTurn?(true)
        case .leftArrow?, .upArrow?, .pageUp?: onTurn?(false)
        default:
            if event.characters == " " {
                onTurn?(!event.modifierFlags.contains(.shift))
            } else {
                super.keyDown(with: event)
            }
        }
    }

    /// Свайп двумя пальцами по трекпаду: одно перелистывание на жест.
    override func scrollWheel(with event: NSEvent) {
        guard event.hasPreciseScrollingDeltas else {
            if event.scrollingDeltaY != 0 { onTurn?(event.scrollingDeltaY < 0) }
            return
        }
        if event.phase == .began { scrollAccumulator = 0 }
        scrollAccumulator += abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY) ? event.scrollingDeltaX : event.scrollingDeltaY
        if event.phase == .ended || event.momentumPhase == .began {
            if scrollAccumulator < -40 { onTurn?(true) }
            if scrollAccumulator > 40 { onTurn?(false) }
            scrollAccumulator = 0
        }
    }

    // MARK: - Доступность

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .staticText }
    override func accessibilityValue() -> Any? {
        guard let content, let first = content.pages.first, let last = content.pages.last else { return nil }
        let range = NSRange(location: first.range.location, length: last.range.location + last.range.length - first.range.location)
        return content.chapter.plainText(in: range)
    }
}

struct MacPageRepresentable: NSViewRepresentable {
    let content: MacPageView.Content?
    let onClick: (MacPageView.Click, NSView) -> Void
    let onTurn: (Bool) -> Void

    func makeNSView(context: Context) -> MacPageView {
        let view = MacPageView()
        DispatchQueue.main.async { view.window?.makeFirstResponder(view) }
        return view
    }

    func updateNSView(_ view: MacPageView, context: Context) {
        view.onClick = { [weak view] click in
            guard let view else { return }
            onClick(click, view)
        }
        view.onTurn = onTurn
        if let content, !same(view.content, content) { view.content = content }
    }

    private func same(_ a: MacPageView.Content?, _ b: MacPageView.Content) -> Bool {
        guard let a else { return false }
        return a.chapter === b.chapter && a.pages == b.pages && a.theme == b.theme && a.columns == b.columns
            && a.insets.left == b.insets.left && a.insets.top == b.insets.top && a.highlights.map(\.range) == b.highlights.map(\.range)
            && a.images.count == b.images.count
    }
}
#endif
