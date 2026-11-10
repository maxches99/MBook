#if os(macOS)
import AppKit
import MBookDomain
import MBookLibrary
import MBookReader
import MBookSharedUI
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
        /// Диапазоны цитат: клик по ним открывает меню цитаты, а не листает.
        var quotes: [NSRange] = []
        /// Слова с точками — реалии (ADR-120): клик открывает карточку.
        var realia: [NSRange] = []
        /// Линейка: строка экрана сквозь колонки (-1 — последняя); nil — нет линейки.
        var focusLine: Int?
        /// Рукописные заметки главы (iPad, ADR-054): на Mac — только показать.
        var inks: [InkNote] = []
        /// Подсказки над словами (ADR-065).
        var hints: [WordHint] = []
        /// Значки друзей на полях (ADR-098).
        var marks: [MarginMark] = []
        /// Отметки прошлого прочтения на полях (ADR-099).
        var pastMarks: [PastMark] = []
        /// Полосы изменений новой версии на полях (ADR-111).
        var changeBars: [ChangeBar] = []
        /// Цветные строки (ADR-112).
        var lineTint = false
        /// Ссылки на список литературы «[12]», «(Иванов, 2019)» (ADR-118): клик — записи.
        var citations: [NSRange] = []
    }

    enum Click {
        case footnote(FootnoteMark, rect: CGRect)
        /// Клик по отметке прошлого прочтения на поле (ADR-099): отметки строки и где знак.
        case pastMarks([PastMark], rect: CGRect)
        /// Клик по полосе изменения новой версии (ADR-111): id полосы и где она.
        case versionChange(Int, rect: CGRect)
        /// Клик по подсказке над словом (ADR-065): подсказка и где она нарисована.
        case hint(WordHint, rect: CGRect)
        case link(LinkMark)
        /// Клик по ссылке на список литературы (ADR-118): её диапазон и где она.
        case citation(NSRange, rect: CGRect)
        /// Клик по цитате: её диапазон и где она нарисована.
        case quote(NSRange, rect: CGRect)
        /// Клик по слову с точками (ADR-120): его диапазон в строке вёрстки.
        case realia(NSRange, rect: CGRect)
        /// Клик по значку друга на полях или по его подчёркнутой цитате (ADR-098).
        case club(UUID, rect: CGRect)
        /// Клик по вставленному переводу или значку «⋯» скрытого (ADR-050): исходный кусок.
        case translation(String)
        case turn(forward: Bool)
        /// Клик по тексту в середине страницы — позиция в строке главы
        /// («читать и слушать» перематывает звук к этому предложению).
        case text(Int)
        case none
    }

    var content: Content? {
        didSet {
            layouts = []
            if oldValue?.chapter !== content?.chapter || oldValue?.pages != content?.pages { selection = nil }
            needsDisplay = true
        }
    }

    var onClick: ((Click) -> Void)?
    var onTurn: ((Bool) -> Void)?
    /// Стрелки вверх и вниз при линейке.
    var onRuler: ((Bool) -> Void)?
    /// Выделение мышью закончено: диапазон и где он нарисован — для панели цитаты.
    var onSelect: ((NSRange, CGRect) -> Void)?
    /// Правый клик: меню для выделения или цитаты под курсором.
    var onMenu: ((NSRange?, CGPoint) -> NSMenu?)?
    /// Чистит края выделения: границы слов, пробелы, видимая часть.
    var normalizeSelection: ((NSRange) -> NSRange?)?

    /// Выделенный мышью кусок строки главы.
    private(set) var selection: NSRange? {
        didSet { if selection != oldValue { needsDisplay = true } }
    }

    private var dragAnchor: NSRange?
    private var didDrag = false

    private let renderer = PageRenderer()
    private let inkImages = InkImageCache()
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

    /// Поле слева от колонки: у первой — отступ страницы, у второй — половина промежутка.
    private func margin(ofColumn index: Int) -> CGFloat {
        guard let content else { return 0 }
        return index == 0 ? content.insets.left : content.gutter / 2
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
        var highlights = content.highlights
        if let selection {
            highlights.append(PageHighlight(range: selection, color: NSColor.selectedTextBackgroundColor.withAlphaComponent(0.6).cgColor))
        }
        let focus = PageFocus.local(content.focusLine, lineCounts: layouts.map(\.lineCount))
        for (index, layout) in layouts.enumerated() {
            context.saveGState()
            context.textMatrix = .identity
            context.translateBy(x: columnOriginX(index), y: content.insets.bottom)
            renderer.draw(layout: layout, chapter: content.chapter, in: context, theme: content.theme,
                          images: content.images, highlights: highlights,
                          focusLine: focus.map { $0.column == index ? $0.line : -2 }, hints: content.hints,
                          lineTint: content.lineTint)
            if !content.changeBars.isEmpty {
                renderer.drawChangeBars(layout.changeBarPlacements(content.changeBars, margin: margin(ofColumn: index)),
                                        in: context, theme: content.theme)
            }
            if !content.pastMarks.isEmpty {
                renderer.drawPastMarks(
                    layout.pastMarkPlacements(content.pastMarks, margin: margin(ofColumn: index)),
                    in: context, color: content.theme.foreground.copy(alpha: 0.5) ?? content.theme.foreground
                )
            }
            context.restoreGState()
        }
        drawMarks(content, in: context)
        drawInks(content, in: context)
    }

    /// Значки друзей экрана — в координатах колонки (как у CoreText) и вьюхи.
    private func placedMarks(_ content: Content) -> [(mark: MarginMark, local: CGRect, column: Int, rect: CGRect)] {
        guard !content.marks.isEmpty else { return [] }
        ensureLayouts()
        return layouts.enumerated().flatMap { index, layout in
            // Разворот: левая страница — значки слева, правая — справа.
            let side: MarginMark.Side = content.columns > 1 && index == 1 ? .right : .left
            let margin = side == .left ? (index == 0 ? content.insets.left : content.gutter) : content.insets.right
            return layout.marginPlacements(content.marks, side: side, margin: margin).map {
                (mark: $0.mark, local: $0.rect, column: index, rect: $0.rect.offsetBy(dx: columnOriginX(index), dy: content.insets.bottom))
            }
        }
    }

    private func drawMarks(_ content: Content, in context: CGContext) {
        let placed = placedMarks(content)
        for column in Set(placed.map(\.column)) {
            context.saveGState()
            context.translateBy(x: columnOriginX(column), y: content.insets.bottom)
            renderer.drawMarginMarks(placed.filter { $0.column == column }.map { ($0.mark, $0.local) }, in: context, theme: content.theme)
            context.restoreGState()
        }
    }

    /// Рукописные заметки — поверх текста, у своих строк. Система координат
    /// вьюхи та же, что у колонки (ось Y вверх), — остаётся сдвинуть на колонку.
    private func drawInks(_ content: Content, in context: CGContext) {
        let placed = InkPlacer.place(content.inks, on: layouts, chapter: content.chapter)
        guard !placed.isEmpty else { return }
        let scale = window?.backingScaleFactor ?? 2
        for ink in placed {
            let rect = InkPlacer.clamp(
                ink.frame.rect.offsetBy(dx: columnOriginX(ink.column), dy: content.insets.bottom),
                within: bounds.width
            )
            guard let image = inkImages.image(for: ink.note, scale: ink.frame.scale * scale, dark: content.theme.isDarkContent) else {
                continue
            }
            context.draw(image, in: rect)
        }
    }

    /// Строк на экране — сумма по колонкам.
    var lineCount: Int {
        ensureLayouts()
        return layouts.reduce(0) { $0 + $1.lineCount }
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        layouts = []
    }

    // MARK: - Мышь, клавиатура, трекпад

    // Выделение как в текстовом поле: протянуть мышью, двойной клик — слово,
    // тройной — абзац. Колонки разворота — один кусок строки главы, поэтому
    // выделение переходит с левой страницы на правую само.

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let point = convert(event.locationInWindow, from: nil)
        didDrag = false
        switch event.clickCount {
        case 2:
            dragAnchor = wordRange(at: point)
            if let word = dragAnchor { setSelection(word) }
        case 3:
            dragAnchor = paragraphRange(at: point)
            if let paragraph = dragAnchor { setSelection(paragraph) }
        default:
            dragAnchor = stringIndex(at: point).map { NSRange(location: $0, length: 0) }
            selection = nil
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let anchor = dragAnchor, let index = stringIndex(at: convert(event.locationInWindow, from: nil)) else { return }
        didDrag = true
        let start = min(anchor.location, index)
        let end = max(anchor.location + anchor.length, index)
        setSelection(NSRange(location: start, length: end - start))
    }

    override func mouseUp(with event: NSEvent) {
        defer { dragAnchor = nil }
        if (didDrag || event.clickCount > 1), let selection {
            onSelect?(selection, selectionRect(selection))
            return
        }
        simulateClick(at: convert(event.locationInWindow, from: nil))
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let point = convert(event.locationInWindow, from: nil)
        return onMenu?(selection, point)
    }

    func setSelection(_ range: NSRange) {
        let visible = visibleRange
        let clipped = visible.map { NSIntersectionRange(range, $0) } ?? range
        selection = normalizeSelection?(clipped) ?? (clipped.length > 0 ? clipped : nil)
    }

    func clearSelection() {
        selection = nil
    }

    /// Что видно в окне: от начала первой страницы разворота до конца последней.
    var visibleRange: NSRange? {
        guard let first = content?.pages.first, let last = content?.pages.last else { return nil }
        return NSRange(location: first.range.location, length: last.range.location + last.range.length - first.range.location)
    }

    /// Позиция в строке главы под точкой окна.
    func stringIndex(at point: CGPoint) -> Int? {
        ensureLayouts()
        guard let content, let column = columnIndex(at: point) else { return nil }
        let local = CGPoint(x: point.x - columnOriginX(column), y: point.y - content.insets.bottom)
        return layouts[column].stringIndex(at: local)
    }

    private func wordRange(at point: CGPoint) -> NSRange? {
        ensureLayouts()
        guard let content, let column = columnIndex(at: point) else { return nil }
        let local = CGPoint(x: point.x - columnOriginX(column), y: point.y - content.insets.bottom)
        return layouts[column].wordRange(at: local, in: content.chapter)
    }

    private func paragraphRange(at point: CGPoint) -> NSRange? {
        guard let content, let index = stringIndex(at: point) else { return nil }
        let string = content.chapter.attributed.string as NSString
        guard index < string.length else { return nil }
        return string.paragraphRange(for: NSRange(location: index, length: 0))
    }

    /// Прямоугольник диапазона в координатах вида — куда показывать поповер.
    func selectionRect(_ range: NSRange) -> CGRect {
        ensureLayouts()
        guard let content else { return .zero }
        var union: CGRect?
        for (index, layout) in layouts.enumerated() {
            for rect in layout.rects(for: range) {
                let moved = rect.offsetBy(dx: columnOriginX(index), dy: content.insets.bottom)
                union = union.map { $0.union(moved) } ?? moved
            }
        }
        return union ?? CGRect(x: bounds.midX, y: bounds.midY, width: 1, height: 1)
    }

    private func ensureLayouts() {
        guard let content, layouts.count != content.pages.count else { return }
        let column = columnSize
        guard column.width > 1, column.height > 1 else { return }
        layouts = content.pages.map { PageLayout(page: $0, chapter: content.chapter, columnSize: column) }
    }

    /// ⌘C — выделенное в буфер обмена.
    @objc func copy(_ sender: Any?) {
        guard let content, let selection else { return }
        let text = content.chapter.plainText(in: selection).replacingOccurrences(of: "\u{2028}", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// Клик в точке вида — из мыши и из тестов.
    func simulateClick(at point: CGPoint) {
        onClick?(click(at: point))
    }

    private func click(at point: CGPoint) -> Click {
        ensureLayouts()
        if let content, let hit = placedMarks(content).first(where: { $0.rect.insetBy(dx: -6, dy: -6).contains(point) }) {
            return .club(hit.mark.id, rect: hit.rect)
        }
        if let content, let column = columnIndex(at: point) {
            let local = CGPoint(x: point.x - columnOriginX(column), y: point.y - content.insets.bottom)
            for mark in content.marks where mark.underline && mark.range.length > 0 {
                if layouts[column].rects(for: mark.range).contains(where: { $0.insetBy(dx: -2, dy: -3).contains(local) }) {
                    return .club(mark.id, rect: selectionRect(mark.range))
                }
            }
        }
        // Полоса изменения (ADR-111) — тоже на поле, раньше зон листания.
        if let content, !content.changeBars.isEmpty {
            for (index, layout) in layouts.enumerated() {
                let local = CGPoint(x: point.x - columnOriginX(index), y: point.y - content.insets.bottom)
                if let placement = layout.changeBar(at: local, among: content.changeBars, margin: margin(ofColumn: index)) {
                    return .versionChange(placement.bar.id,
                                          rect: placement.rect.offsetBy(dx: columnOriginX(index), dy: content.insets.bottom))
                }
            }
        }
        // Знак на поле (ADR-099) — раньше зон листания: поле и есть край страницы.
        if let content, !content.pastMarks.isEmpty {
            for (index, layout) in layouts.enumerated() {
                let local = CGPoint(x: point.x - columnOriginX(index), y: point.y - content.insets.bottom)
                if let placement = layout.pastMark(at: local, among: content.pastMarks, margin: margin(ofColumn: index)) {
                    return .pastMarks(placement.marks,
                                      rect: placement.rect.offsetBy(dx: columnOriginX(index), dy: content.insets.bottom))
                }
            }
        }
        if let content, let column = columnIndex(at: point) {
            let local = CGPoint(x: point.x - columnOriginX(column), y: point.y - content.insets.bottom)
            if !content.hints.isEmpty, let hint = layouts[column].hint(at: local, among: content.hints, in: content.chapter) {
                let rect = layouts[column].hintPlacements([hint], in: content.chapter).first?.textRect
                    .offsetBy(dx: columnOriginX(column), dy: content.insets.bottom)
                return .hint(hint, rect: rect ?? CGRect(x: point.x, y: point.y, width: 1, height: 1))
            }
            if let mark = layouts[column].footnote(at: local, in: content.chapter) {
                let rect = mark.rect.offsetBy(dx: columnOriginX(column), dy: content.insets.bottom)
                return .footnote(mark, rect: rect)
            }
            if let link = layouts[column].link(at: local, in: content.chapter) { return .link(link) }
            if !content.citations.isEmpty, let index = layouts[column].stringIndex(at: local),
               let citation = content.citations.first(where: { NSLocationInRange(index, $0) }),
               layouts[column].rects(for: citation).contains(where: { $0.insetBy(dx: -3, dy: -3).contains(local) }) {
                return .citation(citation, rect: selectionRect(citation))
            }
            // Сноска внизу страницы (ADR-084): у краёв клик листает, посередине — сноска целиком.
            if point.x >= bounds.width * 0.2, point.x <= bounds.width * 0.8,
               let mark = layouts[column].bottomFootnote(at: local, in: content.chapter) {
                return .footnote(mark, rect: mark.rect.offsetBy(dx: columnOriginX(column), dy: content.insets.bottom))
            }
            if !content.realia.isEmpty, let index = layouts[column].stringIndex(at: local),
               let word = content.realia.first(where: { NSLocationInRange(index, $0) }),
               layouts[column].rects(for: word).contains(where: { $0.insetBy(dx: -2, dy: -4).contains(local) }) {
                return .realia(word, rect: selectionRect(word))
            }
            if let index = layouts[column].stringIndex(at: local),
               let quote = content.quotes.first(where: { NSLocationInRange(index, $0) }),
               layouts[column].rects(for: quote).contains(where: { $0.insetBy(dx: -2, dy: -2).contains(local) }) {
                return .quote(quote, rect: selectionRect(quote))
            }
            if let source = layouts[column].collapsedTranslation(at: local, in: content.chapter) { return .translation(source) }
            // Клик по самому переводу — скрыть его; у краёв страницы клик листает.
            if point.x >= bounds.width * 0.2, point.x <= bounds.width * 0.8,
               let index = layouts[column].stringIndex(at: local),
               let range = content.chapter.translationRange(containing: index),
               let source = content.chapter.translationSource(at: index),
               layouts[column].rects(for: range).contains(where: { $0.insetBy(dx: -2, dy: -2).contains(local) }) {
                return .translation(source)
            }
        }
        if point.x < bounds.width * 0.2 { return .turn(forward: false) }
        if point.x > bounds.width * 0.8 { return .turn(forward: true) }
        if let content, let column = columnIndex(at: point) {
            let local = CGPoint(x: point.x - columnOriginX(column), y: point.y - content.insets.bottom)
            if let word = layouts[column].wordRange(at: local, in: content.chapter),
               layouts[column].rects(for: word).contains(where: { $0.insetBy(dx: -3, dy: -3).contains(local) }) {
                return .text(word.location)
            }
        }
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
        case _ where event.keyCode == 53 && selection != nil:  // Esc снимает выделение
            selection = nil
        case .downArrow? where content?.focusLine != nil: onRuler?(true)
        case .upArrow? where content?.focusLine != nil: onRuler?(false)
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
        ensureLayouts()
        // Сноски внизу страницы (ADR-084) — после текста.
        let notes = layouts.compactMap(\.bottomFootnotesSpoken)
        return ([content.chapter.plainText(in: range)] + notes).joined(separator: "\n")
    }
}

struct MacPageRepresentable: NSViewRepresentable {
    let content: MacPageView.Content?
    let onClick: (MacPageView.Click, NSView) -> Void
    let onTurn: (Bool) -> Void
    var onSelect: ((NSRange, CGRect, MacPageView) -> Void)?
    var onMenu: ((NSRange?, CGPoint, MacPageView) -> NSMenu?)?
    var normalizeSelection: ((NSRange) -> NSRange?)?
    var onRuler: ((Bool, MacPageView) -> Void)?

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
        view.onSelect = { [weak view] range, rect in
            guard let view else { return }
            onSelect?(range, rect, view)
        }
        view.onMenu = { [weak view] range, point in
            guard let view else { return nil }
            return onMenu?(range, point, view)
        }
        view.normalizeSelection = normalizeSelection
        view.onRuler = { [weak view] forward in
            guard let view else { return }
            onRuler?(forward, view)
        }
        if let content, !same(view.content, content) { view.content = content }
    }

    private func same(_ a: MacPageView.Content?, _ b: MacPageView.Content) -> Bool {
        guard let a else { return false }
        return a.chapter === b.chapter && a.pages == b.pages && a.theme == b.theme && a.columns == b.columns
            && a.insets.left == b.insets.left && a.insets.top == b.insets.top && a.highlights.map(\.range) == b.highlights.map(\.range)
            && a.highlights.map(\.color) == b.highlights.map(\.color) && a.quotes == b.quotes && a.realia == b.realia
            && a.focusLine == b.focusLine
            && a.images.count == b.images.count && a.inks == b.inks && a.hints == b.hints && a.marks == b.marks
            && a.pastMarks == b.pastMarks && a.changeBars == b.changeBars && a.highlights.map(\.style) == b.highlights.map(\.style)
    }
}
#endif
