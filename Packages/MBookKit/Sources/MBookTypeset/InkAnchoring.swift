import CoreGraphics
import CoreText
import Foundation
import MBookDomain

/// Якорь рукописной заметки: кусок текста и положение рисунка относительно него.
public struct InkAnchor: Sendable, Hashable {
    /// Диапазон якоря в строке вёрстки главы (с мягкими переносами).
    public let range: NSRange
    public let placement: InkPlacement
}

/// Где заметка встаёт на этой странице: прямоугольник в координатах колонки
/// (ось Y вверх) и во сколько раз рисунок больше нарисованного.
public struct InkFrame: Sendable, Hashable {
    public let rect: CGRect
    public let scale: CGFloat
}

/// Рукописные заметки (ADR-054): привязка рисунка к строке страницы и обратно.
/// Всё в координатах колонки CoreText, как остальная `PageLayout`: попадание,
/// подсветка и заметки считаются по одним и тем же строкам.
extension PageLayout {
    /// Масштаб заметки после перевёрстки не выходит за эти пределы: заметка на
    /// полях, сделанная при мелком кегле, не должна разрастись на полстраницы.
    static let inkScaleRange: ClosedRange<CGFloat> = 0.5...2

    // MARK: - Строки

    /// Прямоугольник строки: от начала до конца текста (без пробелов в хвосте),
    /// по высоте — от нижнего выноса до верхнего.
    func lineBox(_ index: Int) -> CGRect {
        let line = lines[index]
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        let width = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, nil))
            - CGFloat(CTLineGetTrailingWhitespaceWidth(line))
        return CGRect(x: origins[index].x, y: origins[index].y - descent, width: max(width, 0), height: ascent + descent)
    }

    func lineRange(_ index: Int) -> NSRange {
        let range = CTLineGetStringRange(lines[index])
        return NSRange(location: range.location, length: range.length)
    }

    /// Строка, в которой стоит символ, — если он на этой странице.
    func lineIndex(containing index: Int) -> Int? {
        lines.indices.first { NSLocationInRange(index, lineRange($0)) }
    }

    /// Строка, ближайшая к высоте `y`: расстояние до полосы строки, при равенстве —
    /// верхняя (подчёркивание под строкой ближе к ней, чем к следующей).
    func nearestLine(toY y: CGFloat) -> Int? {
        guard !lines.isEmpty else { return nil }
        var best = 0
        var bestDistance = CGFloat.greatestFiniteMagnitude
        for index in lines.indices {
            let box = lineBox(index)
            let distance = y > box.maxY ? y - box.maxY : (y < box.minY ? box.minY - y : 0)
            if distance < bestDistance {
                best = index
                bestDistance = distance
            }
        }
        return best
    }

    /// Позиция символа строки под горизонталью `x` (координаты колонки).
    func index(inLine index: Int, atX x: CGFloat) -> Int {
        let range = lineRange(index)
        let found = CTLineGetStringIndexForPosition(lines[index], CGPoint(x: x - origins[index].x, y: 0))
        guard found != kCFNotFound else { return range.location }
        return min(max(found, range.location), range.location + range.length)
    }

    /// Последний видимый символ строки: без пробела и перевода строки в хвосте.
    func lastVisibleIndex(inLine index: Int, string: NSString) -> Int {
        let range = lineRange(index)
        var last = range.location + range.length - 1
        while last > range.location, Self.isBlank(string.character(at: last)) { last -= 1 }
        return max(last, range.location)
    }

    private static func isBlank(_ unit: unichar) -> Bool {
        unit == 0x20 || unit == 0x0A || unit == 0x2028 || unit == 0x2029 || unit == 0x00A0 || unit == 0x00AD
    }

    // MARK: - Привязка

    /// Привязать рисунок к тексту. `bounds` — рамка рисунка в координатах колонки.
    /// Строка — ближайшая по вертикали к середине рисунка; по горизонтали —
    /// поле слева, поле справа или текст под рисунком.
    public func inkAnchor(for bounds: CGRect, in chapter: TypesetChapter) -> InkAnchor? {
        guard !bounds.isNull, !bounds.isInfinite, let line = nearestLine(toY: bounds.midY) else { return nil }
        let box = lineBox(line)
        let lineHeight = max(box.height, 1)
        let width = max(columnSize.width, 1)
        let string = chapter.attributed.string as NSString
        let range = lineRange(line)
        let last = lastVisibleIndex(inLine: line, string: string)
        let visible = NSRange(location: range.location, length: last + 1 - range.location)
        let dy = Double((box.maxY - bounds.maxY) / lineHeight)

        let side: InkPlacement.Side
        let anchor: NSRange
        let x: Double
        if bounds.midX < 0 {
            side = .left
            anchor = visible
            x = Double(-bounds.maxX / width)
        } else if bounds.midX > width {
            side = .right
            anchor = visible
            x = Double((bounds.minX - width) / width)
        } else {
            side = .text
            // Символы под рисунком. Рисунок правее короткой строки — последний символ.
            let low = max(bounds.minX, box.minX)
            let high = min(bounds.maxX, box.maxX)
            var start = low < high ? index(inLine: line, atX: low) : last
            start = min(start, last)
            var end = low < high ? index(inLine: line, atX: high) : last + 1
            end = min(max(end, start + 1), last + 1)
            if start >= end { start = max(range.location, end - 1) }
            anchor = NSRange(location: start, length: end - start)
            let reference = origins[line].x + CTLineGetOffsetForStringIndex(lines[line], start, nil)
            x = Double((bounds.minX - reference) / lineHeight)
        }
        return InkAnchor(
            range: anchor,
            placement: InkPlacement(
                side: side, x: x, dy: dy, lineHeight: Double(lineHeight),
                width: Double(bounds.width), height: Double(bounds.height)
            )
        )
    }

    /// Где заметка встаёт на этой странице. `range` — якорь в строке вёрстки
    /// (уже переведённый из смещений без переносов). nil — якорь на другой странице.
    public func inkFrame(for placement: InkPlacement, anchor range: NSRange) -> InkFrame? {
        let index = placement.side == .right ? range.location + max(range.length - 1, 0) : range.location
        guard let line = lineIndex(containing: index) else { return nil }
        let box = lineBox(line)
        let lineHeight = max(box.height, 1)
        let width = columnSize.width
        let scale = min(max(lineHeight / CGFloat(max(placement.lineHeight, 0.1)), Self.inkScaleRange.lowerBound),
                        Self.inkScaleRange.upperBound)
        let size = CGSize(width: CGFloat(placement.width) * scale, height: CGFloat(placement.height) * scale)
        let top = box.maxY - CGFloat(placement.dy) * lineHeight

        let minX: CGFloat
        switch placement.side {
        case .text:
            let start = origins[line].x + CTLineGetOffsetForStringIndex(lines[line], index, nil)
            minX = start + CGFloat(placement.x) * lineHeight
        case .left:
            minX = -CGFloat(placement.x) * width - size.width
        case .right:
            minX = width + CGFloat(placement.x) * width
        }
        return InkFrame(rect: CGRect(x: minX, y: top - size.height, width: size.width, height: size.height), scale: scale)
    }

    // MARK: - Подчёркивание и обводка → цитата

    /// Штрих, который читается как пометка текста, а не как запись: подчёркивание
    /// или зачёркивание вдоль строки — или замкнутая обводка вокруг слов.
    /// Возвращает диапазон строки вёрстки, прилипший к границам слов; nil — это
    /// обычный рисунок. `points` — точки штриха в координатах колонки.
    public func inkMarkRange(points: [CGPoint], in chapter: TypesetChapter) -> NSRange? {
        guard points.count >= 2, !lines.isEmpty else { return nil }
        let xs = points.map(\.x)
        let ys = points.map(\.y)
        let bounds = CGRect(x: xs.min()!, y: ys.min()!, width: xs.max()! - xs.min()!, height: ys.max()! - ys.min()!)
        var length: CGFloat = 0
        for (a, b) in zip(points, points.dropFirst()) { length += hypot(b.x - a.x, b.y - a.y) }
        guard let near = nearestLine(toY: bounds.midY) else { return nil }
        let lineHeight = max(lineBox(near).height, 1)
        let string = chapter.attributed.string as NSString

        // Черта: низкая, длинная и почти прямая — не росчерк и не буква «л».
        let isStroke = bounds.height < lineHeight * 0.6 && bounds.width >= lineHeight * 1.5 && length < bounds.width * 1.3
        // Обводка: конец рядом с началом, путь не короче примерно периметра.
        let gap = hypot(points[0].x - points[points.count - 1].x, points[0].y - points[points.count - 1].y)
        let isLoop = gap < max(bounds.width, bounds.height) * 0.3 && length > (bounds.width + bounds.height) * 1.2
            && bounds.width >= lineHeight * 1.2 && bounds.height >= lineHeight * 0.6

        var start: Int
        var end: Int
        if isStroke {
            let box = lineBox(near)
            let distance = bounds.midY > box.maxY ? bounds.midY - box.maxY : (bounds.midY < box.minY ? box.minY - bounds.midY : 0)
            guard distance < lineHeight * 0.6 else { return nil }
            let low = max(bounds.minX, box.minX)
            let high = min(bounds.maxX, box.maxX)
            // Черта должна лежать на тексте, а не уходить в поле.
            guard high - low > bounds.width * 0.5 else { return nil }
            start = index(inLine: near, atX: low)
            end = index(inLine: near, atX: high)
        } else if isLoop {
            let inside = lines.indices.filter { bounds.minY <= lineBox($0).midY && lineBox($0).midY <= bounds.maxY }
            guard let first = inside.first, let last = inside.last else { return nil }
            let firstBox = lineBox(first)
            let lastBox = lineBox(last)
            guard bounds.maxX > firstBox.minX, bounds.minX < lastBox.maxX else { return nil }
            start = index(inLine: first, atX: max(bounds.minX, firstBox.minX))
            end = index(inLine: last, atX: min(bounds.maxX, lastBox.maxX))
        } else {
            return nil
        }
        guard end > start else { return nil }

        // Края прилипают к словам, как у выделения пальцем: цитата не рвёт слово.
        func isWord(_ index: Int) -> Bool {
            index >= 0 && index < string.length && Self.isWordCharacter(string.character(at: index))
        }
        while start > 0, isWord(start - 1), isWord(start) { start -= 1 }
        while end < string.length, isWord(end - 1), isWord(end) { end += 1 }
        while start < end, !isWord(start) { start += 1 }
        while end > start, !isWord(end - 1) { end -= 1 }
        guard end > start else { return nil }
        return NSRange(location: start, length: end - start)
    }
}
