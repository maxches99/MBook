#if canImport(UIKit)
import CoreGraphics
import MBookDomain
import MBookLibrary
import MBookReader
import MBookSharedUI
import MBookTypeset
import UIKit

/// Экран книги: одна страница или разворот из двух колонок (iPad, альбомная
/// ориентация — ARCHITECTURE §9). Ничего не хранит между отрисовками: страница —
/// диапазон, картинка выводится из него заново (ARCHITECTURE §4.3).
final class PageView: UIView {
    struct Content {
        let chapter: TypesetChapter
        /// Одна или две страницы главы, слева направо.
        let pages: [PageBox]
        let images: [String: CGImage]
        let theme: ReaderTheme
        let insets: UIEdgeInsets
        /// Промежуток между колонками разворота.
        let gutter: CGFloat
        /// Цитаты, выделение и найденное — в порядке отрисовки, снизу вверх.
        let highlights: [PageHighlight]
        /// Сколько колонок у экрана. В развороте последняя страница главы может
        /// остаться одна — правая колонка тогда пустая, а не растянутая.
        let columns: Int
        /// Линейка: строка экрана, которую не приглушаем (сквозь колонки; -1 —
        /// последняя). nil — линейки нет.
        var focusLine: Int?
        /// Рукописные заметки главы (ADR-054). Те, что сейчас на холсте рисования,
        /// сюда не попадают — иначе заметка была бы нарисована дважды.
        var inks: [InkNote] = []
        /// Подсказки над словами (ADR-065): рисуются в зазоре между строками.
        var hints: [WordHint] = []
        /// Значки друзей на полях (ADR-098).
        var marks: [MarginMark] = []
        /// Отметки прошлого прочтения на полях (ADR-099).
        var pastMarks: [PastMark] = []
        /// Полосы изменений новой версии на полях (ADR-111).
        var changeBars: [ChangeBar] = []
        /// Цветные строки (ADR-112): переход цвета по строкам кадра.
        var lineTint = false

        var page: PageBox { pages[0] }

        /// Та же картинка: SwiftUI дёргает обновление на любое изменение модели,
        /// и без этой проверки каждая мелочь в подвале перерисовывала бы страницу.
        func draws(like other: Content) -> Bool {
            chapter === other.chapter && pages == other.pages && theme == other.theme
                && insets == other.insets && gutter == other.gutter && columns == other.columns
                && highlights == other.highlights && images.count == other.images.count
                && focusLine == other.focusLine && inks == other.inks && hints == other.hints && marks == other.marks
                && pastMarks == other.pastMarks && changeBars == other.changeBars && lineTint == other.lineTint
        }
    }

    private let renderer = PageRenderer()
    private let inkImages = InkImageCache()
    /// Страница нарисована — для замера открытия книги.
    var onDraw: (() -> Void)?

