import CoreGraphics
import CoreText
import Foundation
import MBookDomain

/// Ссылка на сноску, видимая на странице.
public struct FootnoteMark: Sendable, Hashable {
    public let id: String
    /// Текст маркера без скобок: «1», «*».
    public let label: String
    public let range: NSRange
    /// Где маркер нарисован, в координатах колонки (ось Y вверх).
    public let rect: CGRect
}

/// Ссылка, видимая на странице. Может переноситься на следующую строку,
/// поэтому прямоугольников несколько.
public struct LinkMark: Sendable, Hashable {
    public let target: LinkTarget
    public let range: NSRange
    public let rects: [CGRect]
}

/// Разложенная страница: тот же `CTFrame`, что считал пагинатор. Из него и рисуем,
/// и отвечаем на вопрос «что под пальцем» — иначе попадание и картинка разъедутся.
/// `CTFrame` после создания не меняется — отсюда `@unchecked Sendable`.
public final class PageLayout: @unchecked Sendable {
    public let frame: CTFrame
    public let columnSize: CGSize
    let lines: [CTLine]
    let origins: [CGPoint]

    public init(page: PageBox, chapter: TypesetChapter, columnSize: CGSize) {
        let framesetter = CTFramesetterCreateWithAttributedString(chapter.attributed)
        let path = CGPath(rect: CGRect(origin: .zero, size: columnSize), transform: nil)
        frame = CTFramesetterCreateFrame(
            framesetter,
            CFRange(location: page.range.location, length: page.range.length),
            path,
            nil
        )
        self.columnSize = columnSize
        lines = (CTFrameGetLines(frame) as? [CTLine]) ?? []
        var origins = [CGPoint](repeating: .zero, count: lines.count)
        CTFrameGetLineOrigins(frame, CFRange(location: 0, length: 0), &origins)
        self.origins = origins
    }

    /// Прямоугольники, которые занимает диапазон строки главы, — по одному на строку.
    public func rects(for range: NSRange) -> [CGRect] {
        guard range.length > 0 else { return [] }
        var result: [CGRect] = []
        for (index, line) in lines.enumerated() {
            let lineRange = CTLineGetStringRange(line)
            let start = max(range.location, Int(lineRange.location))
            let end = min(range.location + range.length, Int(lineRange.location + lineRange.length))
            guard start < end else { continue }

            var ascent: CGFloat = 0
            var descent: CGFloat = 0
            CTLineGetTypographicBounds(line, &ascent, &descent, nil)
            let left = CTLineGetOffsetForStringIndex(line, start, nil)
            let right = CTLineGetOffsetForStringIndex(line, end, nil)
            result.append(CGRect(
                x: origins[index].x + min(left, right),
                y: origins[index].y - descent,
                width: abs(right - left),
                height: ascent + descent
            ))
        }
        return result
    }

    /// Все ссылки на сноски на странице — для попадания пальцем и для VoiceOver.
    public func footnotes(in chapter: TypesetChapter) -> [FootnoteMark] {
        let visible = CTFrameGetVisibleStringRange(frame)
        let range = NSRange(location: visible.location, length: visible.length)
        guard range.length > 0 else { return [] }
        let string = chapter.attributed.string as NSString

        var marks: [FootnoteMark] = []
        chapter.attributed.enumerateAttribute(footnoteAttributeName, in: range) { value, subrange, _ in
            guard let id = value as? String, let rect = rects(for: subrange).first else { return }
            let label = string.substring(with: subrange)
                .replacingOccurrences(of: "\u{00AD}", with: "")
                .trimmingCharacters(in: CharacterSet(charactersIn: "[]() ").union(.whitespaces))
            marks.append(FootnoteMark(id: id, label: label, range: subrange, rect: rect))
        }
        return marks
    }

    /// Сноска под пальцем. Маркер крошечный — верхний индекс в пару символов, —
    /// поэтому зона попадания заметно шире нарисованного.
    public func footnote(at point: CGPoint, in chapter: TypesetChapter, tolerance: CGFloat = 16) -> FootnoteMark? {
        footnotes(in: chapter)
            .filter { $0.rect.insetBy(dx: -tolerance, dy: -tolerance).contains(point) }
            .min { distance($0.rect, point) < distance($1.rect, point) }
    }

    /// Все ссылки на странице — внутренние и внешние.
    public func links(in chapter: TypesetChapter) -> [LinkMark] {
        let visible = CTFrameGetVisibleStringRange(frame)
        let range = NSRange(location: visible.location, length: visible.length)
        guard range.length > 0 else { return [] }
        var marks: [LinkMark] = []
        chapter.attributed.enumerateAttribute(linkAttributeName, in: range) { value, subrange, _ in
            guard let target = value as? String else { return }
            marks.append(LinkMark(target: .internalAnchor(target), range: subrange, rects: rects(for: subrange)))
        }
        chapter.attributed.enumerateAttribute(externalLinkAttributeName, in: range) { value, subrange, _ in
            guard let string = value as? String, let url = URL(string: string) else { return }
            marks.append(LinkMark(target: .external(url), range: subrange, rects: rects(for: subrange)))
        }
        return marks
    }

