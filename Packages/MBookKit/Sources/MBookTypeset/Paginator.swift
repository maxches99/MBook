import CoreGraphics
import CoreText
import Foundation
import MBookDomain

/// Страница — диапазон, а не картинка: отрисовка всегда выводится из диапазона
/// заново, поэтому смена шрифта не ломает состояние (ARCHITECTURE §4.3).
public struct PageBox: Sendable, Hashable {
    public let spineIndex: Int
    public let range: NSRange
    public let pageInChapter: Int
    public let contentHeight: CGFloat

    public init(spineIndex: Int, range: NSRange, pageInChapter: Int, contentHeight: CGFloat) {
        self.spineIndex = spineIndex
        self.range = range
        self.pageInChapter = pageInChapter
        self.contentHeight = contentHeight
    }
}

public struct Paginator: Sendable {
    /// Если сдвиг разрыва назад съедает больше этой доли страницы, разрыв
    /// оставляем сырым — иначе один огромный неразрывный блок родит пустые страницы.
    static let minimumFill = 0.65

    public init() {}

    public func paginate(_ chapter: TypesetChapter, columnSize: CGSize) -> [PageBox] {
        let length = chapter.attributed.length
        guard length > 0, columnSize.width > 1, columnSize.height > 1 else { return [] }

        let framesetter = CTFramesetterCreateWithAttributedString(chapter.attributed)
        var pages: [PageBox] = []
        var start = 0
        // Кадр следующей страницы, уже сверстанный проверкой висячей строки: если
        // разрыв не сдвинулся, он и есть следующая страница — второй раз не верстаем.
        var prepared: (start: Int, frame: CTFrame)?

        while start < length {
            let frame = prepared.flatMap { $0.start == start ? $0.frame : nil }
                ?? chapter.makeFrame(framesetter, range: CFRange(location: start, length: 0), columnSize: columnSize)
            prepared = nil
            let visible = CTFrameGetVisibleStringRange(frame)
            var end = start + max(Int(visible.length), 0)

            if end <= start {
                // Страница не вместила ни строки (гигантская картинка, битый шрифт) —
                // двигаемся хотя бы на блок, лишь бы не зациклиться.
                end = min(length, nextBlockStart(after: start, in: chapter) ?? length)
                if end <= start { end = length }
            } else if end < length {
                end = adjustedBreak(rawEnd: end, start: start, frame: frame, chapter: chapter)
                if end < length {
                    let next = chapter.makeFrame(framesetter, range: CFRange(location: end, length: 0), columnSize: columnSize)
                    if let moved = pulledBackForWidow(end: end, start: start, frame: frame, next: next, chapter: chapter) {
                        end = moved
                    } else {
                        prepared = (end, next)
                    }
                }
            }

            let usedHeight = height(of: frame, upTo: end, columnHeight: columnSize.height)
            pages.append(PageBox(
                spineIndex: chapter.spineIndex,
                range: NSRange(location: start, length: end - start),
                pageInChapter: pages.count,
                contentHeight: usedHeight
            ))
            start = end
        }

        return pages
    }

    /// Номер страницы, содержащей позицию; -1 если страниц нет.
    public static func pageIndex(for offset: Int, in pages: [PageBox]) -> Int {
        guard !pages.isEmpty else { return -1 }
        for (index, page) in pages.enumerated() where offset < page.range.location + page.range.length {
            return index
        }
        return pages.count - 1
    }

    // MARK: - Правила разрывов