    var content: Content? {
        didSet {
            if let oldValue, let content, oldValue.draws(like: content) { return }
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

    /// Размер одной колонки текста.
    var columnSize: CGSize {
        guard let content else { return bounds.size }
        let insets = content.insets
        let columns = CGFloat(max(content.columns, 1))
        let width = bounds.width - insets.left - insets.right - content.gutter * (columns - 1)
        return CGSize(width: width / columns, height: bounds.height - insets.top - insets.bottom)
    }

    /// Левый край колонки в координатах вьюхи.
    private func columnOriginX(_ index: Int) -> CGFloat {
        guard let content else { return 0 }
        return content.insets.left + CGFloat(index) * (columnSize.width + content.gutter)
    }

    /// Раскладки видимых колонок: из них и рисуем, и ищем, что под пальцем.
    private(set) var layouts: [PageLayout] = []
    private var layoutKey: LayoutKey?

    override func draw(_ rect: CGRect) {
        guard let content, let context = UIGraphicsGetCurrentContext() else { return }
        let signposter = Trace.signposter
        let interval = signposter.beginInterval("Отрисовка страницы", id: signposter.makeSignpostID())
        defer {
            signposter.endInterval("Отрисовка страницы", interval)
            onDraw?()
        }
        context.setFillColor(content.theme.background)
        context.fill(bounds)

        let column = columnSize
        guard column.width > 1, column.height > 1 else { return }
        let layouts = currentLayouts(for: content, column: column)
        if content.columns > 1 { drawSpine(in: context, content: content) }

        let focus = PageFocus.local(content.focusLine, lineCounts: layouts.map(\.lineCount))
        for (index, layout) in layouts.enumerated() {
            context.saveGState()
            // CoreText рисует в системе координат с осью Y вверх.
            context.textMatrix = .identity
            context.translateBy(x: 0, y: bounds.height)
            context.scaleBy(x: 1, y: -1)
            context.translateBy(x: columnOriginX(index), y: content.insets.bottom)
            renderer.draw(
                layout: layout,
                chapter: content.chapter,
                in: context,
                theme: content.theme,
                images: content.images,
                highlights: content.highlights,
                focusLine: focus.map { $0.column == index ? $0.line : -2 },
                hints: content.hints,
                lineTint: content.lineTint
            )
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
        drawMarks(content)
        drawInks(content)
    }

    // MARK: - Значки друзей на полях

    /// Где стоят значки экрана — в координатах вьюхи; для отрисовки и попадания.
    private func placedMarks(_ content: Content) -> [(mark: MarginMark, rect: CGRect, column: Int, local: CGRect)] {
        guard !content.marks.isEmpty else { return [] }
        return ensureLayouts().enumerated().flatMap { index, layout in
            // Разворот: левая страница — значки слева, правая — справа, как поля книги.
            let side: MarginMark.Side = content.columns > 1 && index == 1 ? .right : .left
            let margin = side == .left ? (index == 0 ? content.insets.left : content.gutter) : content.insets.right
            return layout.marginPlacements(content.marks, side: side, margin: margin).map {
                (mark: $0.mark, rect: viewRect($0.rect, column: index), column: index, local: $0.rect)
            }
        }
    }

    private func drawMarks(_ content: Content) {
        let placed = placedMarks(content)
        guard !placed.isEmpty, let context = UIGraphicsGetCurrentContext() else { return }
        for column in Set(placed.map(\.column)) {
            context.saveGState()
            context.translateBy(x: 0, y: bounds.height)
            context.scaleBy(x: 1, y: -1)
            context.translateBy(x: columnOriginX(column), y: content.insets.bottom)
            renderer.drawMarginMarks(placed.filter { $0.column == column }.map { ($0.mark, $0.local) }, in: context, theme: content.theme)
            context.restoreGState()
        }
    }

    /// Значок или подчёркнутая цитата друга под пальцем — id ветки и где показать поповер.
    func marginMark(at point: CGPoint) -> (id: UUID, rect: CGRect)? {
        guard let content, !content.marks.isEmpty else { return nil }
        if let hit = placedMarks(content).first(where: { $0.rect.insetBy(dx: -10, dy: -10).contains(point) }) {
            return (hit.mark.id, hit.rect)
        }
        for mark in content.marks where mark.underline && mark.range.length > 0 {
            let rects = rects(for: mark.range)
            if rects.contains(where: { $0.insetBy(dx: -2, dy: -3).contains(point) }) {
                return (mark.id, rects.first ?? CGRect(origin: point, size: .zero))
            }
        }
        return nil
    }

    /// Рукописные заметки — поверх текста, у своих строк.
    private func drawInks(_ content: Content) {
        let dark = content.theme.isDarkContent
        let scale = window?.screen.scale ?? traitCollection.displayScale
        for ink in placedInks(content.inks) {
            guard let image = inkImages.image(for: ink.note, scale: ink.scale * scale, dark: dark) else { continue }
            UIImage(cgImage: image).draw(in: ink.rect)
        }
    }

    /// Строк на экране — сумма по колонкам.
    var lineCount: Int { layouts.reduce(0) { $0 + $1.lineCount } }

    /// Корешок разворота: едва заметная тень посередине промежутка, как сгиб
    /// раскрытой книги. Цвет — от цвета текста, чтобы работал в любой теме.
    private func drawSpine(in context: CGContext, content: Content) {
        let center = columnOriginX(1) - content.gutter / 2
        let width = min(content.gutter, 36)
        let ink = UIColor(cgColor: content.theme.foreground)
        let colors = [ink.withAlphaComponent(0), ink.withAlphaComponent(0.07), ink.withAlphaComponent(0)]
            .map(\.cgColor) as CFArray
        guard let gradient = CGGradient(colorsSpace: nil, colors: colors, locations: [0, 0.5, 1]) else { return }
        context.saveGState()
        context.clip(to: CGRect(x: center - width / 2, y: 0, width: width, height: bounds.height))
        context.drawLinearGradient(
            gradient,
            start: CGPoint(x: center - width / 2, y: 0),
            end: CGPoint(x: center + width / 2, y: 0),
            options: []
        )
        context.restoreGState()
    }

    /// Раскладки пересоздаём, только если сменились страницы или размер колонки:
    /// смена темы или подсветки их не трогает.
    private func currentLayouts(for content: Content, column: CGSize) -> [PageLayout] {
        let key = LayoutKey(content, column: column)
        if key == layoutKey, layouts.count == content.pages.count { return layouts }
        layouts = content.pages.map { PageLayout(page: $0, chapter: content.chapter, columnSize: column) }
        layoutKey = key
        return layouts
    }

    private struct LayoutKey: Equatable {
        let chapter: ObjectIdentifier
        let pages: [PageBox]
        let column: CGSize

        init(_ content: Content, column: CGSize) {
            chapter = ObjectIdentifier(content.chapter)
            pages = content.pages
            self.column = column
        }
    }

    // MARK: - Колонки и координаты

    /// Колонка под точкой: ближайшая по горизонтали, чтобы тап в промежутке
    /// между колонками тоже попадал в текст.
    private func columnIndex(at point: CGPoint) -> Int? {
        guard !layouts.isEmpty else { return nil }
        let width = columnSize.width
        return (0..<layouts.count).min { a, b in
            abs(columnOriginX(a) + width / 2 - point.x) < abs(columnOriginX(b) + width / 2 - point.x)
        }
    }

    /// Точка вьюхи (Y вниз) → координаты колонки CoreText (Y вверх).
    private func columnPoint(_ point: CGPoint, column: Int) -> CGPoint {
        let bottom = content?.insets.bottom ?? 0
        return CGPoint(x: point.x - columnOriginX(column), y: bounds.height - point.y - bottom)
    }

    func viewRect(_ rect: CGRect, column: Int) -> CGRect {
        let bottom = content?.insets.bottom ?? 0
        return CGRect(
            x: rect.minX + columnOriginX(column),
            y: bounds.height - bottom - rect.maxY,
            width: rect.width,
            height: rect.height
        )
    }

    /// Поле слева от колонки: у первой — отступ страницы, у второй — половина промежутка.
    private func margin(ofColumn index: Int) -> CGFloat {
        guard let content else { return 0 }
        return index == 0 ? content.insets.left : content.gutter / 2
    }

    // MARK: - Отметки на полях (ADR-099)

    struct PastMarkHit {
        let marks: [PastMark]
        /// Где знак — в координатах вьюхи, для стрелки поповера.
        let rect: CGRect
    }

    /// Знак на поле под пальцем: ближайшая колонка — та, чьё поле слева от точки.
    func pastMark(at point: CGPoint) -> PastMarkHit? {
        guard let content, !content.pastMarks.isEmpty else { return nil }
        let layouts = ensureLayouts()
        for (index, layout) in layouts.enumerated() {
            let local = columnPoint(point, column: index)
            if let placement = layout.pastMark(at: local, among: content.pastMarks, margin: margin(ofColumn: index)) {
                return PastMarkHit(marks: placement.marks, rect: viewRect(placement.rect, column: index))
            }
        }
        return nil
    }

    // MARK: - Полосы изменений (ADR-111)

    /// Полоса изменения под пальцем: id и где она — для стрелки поповера.
    func changeBar(at point: CGPoint) -> (id: Int, rect: CGRect)? {
        guard let content, !content.changeBars.isEmpty else { return nil }
        for (index, layout) in ensureLayouts().enumerated() {
            let local = columnPoint(point, column: index)
            if let placement = layout.changeBar(at: local, among: content.changeBars, margin: margin(ofColumn: index)) {
                return (placement.bar.id, viewRect(placement.rect, column: index))
            }
        }
        return nil
    }

    // MARK: - Сноски и ссылки

    struct FootnoteHit {
        let mark: FootnoteMark
        /// Прямоугольник маркера в координатах вьюхи — для стрелки поповера.
        let rect: CGRect
    }

    func footnote(at point: CGPoint) -> FootnoteHit? {
        guard let content, let column = columnIndex(at: point) else { return nil }
        guard let mark = layouts[column].footnote(at: columnPoint(point, column: column), in: content.chapter) else {
            return nil
        }
        return FootnoteHit(mark: mark, rect: viewRect(mark.rect, column: column))
    }

    /// Сноска внизу страницы под пальцем (ADR-084).
    func bottomFootnote(at point: CGPoint) -> FootnoteHit? {
        guard let content, let column = columnIndex(at: point) else { return nil }
        guard let mark = layouts[column].bottomFootnote(at: columnPoint(point, column: column), in: content.chapter) else {
            return nil
        }
        return FootnoteHit(mark: mark, rect: viewRect(mark.rect, column: column))
    }

    func footnotes() -> [FootnoteHit] {
        guard let content else { return [] }
        let column = columnSize
        guard column.width > 1, column.height > 1 else { return [] }
        return currentLayouts(for: content, column: column).enumerated().flatMap { index, layout in
            layout.footnotes(in: content.chapter).map {
                FootnoteHit(mark: $0, rect: viewRect($0.rect, column: index))
            }
        }
    }

    func link(at point: CGPoint) -> LinkMark? {
        guard let content, let column = columnIndex(at: point) else { return nil }
        return layouts[column].link(at: columnPoint(point, column: column), in: content.chapter)
    }

    /// Значок скрытого перевода под пальцем — исходный кусок (ADR-050).
    func collapsedTranslation(at point: CGPoint) -> String? {
        guard let content, let column = columnIndex(at: point) else { return nil }
        return layouts[column].collapsedTranslation(at: columnPoint(point, column: column), in: content.chapter)
    }

    /// Подсказка над словом под пальцем (ADR-065).
    func wordHint(at point: CGPoint) -> WordHint? {
        guard let content, !content.hints.isEmpty, let column = columnIndex(at: point) else { return nil }
        return layouts[column].hint(at: columnPoint(point, column: column), among: content.hints, in: content.chapter)
    }

    // MARK: - Выделение

    /// Позиция между символами под точкой вьюхи.
    func stringIndex(at point: CGPoint) -> Int? {
        guard let column = columnIndex(at: point) else { return nil }
        return layouts[column].stringIndex(at: columnPoint(point, column: column))
    }

    func wordRange(at point: CGPoint) -> NSRange? {
        guard let content, let column = columnIndex(at: point) else { return nil }
        return layouts[column].wordRange(at: columnPoint(point, column: column), in: content.chapter)
    }

    /// Видимый диапазон экрана — от начала первой колонки до конца последней.
    var visibleRange: NSRange? {
        guard let first = layouts.first?.visibleRange, let last = layouts.last?.visibleRange else { return nil }
        return NSRange(location: first.location, length: last.location + last.length - first.location)
    }

    /// Прямоугольники диапазона в координатах вьюхи, сверху вниз и слева направо.
    func rects(for range: NSRange) -> [CGRect] {
        layouts.enumerated().flatMap { index, layout in
            layout.rects(for: range).map { viewRect($0, column: index) }
        }
    }

    // MARK: - Рукописные заметки

    /// Раскладки под текущее содержимое — когда их спрашивают до отрисовки.
    func ensureLayouts() -> [PageLayout] {
        guard let content else { return [] }
        let column = columnSize
        guard column.width > 1, column.height > 1 else { return [] }
        return currentLayouts(for: content, column: column)
    }

    /// Заметки, чей якорь на этом экране, — в координатах вьюхи (ось Y вниз).
    func placedInks(_ notes: [InkNote]) -> [(note: InkNote, rect: CGRect, scale: CGFloat)] {
        guard let content else { return [] }
        let layouts = ensureLayouts()
        return InkPlacer.place(notes, on: layouts, chapter: content.chapter).map { ink in
            (ink.note, InkPlacer.clamp(viewRect(ink.frame.rect, column: ink.column), within: bounds.width), ink.frame.scale)
        }
    }

    /// Привязка нарисованного к тексту экрана: рамка рисунка — в координатах вьюхи.
    /// Колонка — та, над которой середина рисунка (в развороте поле между колонками
    /// принадлежит ближайшей).
    func inkAnchor(for rect: CGRect) -> (chapter: TypesetChapter, anchor: InkAnchor)? {
        guard let content else { return nil }
        let layouts = ensureLayouts()
        guard !layouts.isEmpty, let column = columnIndex(at: CGPoint(x: rect.midX, y: rect.midY)) else { return nil }
        let bottom = content.insets.bottom
        let local = CGRect(
            x: rect.minX - columnOriginX(column), y: bounds.height - bottom - rect.maxY,
            width: rect.width, height: rect.height
        )
        return layouts[column].inkAnchor(for: local, in: content.chapter).map { (content.chapter, $0) }
    }

    /// Штрих — подчёркивание или обводка текста? Диапазон строки вёрстки или nil.
    func inkMarkRange(points: [CGPoint]) -> NSRange? {
        guard let content, let first = points.first else { return nil }
        let layouts = ensureLayouts()
        let center = points.dropFirst().reduce(first) { CGPoint(x: $0.x + $1.x, y: $0.y + $1.y) }
        let count = CGFloat(points.count)
        guard !layouts.isEmpty, let column = columnIndex(at: CGPoint(x: center.x / count, y: center.y / count)) else { return nil }
        return layouts[column].inkMarkRange(points: points.map { columnPoint($0, column: column) }, in: content.chapter)
    }

    // MARK: - Доступность

    /// VoiceOver читает экран как один элемент: текста диапазона достаточно,
    /// движок синтеза для этого не нужен (ARCHITECTURE §10).
    private func updateAccessibility() {
        guard let content, let first = content.pages.first, let last = content.pages.last else {
            accessibilityLabel = nil
            return
        }
        let range = NSRange(location: first.range.location,
                            length: last.range.location + last.range.length - first.range.location)
        var text = (content.chapter.attributed.string as NSString)
            .substring(with: range)
            .replacingOccurrences(of: "\u{00AD}", with: "")

        // Картинка в тексте — один символ-заполнитель: подменяем его подписью,
        // иначе VoiceOver прочитает страницу с пропуском.
        content.chapter.attributed.enumerateAttribute(imageAltAttributeName, in: range) { value, _, _ in
            guard let alt = value as? String else { return }
            text = text.replacingOccurrences(of: "\u{FFFC}", with: alt, options: [], range: nil)
        }
        text = text.replacingOccurrences(of: "\u{FFFC}", with: " ")
        // Сноски внизу страницы (ADR-084) — после текста, как их читают в книге.
        let notes = ensureLayouts().compactMap(\.bottomFootnotesSpoken)
        if !notes.isEmpty { text += "\n" + notes.joined(separator: "\n") }
        accessibilityLabel = text
    }
}
#endif
