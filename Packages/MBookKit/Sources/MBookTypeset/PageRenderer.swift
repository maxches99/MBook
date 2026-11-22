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

/// Подсветка куска текста на странице: цитата, выделение или найденное.
public struct PageHighlight: @unchecked Sendable, Equatable {
    /// `faded` — цитата прошлого прочтения (ADR-099): бледная заливка и пунктир снизу,
    /// чтобы не спутать с нынешними цитатами и с чужим подчёркиванием.
    /// `line` — полоса во всю ширину колонки по строке, где начинается диапазон: так
    /// «Читать вместе» (ADR-100) показывает строку, с которой начинается страница ведущего.
    /// `dotted` — точки под словом: реалия с пояснением (ADR-120). Рисуется под строкой и
    /// не трогает ни глифы, ни перенос, ни выделение.
    public enum Style: Sendable { case fill, underline, faded, line, dotted }

    public let range: NSRange
    public let color: CGColor
    public let style: Style

    public init(range: NSRange, color: CGColor, style: Style = .fill) {
        self.range = range
        self.color = color
        self.style = style
    }
}

/// Разложенная страница: тот же `CTFrame`, что считал пагинатор. Из него и рисуем,
/// и отвечаем на вопрос «что под пальцем» — иначе попадание и картинка разъедутся.
/// `CTFrame` после создания не меняется — отсюда `@unchecked Sendable`.
public final class PageLayout: @unchecked Sendable {
    public let frame: CTFrame
    public let columnSize: CGSize
    private(set) var lines: [CTLine]
    private(set) var origins: [CGPoint]

    /// Формула на странице (ADR-073): где рисовать и какой прямоугольник занимает.
    struct FormulaFrame {
        let range: NSRange
        let placement: FormulaPlacement
        /// Начало базовой линии формулы в координатах колонки.
        let origin: CGPoint
        let rect: CGRect
        let isLink: Bool
    }

    private(set) var formulaFrames: [FormulaFrame] = []

    /// Буквица на странице (ADR-090): от какой точки рисовать и что занимает.
    struct InitialFrame {
        let range: NSRange
        let placement: InitialPlacement
        let anchor: CGPoint
        let rect: CGRect
        let isLink: Bool
    }

    private(set) var initialFrames: [InitialFrame] = []

    /// Украшение под заголовком главы: середина и что рисовать.
    struct OrnamentFrame {
        let mark: OrnamentMark
        let center: CGPoint
    }

    private(set) var ornamentFrames: [OrnamentFrame] = []

    /// Сноска внизу страницы (ADR-084): кусок тела и где стоят его строки.
    struct PlacedFootnote {
        let slice: FootnoteSlice
        let body: FootnoteBody
        /// Начала базовых линий строк куска в координатах колонки.
        let origins: [CGPoint]
        /// Вся сноска на странице, вместе с «продолжение →».
        let rect: CGRect
        /// Базовая линия «продолжение →», если сноска обрезана.
        let moreBaseline: CGFloat?
    }

    private(set) var placedFootnotes: [PlacedFootnote] = []
    /// Линейка над сносками: высота и ширина. Короткая — как в наборе; на всю
    /// колонку — если сверху продолжение сноски с прошлой страницы.
    private(set) var footnoteRule: (y: CGFloat, width: CGFloat)?
    let moreFont: CTFont?

    public init(page: PageBox, chapter: TypesetChapter, columnSize: CGSize) {
        let framesetter = chapter.makeFramesetter(width: columnSize.width, retained: true)
        // Под сноски внизу (ADR-084) текст верстается в укороченной колонке — той
        // же высоты, что у пагинатора, иначе строки разъедутся с диапазоном страницы.
        // Кадр — тот же, что у пагинатора: со спуском и вырезом под буквицу (ADR-090).
        let reserve = min(max(page.footnoteReserve, 0), max(columnSize.height - 1, 0))
        frame = chapter.makeFrame(
            framesetter,
            range: CFRange(location: page.range.location, length: page.range.length),
            columnSize: CGSize(width: columnSize.width, height: columnSize.height - reserve)
        )
        self.columnSize = columnSize
        lines = (CTFrameGetLines(frame) as? [CTLine]) ?? []
        var origins = [CGPoint](repeating: .zero, count: lines.count)
        CTFrameGetLineOrigins(frame, CFRange(location: 0, length: 0), &origins)
        // Начала строк — от низа рамки, а рамка поднята на место под сноски.
        self.origins = reserve > 0 ? origins.map { CGPoint(x: $0.x, y: $0.y + reserve) } : origins
        moreFont = chapter.footnoteArea?.moreFont
        if chapter.hangingPunctuation { hangPunctuation(in: chapter) }
        if !chapter.formulaRanges.isEmpty { locateFormulas(in: chapter) }
        if !chapter.initials.isEmpty { locateInitials(in: chapter) }
        if chapter.hasOrnament { locateOrnaments(in: chapter) }
        if let area = chapter.footnoteArea, !page.footnotes.isEmpty { placeFootnotes(page.footnotes, area: area) }
    }

