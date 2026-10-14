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
    /// Высота текста от верха колонки (без сносок).
    public let contentHeight: CGFloat
    /// Сноски внизу страницы (ADR-084): сколько места снизу отдано под них вместе
    /// с линейкой. Текст страницы сверстан в колонке, ниже на столько. 0 — сносок нет.
    public let footnoteReserve: CGFloat
    /// Куски сносок внизу страницы, сверху вниз.
    public let footnotes: [FootnoteSlice]

    public init(
        spineIndex: Int, range: NSRange, pageInChapter: Int, contentHeight: CGFloat,
        footnoteReserve: CGFloat = 0, footnotes: [FootnoteSlice] = []
    ) {
        self.spineIndex = spineIndex
        self.range = range
        self.pageInChapter = pageInChapter
        self.contentHeight = contentHeight
        self.footnoteReserve = footnoteReserve
        self.footnotes = footnotes
    }

    func with(footnotes: [FootnoteSlice]) -> PageBox {
        PageBox(spineIndex: spineIndex, range: range, pageInChapter: pageInChapter, contentHeight: contentHeight,
                footnoteReserve: footnoteReserve, footnotes: footnotes)
    }
}

public struct Paginator: Sendable {
    /// Если сдвиг разрыва назад съедает больше этой доли страницы, разрыв
    /// оставляем сырым — иначе один огромный неразрывный блок родит пустые страницы.
    static let minimumFill = 0.65
    /// Сколько раз уточнять место под сноски: каждое уточнение может унести
    /// маркер на следующую страницу и сократить список.
    static let footnoteAttempts = 6

    public init() {}

    public func paginate(_ chapter: TypesetChapter, columnSize: CGSize) -> [PageBox] {
        let length = chapter.attributed.length
        guard length > 0, columnSize.width > 1, columnSize.height > 1 else { return [] }
        if let area = chapter.footnoteArea, !area.bodies.isEmpty {
            return paginate(chapter, columnSize: columnSize, footnotes: FootnoteFlow(area: area))
        }

        let framesetter = chapter.makeFramesetter(width: columnSize.width)
        var pages: [PageBox] = []
        var start = 0
        // Кадр следующей страницы, уже сверстанный проверкой висячей строки: если
        // разрыв не сдвинулся, он и есть следующая страница — второй раз не верстаем.
        var prepared: (start: Int, frame: CTFrame)?

        while start < length {
            let frame = prepared.flatMap { $0.start == start ? $0.frame : nil }
                ?? chapter.makeFrame(framesetter, range: CFRange(location: start, length: 0), columnSize: columnSize)
            prepared = nil
            let (end, next) = pageEnd(start: start, frame: frame, framesetter: framesetter, size: columnSize, chapter: chapter)
            prepared = next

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

    /// Конец страницы по сверстанному кадру: правила разрывов и висячие строки.
    /// Второе значение — кадр следующей страницы, если он уже готов. `size` — колонка
    /// текста (без места под сноски): кадр следующей страницы — той же высоты, со
    /// спуском и вырезом под буквицу (`TypesetChapter.makeFrame`, ADR-090).
    private func pageEnd(
        start: Int, frame: CTFrame, framesetter: CTFramesetter, size: CGSize, chapter: TypesetChapter
    ) -> (Int, (start: Int, frame: CTFrame)?) {
        let length = chapter.attributed.length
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
                let next = chapter.makeFrame(framesetter, range: CFRange(location: end, length: 0), columnSize: size)
                if let moved = pulledBackForWidow(end: end, start: start, frame: frame, next: next, chapter: chapter) {
                    end = moved
                } else {
                    return (end, (end, next))
                }
            }
        }
        return (end, nil)
    }