    private func adjustedBreak(rawEnd: Int, start: Int, frame: CTFrame, chapter: TypesetChapter) -> Int {
        let lines = (CTFrameGetLines(frame) as? [CTLine]) ?? []
        guard !lines.isEmpty else { return rawEnd }
        let lineStarts = lines.map { Int(CTLineGetStringRange($0).location) }

        var candidate = rawEnd

        // 1. Принудительный разрыв внутри страницы важнее всего остального.
        if let hard = chapter.breaks.first(where: { $0.hard && $0.location > start && $0.location < rawEnd }) {
            return hard.location
        }

        // 2. Блок, который разрезали: неразрывный — уезжает целиком.
        if let split = chapter.breaks.last(where: { $0.location < rawEnd && $0.end > rawEnd }) {
            if split.atomic, split.location > start {
                candidate = split.location
            } else if split.location > start, linesCount(from: split.location, to: rawEnd, lineStarts: lineStarts) < 2 {
                // Одинокая первая строка абзаца внизу страницы — отправляем абзац следом.
                candidate = split.location
            }
        }

        // 3. Заголовок не остаётся последней строкой: keepWithNext тянет блок за собой.
        if let last = chapter.breaks.last(where: { $0.location < candidate && $0.end >= candidate }),
           last.keepWithNext, last.location > start {
            candidate = last.location
        }

        // 4. Опущенная буквица (ADR-090) не обрезается низом страницы: её строки —
        // здесь же, иначе абзац с буквицей уезжает на следующую.
        for mark in chapter.initials where mark.placement.kind == .dropped
            && mark.range.location > start && mark.range.location < candidate {
            guard let line = lineStarts.lastIndex(where: { $0 <= mark.range.location }) else { continue }
            let kept = lineStarts.filter { $0 < candidate }.count
            if line + mark.placement.lines > kept {
                candidate = mark.range.location
                break
            }
        }

        // 5. Предохранитель: страница не должна опустеть ради красоты.
        let keptLines = lineStarts.filter { $0 < candidate }.count
        guard keptLines > 0, Double(keptLines) >= Double(lines.count) * Self.minimumFill else {
            return rawEnd
        }
        return candidate
    }

    /// Висячая строка: абзац, разрезанный разрывом, кончается первой же строкой
    /// следующей страницы. Одна строка сверху выглядит обрывком — переносим
    /// к ней ещё одну с этой страницы, если здесь от абзаца останется хотя бы две.
    /// Возвращает новый конец страницы или nil, если сдвигать не нужно.
    private func pulledBackForWidow(end: Int, start: Int, frame: CTFrame, next: CTFrame, chapter: TypesetChapter) -> Int? {
        guard let split = chapter.breaks.last(where: { $0.location < end && $0.end > end }), !split.atomic,
              let firstNext = (CTFrameGetLines(next) as? [CTLine])?.first else { return nil }
        let range = CTLineGetStringRange(firstNext)
        guard split.end <= Int(range.location + range.length) else { return nil }

        let lineStarts = ((CTFrameGetLines(frame) as? [CTLine]) ?? [])
            .map { Int(CTLineGetStringRange($0).location) }
            .filter { $0 < end }
        let paragraphLines = lineStarts.filter { $0 >= split.location }
        guard paragraphLines.count >= 3, let last = paragraphLines.last, last > start,
              Double(lineStarts.count - 1) >= Double(lineStarts.count) * Self.minimumFill else { return nil }
        return last
    }

    private func linesCount(from location: Int, to end: Int, lineStarts: [Int]) -> Int {
        lineStarts.filter { $0 >= location && $0 < end }.count
    }

    private func nextBlockStart(after location: Int, in chapter: TypesetChapter) -> Int? {
        chapter.breaks.first { $0.location > location }?.location
    }

    private func height(of frame: CTFrame, upTo end: Int, columnHeight: CGFloat) -> CGFloat {
        let lines = (CTFrameGetLines(frame) as? [CTLine]) ?? []
        guard !lines.isEmpty else { return 0 }
        var origins = [CGPoint](repeating: .zero, count: lines.count)
        CTFrameGetLineOrigins(frame, CFRange(location: 0, length: 0), &origins)

        var lastVisible = 0
        for (index, line) in lines.enumerated() where Int(CTLineGetStringRange(line).location) < end {
            lastVisible = index
        }
        var descent: CGFloat = 0
        CTLineGetTypographicBounds(lines[lastVisible], nil, &descent, nil)
        return columnHeight - origins[lastVisible].y + descent
    }
}
