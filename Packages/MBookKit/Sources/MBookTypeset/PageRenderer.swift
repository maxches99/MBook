import CoreGraphics
import CoreText
import Foundation
import MBookDomain

/// Отрисовка страницы: тот же `CTFrame`, что считал пагинатор, рисуется в контекст.
public struct PageRenderer: Sendable {
    public init() {}

    /// Контекст должен быть уже в системе координат CoreText (ось Y вверх).
    public func draw(
        page: PageBox,
        chapter: TypesetChapter,
        in context: CGContext,
        columnSize: CGSize,
        theme: ReaderTheme,
        images: [String: CGImage],
        highlight: NSRange? = nil
    ) {
        context.setFillColor(theme.foreground)

        let framesetter = CTFramesetterCreateWithAttributedString(chapter.attributed)
        let path = CGPath(rect: CGRect(origin: .zero, size: columnSize), transform: nil)
        let frame = CTFramesetterCreateFrame(
            framesetter,
            CFRange(location: page.range.location, length: page.range.length),
            path,
            nil
        )
        if let highlight {
            // Цвет заливки подсветки не должен утечь в текст: глифы берут цвет из
            // контекста (kCTForegroundColorFromContextAttributeName).
            context.saveGState()
            drawHighlight(highlight, in: frame, context: context, theme: theme)
            context.restoreGState()
        }
        CTFrameDraw(frame, context)
        drawHyphens(in: frame, chapter: chapter, context: context, theme: theme)
        drawImages(in: frame, context: context, images: images)
    }

    /// Подсветка найденного куска: прямоугольники по строкам, которые он задевает.
    private func drawHighlight(_ range: NSRange, in frame: CTFrame, context: CGContext, theme: ReaderTheme) {
        guard range.length > 0, let lines = CTFrameGetLines(frame) as? [CTLine], !lines.isEmpty else { return }
        var origins = [CGPoint](repeating: .zero, count: lines.count)
        CTFrameGetLineOrigins(frame, CFRange(location: 0, length: 0), &origins)
        context.setFillColor(theme.searchHighlight)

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
            let rect = CGRect(
                x: origins[index].x + min(left, right) - 1,
                y: origins[index].y - descent,
                width: abs(right - left) + 2,
                height: ascent + descent
            )
            context.fill(rect)
        }
    }

    /// CoreText разрывает строку по мягкому переносу, но сам дефис не рисует —
    /// дорисовываем его в конце такой строки.
    private func drawHyphens(in frame: CTFrame, chapter: TypesetChapter, context: CGContext, theme: ReaderTheme) {
        guard let lines = CTFrameGetLines(frame) as? [CTLine], !lines.isEmpty else { return }
        var origins = [CGPoint](repeating: .zero, count: lines.count)
        CTFrameGetLineOrigins(frame, CFRange(location: 0, length: 0), &origins)
        let string = chapter.attributed.string as NSString

        for (index, line) in lines.enumerated() {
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
            context.textPosition = CGPoint(x: origins[index].x + width, y: origins[index].y)
            CTLineDraw(hyphen, context)
        }
    }

    /// Картинки вставлены как run delegate: место под них CoreText уже зарезервировал,
    /// остаётся нарисовать в этом месте.
    private func drawImages(in frame: CTFrame, context: CGContext, images: [String: CGImage]) {
        guard !images.isEmpty, let lines = CTFrameGetLines(frame) as? [CTLine] else { return }
        var origins = [CGPoint](repeating: .zero, count: lines.count)
        CTFrameGetLineOrigins(frame, CFRange(location: 0, length: 0), &origins)

        for (lineIndex, line) in lines.enumerated() {
            guard let runs = CTLineGetGlyphRuns(line) as? [CTRun] else { continue }
            for run in runs {
                let attributes = CTRunGetAttributes(run) as NSDictionary
                let width = CGFloat(CTRunGetTypographicBounds(run, CFRange(location: 0, length: 0), nil, nil, nil))
                guard let identifier = attributes[imageAttributeName] as? String,
                      let image = images[identifier] else { continue }
                var ascent: CGFloat = 0
                CTRunGetTypographicBounds(run, CFRange(location: 0, length: 0), &ascent, nil, nil)
                let start = CTLineGetOffsetForStringIndex(line, CTRunGetStringRange(run).location, nil)
                let rect = CGRect(
                    x: origins[lineIndex].x + start,
                    y: origins[lineIndex].y,
                    width: width,
                    height: ascent
                )
                context.draw(image, in: rect)
            }
        }
    }
}