    /// Пагинация со сносками внизу страницы (ADR-084). Текст каждой страницы
    /// верстается в колонке, укороченной на место под сноски. Место ищется
    /// уточнением: сверстали текст → собрали маркеры → посчитали сноски → если не
    /// влезают, отдали им больше и сверстали заново. Место только растёт, а
    /// сверху ограничено половиной колонки, поэтому уточнение кончается. Маркер
    /// в последней строке, под сноску которого места нет, уезжает на следующую
    /// страницу вместе со строкой — сноска всегда начинается на странице маркера
    /// (или, если не влезла ни строкой, первой на следующей).
    private func paginate(_ chapter: TypesetChapter, columnSize: CGSize, footnotes flow: FootnoteFlow) -> [PageBox] {
        let length = chapter.attributed.length
        let framesetter = chapter.makeFramesetter(width: columnSize.width)
        let cap = flow.area.cap(columnHeight: columnSize.height)
        var pages: [PageBox] = []
        var start = 0
        var carry: [FootnoteFlow.Pending] = []
        var prepared: (start: Int, height: CGFloat, frame: CTFrame)?

        while start < length {
            var reserve: CGFloat = 0
            var frame: CTFrame
            var end: Int
            var next: (start: Int, frame: CTFrame)?
            var textHeight: CGFloat
            var attempt = 0
            var bare = false
            while true {
                textHeight = columnSize.height - reserve
                let size = CGSize(width: columnSize.width, height: textHeight)
                if let ready = prepared, ready.start == start, ready.height == textHeight {
                    frame = ready.frame
                } else {
                    frame = chapter.makeFrame(framesetter, range: CFRange(location: start, length: 0), columnSize: size)
                }
                if CTFrameGetVisibleStringRange(frame).length == 0, reserve > 0 {
                    // С местом под сноски не влезло ни строки (картинка на всю
                    // колонку): страница — без сносок, они едут следом.
                    reserve = 0
                    bare = true
                    continue
                }
                (end, next) = pageEnd(start: start, frame: frame, framesetter: framesetter, size: size, chapter: chapter)
                attempt += 1
                guard !bare, attempt < Self.footnoteAttempts else { break }
                let ids = flow.ids(in: NSRange(location: start, length: end - start), chapter: chapter, excluding: carry)
                let need = flow.reserve(for: flow.fill(carry: carry, ids: ids, capacity: cap - flow.area.separator, last: false))
                if need <= reserve { break }
                reserve = need
            }

            // Место отдали сноске, а её маркер в итоге уехал: висячая строка увела
            // абзац на следующую страницу, внизу — пустота под несуществующую сноску.
            // Пробуем отдать сноскам меньше: текст вернёт маркер, сноска начнётся
            // здесь (хотя бы двумя строками) и продолжится на следующей, как в наборе.
            let settled = flow.fill(
                carry: carry, ids: flow.ids(in: NSRange(location: start, length: end - start), chapter: chapter, excluding: carry),
                capacity: max(reserve - flow.area.separator, 0), last: false
            )
            let step = max(flow.area.separator, 8)
            if !bare, reserve - flow.reserve(for: settled) > step {
                var smaller = reserve - step
                let floor = flow.reserve(for: settled)
                while smaller > floor {
                    let height = columnSize.height - smaller
                    let size = CGSize(width: columnSize.width, height: height)
                    let candidate = chapter.makeFrame(framesetter, range: CFRange(location: start, length: 0), columnSize: size)
                    let (candidateEnd, candidateNext) = pageEnd(
                        start: start, frame: candidate, framesetter: framesetter, size: size, chapter: chapter
                    )
                    if candidateEnd > end {
                        let ids = flow.ids(in: NSRange(location: start, length: candidateEnd - start), chapter: chapter, excluding: carry)
                        let used = self.height(of: candidate, upTo: candidateEnd, columnHeight: height)
                        let trial = flow.place(
                            carry: carry, ids: ids, reserve: smaller, textHeight: used,
                            columnHeight: columnSize.height, last: candidateEnd >= length
                        )
                        if flow.startsAll(ids, in: trial) {
                            (reserve, frame, end, next, textHeight) = (smaller, candidate, candidateEnd, candidateNext, height)
                            break
                        }
                    }
                    smaller -= step
                }
            }
            prepared = next.map { ($0.start, textHeight, $0.frame) }

            let usedHeight = height(of: frame, upTo: end, columnHeight: textHeight)
            let ids = flow.ids(in: NSRange(location: start, length: end - start), chapter: chapter, excluding: carry)
            let placement = flow.place(
                carry: carry, ids: ids, reserve: reserve, textHeight: usedHeight,
                columnHeight: columnSize.height, last: end >= length
            )
            carry = placement.carry
            pages.append(PageBox(
                spineIndex: chapter.spineIndex,
                range: NSRange(location: start, length: end - start),
                pageInChapter: pages.count,
                contentHeight: usedHeight,
                footnoteReserve: reserve,
                footnotes: placement.slices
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
            // Типографская вёрстка (ADR-105): цепочка — строфа стиха целиком, а не одна
            // строка. Слишком длинную строфу отсечёт предохранитель ниже.
            if chapter.typographic {
                while let previous = chapter.breaks.last(where: { $0.end == candidate }),
                      previous.keepWithNext, previous.location > start {
                    candidate = previous.location
                }
            }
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