    /// Где на странице буквицы (ADR-090). Опущенная привязана к левому краю колонки
    /// и базовой линии строки, в которой лежат её знаки; приподнятая — к своему
    /// знаку в строке.
    private func locateInitials(in chapter: TypesetChapter) {
        let visible = visibleRange
        var frames: [InitialFrame] = []
        for mark in chapter.initials where NSLocationInRange(mark.range.location, visible) {
            guard let index = lines.firstIndex(where: { line in
                let range = CTLineGetStringRange(line)
                return mark.range.location >= range.location && mark.range.location < range.location + max(range.length, 1)
            }) else { continue }
            var anchor = CGPoint(x: 0, y: origins[index].y)
            if mark.placement.kind == .raised {
                anchor.x = origins[index].x + CTLineGetOffsetForStringIndex(lines[index], mark.range.location, nil)
                for run in (CTLineGetGlyphRuns(lines[index]) as? [CTRun]) ?? [] {
                    let attributes = CTRunGetAttributes(run) as NSDictionary
                    guard attributes[initialHeadAttributeName] != nil, CTRunGetGlyphCount(run) > 0 else { continue }
                    var position = CGPoint.zero
                    CTRunGetPositions(run, CFRange(location: 0, length: 1), &position)
                    anchor.x = origins[index].x + position.x
                }
            }
            let isLink = chapter.attributed.attribute(linkAttributeName, at: mark.range.location, effectiveRange: nil) != nil
                || chapter.attributed.attribute(externalLinkAttributeName, at: mark.range.location, effectiveRange: nil) != nil
            frames.append(InitialFrame(
                range: mark.range, placement: mark.placement, anchor: anchor,
                rect: mark.placement.bounds.offsetBy(dx: anchor.x, dy: anchor.y), isLink: isLink
            ))
        }
        initialFrames = frames
    }

    /// Украшение — посередине промежутка под последней строкой заголовка.
    private func locateOrnaments(in chapter: TypesetChapter) {
        var frames: [OrnamentFrame] = []
        for (index, line) in lines.enumerated() {
            let range = CTLineGetStringRange(line)
            guard range.length > 0,
                  let mark = chapter.attributed.attribute(ornamentAttributeName, at: range.location, effectiveRange: nil) as? OrnamentMark
            else { continue }
            if index + 1 < lines.count {
                let next = CTLineGetStringRange(lines[index + 1])
                if chapter.attributed.attribute(ornamentAttributeName, at: next.location, effectiveRange: nil) != nil { continue }
            }
            var descent: CGFloat = 0
            CTLineGetTypographicBounds(line, nil, &descent, nil)
            let bottom = origins[index].y - descent
            var lower = bottom - mark.gap
            if index + 1 < lines.count {
                var ascent: CGFloat = 0
                CTLineGetTypographicBounds(lines[index + 1], &ascent, nil, nil)
                lower = max(origins[index + 1].y + ascent, bottom - mark.gap * 1.5)
            }
            frames.append(OrnamentFrame(mark: mark, center: CGPoint(x: columnSize.width / 2, y: (bottom + lower) / 2)))
        }
        ornamentFrames = frames
    }

    /// Сноски прижаты к низу колонки, над ними — линейка.
    private func placeFootnotes(_ slices: [FootnoteSlice], area: FootnoteArea) {
        let pieces = slices.compactMap { slice in area.bodies[slice.id].map { (slice, $0) } }
        guard !pieces.isEmpty else { return }
        var total: CGFloat = 0
        for (index, (slice, body)) in pieces.enumerated() {
            total += (index > 0 ? area.noteGap : 0) + body.height(of: slice.lines) + (slice.truncated ? area.moreHeight : 0)
        }
        var top = total
        var placed: [PlacedFootnote] = []
        for (slice, body) in pieces {
            let start = body.top(of: slice.lines.lowerBound)
            let origins = slice.lines.map { CGPoint(x: 0, y: top - (body.baselines[$0] - start)) }
            let height = body.height(of: slice.lines)
            let more = slice.truncated ? area.moreHeight : 0
            placed.append(PlacedFootnote(
                slice: slice, body: body, origins: origins,
                rect: CGRect(x: 0, y: top - height - more, width: columnSize.width, height: height + more),
                moreBaseline: slice.truncated ? top - height - more * 0.75 : nil
            ))
            top -= height + more + area.noteGap
        }
        placedFootnotes = placed
        let full = pieces[0].0.continued
        footnoteRule = (
            y: (total + area.separator * 0.45).rounded() + 0.25,
            width: full ? columnSize.width : max(min(columnSize.width / 3, 160), 48)
        )
    }

    /// Сноски внизу страницы: идентификатор, подпись и текст — для VoiceOver и тестов.
    public var bottomFootnotes: [(id: String, label: String, text: String)] {
        placedFootnotes.map { note in
            let lines = note.slice.lines.map { note.body.lines[$0] }
            guard let first = lines.first.map(CTLineGetStringRange), let last = lines.last.map(CTLineGetStringRange) else {
                return (note.slice.id, note.body.label, "")
            }
            let range = NSRange(location: first.location, length: last.location + last.length - first.location)
            return (note.slice.id, note.body.label, note.body.typeset.plainText(in: range).trimmed)
        }
    }