    /// Ссылка под пальцем. Запас меньше, чем у сноски: ссылка — это слова,
    /// в них и так легко попасть, а лишний запас съедает зоны листания.
    public func link(at point: CGPoint, in chapter: TypesetChapter, tolerance: CGFloat = 4) -> LinkMark? {
        links(in: chapter).first { mark in
            mark.rects.contains { $0.insetBy(dx: -tolerance, dy: -tolerance).contains(point) }
        }
    }

    private func distance(_ rect: CGRect, _ point: CGPoint) -> CGFloat {
        hypot(rect.midX - point.x, rect.midY - point.y)
    }
}

/// Отрисовка страницы из `PageLayout`.
public struct PageRenderer: Sendable {
    public init() {}

    /// Контекст должен быть уже в системе координат CoreText (ось Y вверх).
    public func draw(
        layout: PageLayout,
        chapter: TypesetChapter,
        in context: CGContext,
        theme: ReaderTheme,
        images: [String: CGImage],
        highlight: NSRange? = nil
    ) {
        if let highlight {
            context.saveGState()
            context.setFillColor(theme.searchHighlight)
            for rect in layout.rects(for: highlight) {
                context.fill(rect.insetBy(dx: -1, dy: 0))
            }
            context.restoreGState()
        }
        drawText(layout, context: context, theme: theme)
        drawHyphens(layout, chapter: chapter, context: context, theme: theme)
        drawImages(layout, context: context, images: images)
    }

    /// Текст рисуется по прогонам, а не одним `CTFrameDraw`: так цвет ссылок и сносок
    /// берётся из темы в момент отрисовки, и смена темы не требует перевёрстки.
    private func drawText(_ layout: PageLayout, context: CGContext, theme: ReaderTheme) {
        for (index, line) in layout.lines.enumerated() {
            guard let runs = CTLineGetGlyphRuns(line) as? [CTRun] else { continue }
            for run in runs {
                let attributes = CTRunGetAttributes(run) as NSDictionary
                let isLink = attributes[footnoteAttributeName] != nil
                    || attributes[linkAttributeName] != nil
                    || attributes[externalLinkAttributeName] != nil
                context.setFillColor(isLink ? theme.link : theme.foreground)
                context.textPosition = layout.origins[index]
                CTRunDraw(run, context, CFRange(location: 0, length: 0))
            }
        }
        context.setFillColor(theme.foreground)
    }

    /// CoreText разрывает строку по мягкому переносу, но сам дефис не рисует —
    /// дорисовываем его в конце такой строки.
    private func drawHyphens(_ layout: PageLayout, chapter: TypesetChapter, context: CGContext, theme: ReaderTheme) {
        let string = chapter.attributed.string as NSString
        for (index, line) in layout.lines.enumerated() {
            let range = CTLineGetStringRange(line)
            let last = Int(range.location + range.length) - 1
            guard last >= 0, last < string.length, string.character(at: last) == 0x00AD else { continue }
            guard let font = chapter.attributed.attribute(
                NSAttributedString.Key(kCTFontAttributeName as String), at: last, effectiveRange: nil
            ) else { continue }

            let width = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
            let hyphen = CTLineCreateWithAttributedString(NSAttributedString(
                string: "-",
                attributes: [
                    NSAttributedString.Key(kCTFontAttributeName as String): font,
                    NSAttributedString.Key(kCTForegroundColorAttributeName as String): theme.foreground,
                ]
            ))
            context.textPosition = CGPoint(x: layout.origins[index].x + width, y: layout.origins[index].y)
            CTLineDraw(hyphen, context)
        }
    }

    /// Картинки вставлены как run delegate: место под них CoreText уже зарезервировал,
    /// остаётся нарисовать в этом месте.
    private func drawImages(_ layout: PageLayout, context: CGContext, images: [String: CGImage]) {
        guard !images.isEmpty else { return }
        for (lineIndex, line) in layout.lines.enumerated() {
            guard let runs = CTLineGetGlyphRuns(line) as? [CTRun] else { continue }
            for run in runs {
                let attributes = CTRunGetAttributes(run) as NSDictionary
                guard let identifier = attributes[imageAttributeName] as? String,
                      let image = images[identifier] else { continue }
                var ascent: CGFloat = 0
                let width = CGFloat(CTRunGetTypographicBounds(run, CFRange(location: 0, length: 0), &ascent, nil, nil))
                let start = CTLineGetOffsetForStringIndex(line, CTRunGetStringRange(run).location, nil)
                context.draw(image, in: CGRect(
                    x: layout.origins[lineIndex].x + start,
                    y: layout.origins[lineIndex].y,
                    width: width,
                    height: ascent
                ))
            }
        }
    }
}