    /// Сноски внизу страницы одной строкой для VoiceOver: «Сноска 1. Текст…».
    public var bottomFootnotesSpoken: String? {
        let notes = bottomFootnotes.filter { !$0.text.isEmpty }
        guard !notes.isEmpty else { return nil }
        return notes.map { note in
            let title = note.label.isEmpty ? String(localized: "Сноска") : String(localized: "Сноска \(note.label)")
            // Номер в начале текста сноски уже прочитан в «Сноска 1».
            var text = note.text
            if !note.label.isEmpty, text.hasPrefix(note.label + "\u{00A0}") { text.removeFirst(note.label.count + 1) }
            return title + ". " + text
        }.joined(separator: "\n")
    }

    /// Где на странице сноски внизу, в координатах колонки (ось Y вверх).
    public var bottomFootnoteRects: [CGRect] { placedFootnotes.map(\.rect) }

    /// Где на странице стоят заполнители формул. Позиция — по глифу прогона, а не
    /// `CTLineGetOffsetForStringIndex`: в выключенной строке тот отстаёт на добавку
    /// межбуквенного интервала.
    private func locateFormulas(in chapter: TypesetChapter) {
        var frames: [FormulaFrame] = []
        for (index, line) in lines.enumerated() {
            guard let runs = CTLineGetGlyphRuns(line) as? [CTRun] else { continue }
            for run in runs {
                let attributes = CTRunGetAttributes(run) as NSDictionary
                guard attributes[formulaHeadAttributeName] != nil,
                      let placement = attributes[formulaAttributeName] as? FormulaPlacement,
                      CTRunGetGlyphCount(run) > 0 else { continue }
                let location = CTRunGetStringRange(run).location
                guard let range = chapter.formulaRange(containing: location) else { continue }
                var position = CGPoint.zero
                CTRunGetPositions(run, CFRange(location: 0, length: 1), &position)
                let origin = CGPoint(x: origins[index].x + position.x, y: origins[index].y)
                let isLink = attributes[linkAttributeName] != nil || attributes[externalLinkAttributeName] != nil
                    || attributes[footnoteAttributeName] != nil
                frames.append(FormulaFrame(
                    range: range,
                    placement: placement,
                    origin: origin,
                    rect: CGRect(x: origin.x, y: origin.y - placement.descent,
                                 width: placement.width, height: placement.ascent + placement.descent),
                    isLink: isLink
                ))
            }
        }
        formulaFrames = frames.sorted { $0.range.location < $1.range.location }
    }

    /// Прямоугольник формулы, в которой лежит позиция строки главы.
    public func formulaRect(containing index: Int) -> CGRect? {
        formulaFrames.first { NSLocationInRange(index, $0.range) }?.rect
    }

    // MARK: - Висячая пунктуация

    /// Открывающие кавычки и скобки в начале строки уходят влево за край колонки,
    /// точки, запятые, закрывающие кавычки и дефисы в конце выключенной строки —
    /// вправо. Строка при этом выключается заново на ширину с учётом выноса,
    /// поэтому буквы стоят ровно по краю. Разбивка на строки не меняется — только
    /// где они нарисованы; попадание пальцем считается по тем же строкам.
    private func hangPunctuation(in chapter: TypesetChapter) {
        let string = chapter.attributed.string as NSString
        for index in lines.indices {
            let line = lines[index]
            let range = CTLineGetStringRange(line)
            guard range.length > 1 else { continue }
            let start = range.location
            let end = range.location + range.length

            var left: CGFloat = 0
            if origins[index].x < 0.5, let factor = Self.leftHang(string.character(at: start)) {
                left = advance(of: start, in: line) * factor
            }

            var right: CGFloat = 0
            let endsParagraph = [0x0A, 0x2028, 0x2029].contains(string.character(at: end - 1))
            if !endsParagraph, isJustified(chapter, at: start) {
                var last = end - 1
                while last > start, Self.isSpace(string.character(at: last)) { last -= 1 }
                if let factor = Self.rightHang(string.character(at: last)) {
                    right = advance(of: last, in: line) * factor
                }
            }
            guard left > 0 || right > 0 else { continue }

            if isJustified(chapter, at: start), !endsParagraph {
                let width = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil)) - CGFloat(CTLineGetTrailingWhitespaceWidth(line))
                if let justified = CTLineCreateJustifiedLine(line, 1.0, Double(width + left + right)) {
                    lines[index] = justified
                }
            }
            origins[index].x -= left
        }
    }

    private func advance(of index: Int, in line: CTLine) -> CGFloat {
        abs(CTLineGetOffsetForStringIndex(line, index + 1, nil) - CTLineGetOffsetForStringIndex(line, index, nil))
    }

    private func isJustified(_ chapter: TypesetChapter, at index: Int) -> Bool {
        let key = NSAttributedString.Key(kCTParagraphStyleAttributeName as String)
        guard let value = chapter.attributed.attribute(key, at: index, effectiveRange: nil),
              CFGetTypeID(value as CFTypeRef) == CTParagraphStyleGetTypeID() else { return false }
        var alignment = CTTextAlignment.natural
        CTParagraphStyleGetValueForSpecifier(
            value as! CTParagraphStyle, .alignment, MemoryLayout<CTTextAlignment>.size, &alignment
        )
        return alignment == .justified
    }

    /// Какую долю ширины знака выносить влево.
    static func leftHang(_ unit: unichar) -> CGFloat? {
        switch unit {
        case 0x00AB, 0x201E, 0x201C, 0x0022, 0x2018, 0x0027, 0x0028, 0x005B: 1  // « „ “ " ‘ ' ( [
        default: nil
        }
    }

    /// Какую долю выносить вправо: мелкие знаки — целиком, крупные — наполовину.
    static func rightHang(_ unit: unichar) -> CGFloat? {
        switch unit {
        case 0x002E, 0x002C, 0x00BB, 0x201D, 0x201C, 0x0022, 0x2019, 0x0027, 0x002D, 0x2010: 1  // . , » ” “ " ’ ' - ‐
        case 0x003A, 0x003B, 0x0021, 0x003F, 0x2013, 0x2014, 0x0029, 0x2026: 0.5  // : ; ! ? – — ) …
        default: nil
        }
    }

    private static func isSpace(_ unit: unichar) -> Bool {
        unit == 0x20 || unit == 0x00A0 || unit == 0x0A || unit == 0x2028
    }

    /// Прямоугольники, которые занимает диапазон строки главы, — по одному на строку.
    /// Задетая формула подсвечивается целиком: её текст в строке нулевой ширины.
    public func rects(for range: NSRange) -> [CGRect] {
        guard range.length > 0 else { return [] }
        guard !formulaFrames.isEmpty || !initialFrames.isEmpty else { return textRects(for: range) }
        // Формула и буквица подсвечиваются целиком: их знаки в строке нулевой ширины.
        let boxes = (formulaFrames.map { ($0.range, $0.rect) } + initialFrames.map { ($0.range, $0.rect) })
            .sorted { $0.0.location < $1.0.location }
        var result: [CGRect] = []
        var cursor = range.location
        let end = NSMaxRange(range)
        for (boxRange, rect) in boxes where NSIntersectionRange(boxRange, range).length > 0 {
            if boxRange.location > cursor {
                result += textRects(for: NSRange(location: cursor, length: boxRange.location - cursor))
            }
            result.append(rect)
            cursor = max(cursor, NSMaxRange(boxRange))
        }
        if cursor < end { result += textRects(for: NSRange(location: cursor, length: end - cursor)) }
        return result
    }

    private func textRects(for range: NSRange) -> [CGRect] {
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

    /// Строк на странице — для линейки.
    public var lineCount: Int { lines.count }

    /// Видимый на странице диапазон строки главы.
    public var visibleRange: NSRange {
        let visible = CTFrameGetVisibleStringRange(frame)
        return NSRange(location: visible.location, length: visible.length)
    }

    /// Позиция между символами под точкой колонки — для выделения. Точка выше
    /// или ниже текста прижимается к ближайшей строке.
    public func stringIndex(at point: CGPoint) -> Int? {
        guard !lines.isEmpty else { return nil }
        // Буквица: левая половина — перед ней, правая — после.
        if let initial = initialFrames.first(where: { $0.rect.contains(point) }) {
            return point.x < initial.rect.midX ? initial.range.location : NSMaxRange(initial.range)
        }
        var best = 0
        var bestDistance = CGFloat.greatestFiniteMagnitude
        for (index, line) in lines.enumerated() {
            var ascent: CGFloat = 0
            var descent: CGFloat = 0
            CTLineGetTypographicBounds(line, &ascent, &descent, nil)
            let top = origins[index].y + ascent
            let bottom = origins[index].y - descent
            let distance = point.y > top ? point.y - top : (point.y < bottom ? bottom - point.y : 0)
            if distance < bestDistance {
                bestDistance = distance
                best = index
            }
        }
        let line = lines[best]
        let local = CGPoint(x: point.x - origins[best].x, y: 0)
        let index = CTLineGetStringIndexForPosition(line, local)
        guard index != kCFNotFound else { return nil }
        let range = CTLineGetStringRange(line)
        return min(max(index, range.location), range.location + range.length)
    }

    /// Слово под точкой: с него начинается выделение по долгому нажатию.
    /// Границы ищем сами, а не токенизатором: `CFStringTokenizer` рвёт слово
    /// на мягком переносе, и из «По­слу­шай» выделялось бы «шай».
    public func wordRange(at point: CGPoint, in chapter: TypesetChapter) -> NSRange? {
        // Формула выделяется целиком: её текст (TeX) копируется и ищется как есть.
        if let formula = formulaFrames.first(where: { $0.rect.insetBy(dx: -2, dy: -2).contains(point) }) {
            return formula.range
        }
        // Буквица — первая буква слова: слово выделяется целиком, вместе с ней.
        let initial = initialFrames.first { $0.rect.insetBy(dx: -2, dy: -2).contains(point) }
        guard let index = initial.map({ NSMaxRange($0.range) - 1 }) ?? stringIndex(at: point) else { return nil }
        if let range = chapter.formulaRange(containing: index) { return range }
        let string = chapter.attributed.string as NSString
        guard string.length > 0 else { return nil }
        var probe = min(index, string.length - 1)
        // Позиция между символами: если справа не буква, пробуем символ слева.
        if !Self.isWordCharacter(string.character(at: probe)), probe > 0,
           Self.isWordCharacter(string.character(at: probe - 1)) {
            probe -= 1
        }
        guard Self.isWordCharacter(string.character(at: probe)) else {
            let character = string.character(at: probe)
            guard character != 0x0A, character != 0x20, character != 0x2028 else { return nil }
            return NSRange(location: probe, length: 1)
        }
        var start = probe
        var end = probe + 1
        while start > 0, Self.isWordCharacter(string.character(at: start - 1)) { start -= 1 }
        while end < string.length, Self.isWordCharacter(string.character(at: end)) { end += 1 }
        // Дефис и апостроф — часть слова только внутри: «Жан-Себастьян», но не «слово-».
        while end > start, Self.isJoiner(string.character(at: end - 1)) { end -= 1 }
        while start < end, Self.isJoiner(string.character(at: start)) { start += 1 }
        return NSRange(location: start, length: end - start)
    }

    public static func isWordCharacter(_ unit: unichar) -> Bool {
        if unit == 0x00AD || isJoiner(unit) { return true }
        guard let scalar = Unicode.Scalar(unit) else { return false }
        return CharacterSet.alphanumerics.contains(scalar)
    }

    private static func isJoiner(_ unit: unichar) -> Bool {
        unit == 0x2D || unit == 0x2010 || unit == 0x2011 || unit == 0x27 || unit == 0x2019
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
            let label = FootnoteMark.label(string.substring(with: subrange))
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

    /// Сноска внизу страницы под пальцем (ADR-084) — открыть её целиком в поповере:
    /// обрезанную дочитать, любую — выделить и скопировать. Сноска тянется на всю
    /// ширину колонки, поэтому зоны листания по краям вьюха проверяет раньше.
    public func bottomFootnote(at point: CGPoint, in chapter: TypesetChapter) -> FootnoteMark? {
        guard let note = placedFootnotes.first(where: { $0.rect.insetBy(dx: 0, dy: -4).contains(point) }) else { return nil }
        let range = footnotes(in: chapter).first { $0.id == note.slice.id }?.range
            ?? NSRange(location: visibleRange.location, length: 0)
        return FootnoteMark(id: note.slice.id, label: note.body.label, range: range, rect: note.rect)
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

    /// Значок скрытого перевода под пальцем (ADR-050) — исходный кусок, перевод
    /// которого показать снова. Значок мелкий, зона попадания — как у сноски.
    public func collapsedTranslation(at point: CGPoint, in chapter: TypesetChapter, tolerance: CGFloat = 14) -> String? {
        let visible = CTFrameGetVisibleStringRange(frame)
        let range = NSRange(location: visible.location, length: visible.length)
        guard range.length > 0, !chapter.translationRanges(intersecting: range).isEmpty else { return nil }
        var found: (key: String, distance: CGFloat)?
        chapter.attributed.enumerateAttribute(translationCollapsedAttributeName, in: range) { value, subrange, _ in
            guard value != nil, let key = chapter.translationSource(at: subrange.location) else { return }
            for rect in rects(for: subrange) where rect.insetBy(dx: -tolerance, dy: -tolerance).contains(point) {
                let gap = distance(rect, point)
                if found == nil || gap < found!.distance { found = (key, gap) }
            }
        }
        return found?.key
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
        highlights: [PageHighlight] = [],
        focusLine: Int? = nil,
        hints: [WordHint] = [],
        lineTint: Bool = false
    ) {
        // Подсветка — под текстом; свой контекст, чтобы цвет заливки не утёк в глифы.
        if !highlights.isEmpty {
            context.saveGState()
            for highlight in highlights {
                if highlight.style == .line {
                    let start = NSRange(location: highlight.range.location, length: max(highlight.range.length, 1))
                    guard let rect = layout.rects(for: start).first else { continue }
                    context.setFillColor(highlight.color)
                    context.fill(CGRect(x: -6, y: rect.minY - 1, width: layout.columnSize.width + 12, height: rect.height + 2))
                    continue
                }
                // Цитата через абзацы не закрашивает вставленный перевод между ними.
                let pieces = chapter.originalPieces(of: highlight.range)
                for rect in pieces.flatMap(layout.rects(for:)) {
                    context.setFillColor(highlight.color)
                    switch highlight.style {
                    case .fill:
                        context.fill(rect.insetBy(dx: -1, dy: 0))
                    case .underline:
                        context.fill(CGRect(x: rect.minX, y: rect.minY - 1, width: rect.width, height: 2))
                    case .faded:
                        context.setFillColor(highlight.color.copy(alpha: highlight.color.alpha * 0.35) ?? highlight.color)
                        context.fill(rect.insetBy(dx: -1, dy: 0))
                        context.setFillColor(highlight.color.copy(alpha: min(highlight.color.alpha * 2, 1)) ?? highlight.color)
                        var x = rect.minX
                        while x < rect.maxX {
                            context.fill(CGRect(x: x, y: rect.minY - 1, width: min(2.5, rect.maxX - x), height: 1.2))
                            x += 5
                        }
                    case .dotted:
                        // Круглые точки чуть ниже строки: шаг втрое больше точки — пунктир
                        // читается как «есть пояснение», а не как подчёркивание цитаты.
                        let dot: CGFloat = 1.3
                        var x = rect.minX + 0.5
                        while x + dot <= rect.maxX {
                            context.fillEllipse(in: CGRect(x: x, y: rect.minY - 1.6, width: dot, height: dot))
                            x += dot * 2.6
                        }
                    case .line:
                        break
                    }
                }
            }
            context.restoreGState()
        }
        drawText(layout.lines, origins: layout.origins, string: chapter.attributed.string as NSString, context: context, theme: theme,
                 tinted: lineTint)
        drawHyphens(layout.lines, origins: layout.origins, chapter: chapter, context: context, theme: theme, tinted: lineTint)
        drawOpening(layout, context: context, theme: theme)
        drawImages(layout, context: context, images: images)
        drawFormulas(layout, context: context, theme: theme)
        drawFootnotes(layout, context: context, theme: theme)
        // Подсказки над словами (ADR-065) — до линейки: приглушённая строка глушит и их.
        drawHints(hints, layout: layout, chapter: chapter, context: context, theme: theme)
        if let focusLine { dimLines(layout, except: focusLine, context: context, theme: theme) }
    }

    /// Линейка: все строки, кроме одной, — под полупрозрачной пеленой цвета фона.
    /// Пелена — на всю ширину колонки и чуть шире, чтобы висячие знаки тоже ушли.
    private func dimLines(_ layout: PageLayout, except focus: Int, context: CGContext, theme: ReaderTheme) {
        context.saveGState()
        context.setFillColor(theme.background.copy(alpha: 0.72) ?? theme.background)
        // Границы между строками — посередине межстрочного промежутка: так пелена
        // соседней строки не задевает хвосты букв строки линейки.
        let metrics = layout.lines.map { line -> (ascent: CGFloat, descent: CGFloat) in
            var ascent: CGFloat = 0
            var descent: CGFloat = 0
            CTLineGetTypographicBounds(line, &ascent, &descent, nil)
            return (ascent, descent)
        }
        func boundary(below index: Int) -> CGFloat {
            guard index + 1 < layout.lines.count else { return 0 }
            return (layout.origins[index].y - metrics[index].descent + layout.origins[index + 1].y + metrics[index + 1].ascent) / 2
        }
        for index in layout.lines.indices where index != focus {
            let top = index == 0 ? layout.columnSize.height : boundary(below: index - 1)
            let bottom = boundary(below: index)
            context.fill(CGRect(x: -24, y: bottom, width: layout.columnSize.width + 48, height: max(top - bottom, 0)))
        }
        context.restoreGState()
    }

    /// Текст рисуется по прогонам, а не одним `CTFrameDraw`: так цвет ссылок и сносок
    /// берётся из темы в момент отрисовки, и смена темы не требует перевёрстки.
    ///
    /// Цветные строки (ADR-112): прогоны цвета текста рисуются как маска (`.clip`), и под
    /// ней — переход строки из `LineTint` по её ширине. Ссылки и перевод — своими цветами.
    private func drawText(
        _ lines: [CTLine], origins: [CGPoint], string: NSString? = nil, context: CGContext, theme: ReaderTheme,
        tinted: Bool = false
    ) {
        var gradients: [Int: CGGradient] = [:]
        for (index, line) in lines.enumerated() {
            guard let runs = CTLineGetGlyphRuns(line) as? [CTRun] else { continue }
            let lineWidth = tinted ? max(CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil)), 1) : 0
            for run in runs {
                let attributes = CTRunGetAttributes(run) as NSDictionary
                // Текст формулы в строке — для поиска и копирования; рисуется сама формула.
                // Буквица (ADR-090) — так же: её знаки в строке, рисуется сама буква.
                if attributes[formulaAttributeName] != nil || attributes[initialAttributeName] != nil { continue }
                let isLink = attributes[footnoteAttributeName] != nil
                    || attributes[linkAttributeName] != nil
                    || attributes[externalLinkAttributeName] != nil
                if attributes[translationAttributeName] != nil {
                    context.setFillColor(attributes[translationAccentAttributeName] != nil ? theme.link : theme.translation)
                } else {
                    context.setFillColor(isLink ? theme.link : theme.foreground)
                }
                let tintRun = tinted && !isLink && attributes[translationAttributeName] == nil
                // Капитель уменьшенными прописными (ADR-090): рисуем по позициям строки,
                // при цветных строках — цветом середины прогона.
                if let string, let fallback = attributes[smallCapsAttributeName] as? SmallCapsFallback {
                    if tintRun {
                        let range = CTRunGetStringRange(run)
                        let from = CTLineGetOffsetForStringIndex(line, range.location, nil)
                        let to = CTLineGetOffsetForStringIndex(line, range.location + range.length, nil)
                        context.setFillColor(LineTint.color(line: index, fraction: (from + to) / 2 / lineWidth, theme: theme))
                    }
                    context.textMatrix = .identity
                    SmallCaps.draw(run: run, fallback: fallback, string: string, origin: origins[index], in: context)
                    continue
                }
                // Прогон с расширенными глифами (ADR-105) — шрифт с матрицей: позиции его глифов
                // в пространстве текстовой матрицы прогона. `CTLineDraw` её применяет, а
                // `CTRunDraw` — только если она стоит в контексте: иначе выключенная строка
                // рисуется на 1 % короче или длиннее, край колонки неровный, а формула в
                // строке съезжает со своего места.
                let matrix = CTRunGetTextMatrix(run)
                context.textMatrix = CGAffineTransform(a: matrix.a, b: matrix.b, c: matrix.c, d: matrix.d, tx: 0, ty: 0)
                context.textPosition = origins[index]
                if tintRun {
                    let phase = index % 4
                    guard let gradient = gradients[phase] ?? LineTint.gradient(line: index, theme: theme) else {
                        CTRunDraw(run, context, CFRange(location: 0, length: 0))
                        continue
                    }
                    gradients[phase] = gradient
                    context.saveGState()
                    context.setTextDrawingMode(.clip)
                    CTRunDraw(run, context, CFRange(location: 0, length: 0))
                    let x = origins[index].x
                    context.drawLinearGradient(
                        gradient, start: CGPoint(x: x, y: origins[index].y), end: CGPoint(x: x + lineWidth, y: origins[index].y),
                        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
                    )
                    context.restoreGState()
                    continue
                }
                CTRunDraw(run, context, CFRange(location: 0, length: 0))
            }
            context.textMatrix = .identity
            drawDecorations(runs, origin: origins[index], context: context, theme: theme)
        }
        context.setFillColor(theme.foreground)
    }

    /// Подчёркивание и зачёркивание книги: `CTRunDraw` их не рисует, линии — сами,
    /// по метрикам шрифта прогона, цветом его текста. Индекс сдвигает линию вместе с собой.
    private func drawDecorations(_ runs: [CTRun], origin: CGPoint, context: CGContext, theme: ReaderTheme) {
        for run in runs {
            let attributes = CTRunGetAttributes(run) as NSDictionary
            guard let raw = attributes[decorationAttributeName] as? Int,
                  let fontValue = attributes[kCTFontAttributeName as String],
                  CFGetTypeID(fontValue as CFTypeRef) == CTFontGetTypeID(),
                  CTRunGetGlyphCount(run) > 0 else { continue }
            let font = fontValue as! CTFont
            let decoration = TextDecoration(rawValue: raw)
            var start = CGPoint.zero
            CTRunGetPositions(run, CFRange(location: 0, length: 1), &start)
            let width = CGFloat(CTRunGetTypographicBounds(run, CFRange(location: 0, length: 0), nil, nil, nil))
            guard width > 0 else { continue }
            let shift = (attributes[kCTBaselineOffsetAttributeName as String] as? NSNumber).map { CGFloat($0.doubleValue) } ?? 0
            let baseline = origin.y + shift
            let thickness = max(CTFontGetUnderlineThickness(font), 0.5)
            let isLink = attributes[footnoteAttributeName] != nil || attributes[linkAttributeName] != nil
                || attributes[externalLinkAttributeName] != nil
            context.setFillColor(isLink ? theme.link : theme.foreground)
            if decoration.contains(.underline) {
                let y = baseline + CTFontGetUnderlinePosition(font) - thickness / 2
                context.fill(CGRect(x: origin.x + start.x, y: y, width: width, height: thickness))
            }
            if decoration.contains(.strikethrough) {
                let y = baseline + CTFontGetXHeight(font) / 2 - thickness / 2
                context.fill(CGRect(x: origin.x + start.x, y: y, width: width, height: thickness))
            }
        }
    }

    /// Буквицы и украшение под заголовком (ADR-090) — цветом текста темы.
    private func drawOpening(_ layout: PageLayout, context: CGContext, theme: ReaderTheme) {
        guard !layout.initialFrames.isEmpty || !layout.ornamentFrames.isEmpty else { return }
        context.saveGState()
        for initial in layout.initialFrames {
            context.setFillColor(initial.isLink ? theme.link : theme.foreground)
            initial.placement.draw(at: initial.anchor, in: context)
        }
        context.setFillColor(theme.foreground)
        context.setStrokeColor(theme.foreground)
        for ornament in layout.ornamentFrames {
            let mark = ornament.mark
            switch mark.kind {
            case .none:
                break
            case .rule:
                context.setLineWidth(0.75)
                context.move(to: CGPoint(x: ornament.center.x - mark.ruleWidth / 2, y: ornament.center.y))
                context.addLine(to: CGPoint(x: ornament.center.x + mark.ruleWidth / 2, y: ornament.center.y))
                context.strokePath()
            case .asterism, .fleuron:
                guard let glyph = mark.glyph else { continue }
                let bounds = CTLineGetImageBounds(glyph, nil)
                context.textPosition = CGPoint(x: ornament.center.x - bounds.midX, y: ornament.center.y - bounds.midY)
                CTLineDraw(glyph, context)
            }
        }
        context.restoreGState()
    }

    /// CoreText разрывает строку по мягкому переносу, но сам дефис не рисует —
    /// дорисовываем его в конце такой строки.
    private func drawHyphens(
        _ lines: [CTLine], origins: [CGPoint], chapter: TypesetChapter, context: CGContext, theme: ReaderTheme,
        tinted: Bool = false
    ) {
        let string = chapter.attributed.string as NSString
        for (index, line) in lines.enumerated() {
            let range = CTLineGetStringRange(line)
            let last = Int(range.location + range.length) - 1
            guard last >= 0, last < string.length, string.character(at: last) == 0x00AD else { continue }
            guard let font = chapter.attributed.attribute(
                NSAttributedString.Key(kCTFontAttributeName as String), at: last, effectiveRange: nil
            ) else { continue }

            let width = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
            // Цветные строки (ADR-112): дефис — цветом конца строки.
            var color = tinted ? LineTint.colors(line: index, theme: theme).end : theme.foreground
            if chapter.attributed.attribute(translationAttributeName, at: last, effectiveRange: nil) != nil {
                color = chapter.attributed.attribute(translationAccentAttributeName, at: last, effectiveRange: nil) != nil
                    ? theme.link : theme.translation
            }
            let hyphen = CTLineCreateWithAttributedString(NSAttributedString(
                string: "-",
                attributes: [
                    NSAttributedString.Key(kCTFontAttributeName as String): font,
                    NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
                ]
            ))
            // Типографская вёрстка без висячей пунктуации (ADR-105) оставляет под дефис
            // место в строке: рисуем его внутри колонки, а не за краем.
            let inside = chapter.typographic && !chapter.hangingPunctuation
                ? CGFloat(CTLineGetTypographicBounds(hyphen, nil, nil, nil)) : 0
            context.textPosition = CGPoint(x: origins[index].x + width - inside, y: origins[index].y)
            CTLineDraw(hyphen, context)
        }
    }

    /// Сноски внизу страницы (ADR-084): линейка, тексты, «продолжение →». Цвета —
    /// из темы в момент отрисовки, как у основного текста.
    private func drawFootnotes(_ layout: PageLayout, context: CGContext, theme: ReaderTheme) {
        guard !layout.placedFootnotes.isEmpty else { return }
        if let rule = layout.footnoteRule {
            context.setFillColor(theme.foreground.copy(alpha: 0.45) ?? theme.foreground)
            context.fill(CGRect(x: 0, y: rule.y, width: rule.width, height: 0.5))
        }
        for note in layout.placedFootnotes {
            let lines = note.slice.lines.map { note.body.lines[$0] }
            drawText(lines, origins: note.origins, context: context, theme: theme)
            drawHyphens(lines, origins: note.origins, chapter: note.body.typeset, context: context, theme: theme)
            if let baseline = note.moreBaseline, let font = layout.moreFont {
                let more = CTLineCreateWithAttributedString(NSAttributedString(
                    string: String(localized: "продолжение →"),
                    attributes: [
                        NSAttributedString.Key(kCTFontAttributeName as String): font,
                        NSAttributedString.Key(kCTForegroundColorAttributeName as String): theme.link,
                    ]
                ))
                let width = CGFloat(CTLineGetTypographicBounds(more, nil, nil, nil))
                context.textPosition = CGPoint(x: layout.columnSize.width - width, y: baseline)
                CTLineDraw(more, context)
            }
        }
        context.setFillColor(theme.foreground)
    }

    /// Формулы (ADR-073) рисуются векторно цветом текста темы: смена темы, в том
    /// числе ночной, не требует перевёрстки.
    private func drawFormulas(_ layout: PageLayout, context: CGContext, theme: ReaderTheme) {
        for formula in layout.formulaFrames {
            formula.placement.box.draw(
                in: context, at: formula.origin, scale: formula.placement.scale,
                color: formula.isLink ? theme.link : theme.foreground
            )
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

/// Линейка на развороте: строка экрана сквозь колонки → колонка и строка в ней.
public enum PageFocus {
    /// -1 — последняя строка экрана. В остальных колонках рисуем строку -2:
    /// приглушить всё.
    public static func local(_ line: Int?, lineCounts: [Int]) -> (column: Int, line: Int)? {
        guard var line else { return nil }
        let total = lineCounts.reduce(0, +)
        guard total > 0 else { return nil }
        if line < 0 { line = total - 1 }
        line = min(line, total - 1)
        for (column, count) in lineCounts.enumerated() {
            if line < count { return (column, line) }
            line -= count
        }
        return nil
    }
}
