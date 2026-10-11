import CoreGraphics
import CoreText
import Foundation
import MBookDomain

/// Где показывать текст сноски (ADR-084).
public enum FootnotePlacement: String, Sendable, Codable, CaseIterable {
    /// По тапу на маркер — поповер (ADR-012).
    case popover
    /// Внизу страницы, под короткой линейкой, мелким кеглем — как в бумажной книге.
    case bottom

    public var title: String {
        switch self {
        case .popover: String(localized: "Поповером")
        case .bottom: String(localized: "Внизу страницы")
        }
    }
}

/// Кусок сноски на странице: строки тела с `lines.lowerBound` до `lines.upperBound`.
/// Длинная сноска делится между страницами по строкам, как в наборе.
public struct FootnoteSlice: Sendable, Hashable {
    public let id: String
    public let lines: Range<Int>
    /// Начало сноски — на прошлой странице.
    public var continued: Bool { lines.lowerBound > 0 }
    /// Дальше сноска не поместилась (последняя страница главы): внизу — «продолжение →»,
    /// тап открывает её целиком.
    public let truncated: Bool

    public init(id: String, lines: Range<Int>, truncated: Bool = false) {
        self.id = id
        self.lines = lines
        self.truncated = truncated
    }
}

/// Тело сноски, сверстанное мелким кеглем на ширину колонки. Строки считаются один
/// раз — дальше страница берёт из них нужный кусок.
/// `CTLine` после создания не меняется — отсюда `@unchecked Sendable`.
public final class FootnoteBody: @unchecked Sendable {
    public let id: String
    public let label: String
    /// Сверстанный текст: строка, переносы — как у главы.
    public let typeset: TypesetChapter
    let lines: [CTLine]
    /// Базовая линия строки от верха тела, вниз.
    let baselines: [CGFloat]
    /// Нижний край строки (с выносными) от верха тела, вниз.
    let bottoms: [CGFloat]

    init(id: String, label: String, typeset: TypesetChapter, width: CGFloat) {
        self.id = id
        self.label = label
        self.typeset = typeset
        let height: CGFloat = 100_000
        let framesetter = CTFramesetterCreateWithAttributedString(typeset.attributed)
        let frame = CTFramesetterCreateFrame(
            framesetter, CFRange(location: 0, length: 0),
            CGPath(rect: CGRect(x: 0, y: 0, width: max(width, 1), height: height), transform: nil), nil
        )
        let lines = (CTFrameGetLines(frame) as? [CTLine]) ?? []
        var origins = [CGPoint](repeating: .zero, count: lines.count)
        CTFrameGetLineOrigins(frame, CFRange(location: 0, length: 0), &origins)
        self.lines = lines
        baselines = origins.map { height - $0.y }
        bottoms = zip(lines, origins).map { line, origin in
            var descent: CGFloat = 0
            CTLineGetTypographicBounds(line, nil, &descent, nil)
            return height - origin.y + descent
        }
    }

    public var lineCount: Int { lines.count }

    /// Верх строки: низ предыдущей (с межстрочным промежутком), у первой — 0.
    func top(of line: Int) -> CGFloat { line == 0 ? 0 : bottoms[line - 1] }

    /// Высота строк `range` одним куском.
    public func height(of range: Range<Int>) -> CGFloat {
        guard !range.isEmpty, range.upperBound <= lines.count else { return 0 }
        return bottoms[range.upperBound - 1] - top(of: range.lowerBound)
    }

    /// Сколько строк, начиная с `line`, помещается в высоту `room`.
    func fit(from line: Int, room: CGFloat) -> Int {
        guard room > 0 else { return 0 }
        var count = 0
        while line + count < lines.count, height(of: line..<(line + count + 1)) <= room + 0.01 { count += 1 }
        return count
    }
}

/// Сноски главы для низа страницы: тела и размеры зоны. `CTFont` неизменяемый —
/// отсюда `@unchecked Sendable`.
public struct FootnoteArea: @unchecked Sendable {
    public let bodies: [String: FootnoteBody]
    /// Промежуток над линейкой + линейка + промежуток под ней.
    public let separator: CGFloat
    /// Промежуток между соседними сносками.
    public let noteGap: CGFloat
    /// Строка «продолжение →» у обрезанной сноски.
    public let moreHeight: CGFloat
    /// Шрифт подписи «продолжение →».
    let moreFont: CTFont
    /// Сколько колонки сноски могут занять. Остальное — текст: страница не
    /// превращается в страницу одних сносок, а длинная сноска едет дальше.
    public static let maximumShare: CGFloat = 0.5

    /// Сколько колонки высотой `columnHeight` могут занять сноски вместе с линейкой.
    public func cap(columnHeight: CGFloat) -> CGFloat { (columnHeight * Self.maximumShare).rounded(.down) }
}

extension FootnoteArea {
    /// Тела сносок мелким кеглем. `nodes` — что нашлось в книге; ненайденные
    /// остаются только поповером: маркер есть, текста внизу нет.
    public static func make(
        nodes: [String: DocumentNode], labels: [String: String], settings: ReaderSettings,
        columnWidth: CGFloat, language: String?
    ) -> FootnoteArea {
        let noteSettings = bodySettings(settings)
        let builder = AttributedBuilder(settings: noteSettings)
        var bodies: [String: FootnoteBody] = [:]
        for (id, node) in nodes {
            let label = labels[id] ?? ""
            let blocks = prepare(node, label: label)
            guard !blocks.isEmpty else { continue }
            let typeset = builder.build(AttributedBuilder.Input(
                node: .block(.section(id: nil), attrs: NodeAttributes(), children: blocks),
                spineIndex: 0, columnWidth: Double(columnWidth), columnHeight: 100_000, bookLanguage: language
            ))
            guard typeset.length > 0 else { continue }
            let body = FootnoteBody(id: id, label: label, typeset: typeset, width: columnWidth)
            if body.lineCount > 0 { bodies[id] = body }
        }
        let main = settings.fontSize
        return FootnoteArea(
            bodies: bodies,
            separator: (main * 1.1).rounded(),
            noteGap: (noteSettings.fontSize * 0.25).rounded(),
            moreHeight: (noteSettings.fontSize * 1.35).rounded(.up),
            moreFont: CTFontCreateWithName(settings.fontFamily as CFString, noteSettings.fontSize * 0.9, nil)
        )
    }

    /// Мелкий кегль, без отступов и стилей книги: CSS блока сносок рассчитан на
    /// отдельную страницу, а не на низ чужой.
    static func bodySettings(_ settings: ReaderSettings) -> ReaderSettings {
        var copy = settings
        copy.fontSize = (settings.fontSize * 0.8).rounded()
        copy.lineHeightMultiple = max(1.1, settings.lineHeightMultiple - 0.15)
        copy.paragraphIndent = 0
        copy.paragraphSpacing = 0
        copy.respectBookStyles = false
        copy.bookFonts = false
        copy.hangingPunctuation = false
        // Начало главы (ADR-090) — не для сносок: ни буквицы, ни капители, ни спуска.
        copy.initialLetter = .off
        copy.openingSmallCaps = .off
        copy.chapterOpening = false
        copy.bookInitials = false
        return copy
    }

    /// Дерево сноски → блоки для вёрстки. Заголовок FB2 с тем же номером, что у
    /// маркера, выбрасывается; картинки — тоже (внизу страницы им не место, поповер
    /// и сама книга их покажут); формула — её текстом. Номер ставится в начало
    /// первого абзаца верхним индексом, если книга не написала его сама.
    static func prepare(_ node: DocumentNode, label: String) -> [DocumentNode] {
        var blocks = flatten(node, label: label)
        let bare = label.trimmingCharacters(in: CharacterSet(charactersIn: "[]() .*"))
        let start = blocks.first.map { TextNormalizer.normalize($0.plainText).trimmed } ?? ""
        let startsWithLabel = !label.isEmpty && (start.hasPrefix(label)
            || start.trimmingCharacters(in: CharacterSet(charactersIn: "[( ")).hasPrefix(bare.isEmpty ? label : bare))
        if !label.isEmpty, !startsWithLabel, let first = blocks.first {
            blocks[0] = prepending(label, to: first)
        }
        return blocks
    }

    private static func flatten(_ node: DocumentNode, label: String) -> [DocumentNode] {
        switch node {
        case .block(.heading, let attrs, let children):
            let text = TextNormalizer.normalize(children.map(\.plainText).joined()).trimmed
            let bare = text.trimmingCharacters(in: CharacterSet(charactersIn: "[]() .*"))
            let labelBare = label.trimmingCharacters(in: CharacterSet(charactersIn: "[]() .*"))
            if bare.isEmpty || bare == labelBare { return [] }
            return [.block(.paragraph, attrs: attrs, children: [.inline(.strong, children: clean(children))])]
        case .block(.section, _, let children), .block(.figure, _, let children):
            return children.flatMap { flatten($0, label: label) }
        case .block(let kind, let attrs, let children):
            let inner = children.contains(where: \.isBlock)
                ? children.flatMap { flatten($0, label: label) }
                : clean(children)
            guard !TextNormalizer.normalize(inner.map(\.plainText).joined()).trimmed.isEmpty else { return [] }
            return [.block(kind, attrs: attrs, children: inner)]
        case .text, .inline, .math:
            let inline = clean([node])
            guard !TextNormalizer.normalize(inline.map(\.plainText).joined()).trimmed.isEmpty else { return [] }
            return [.block(.paragraph, attrs: NodeAttributes(), children: inline)]
        case .image, .rule:
            return []
        }
    }

    /// Строчное содержимое без картинок; формула — текстом.
    private static func clean(_ nodes: [DocumentNode]) -> [DocumentNode] {
        nodes.compactMap { node in
            switch node {
            case .image, .rule: return nil
            case .math(let formula): return .text(formula.text)
            case .inline(let kind, let children): return .inline(kind, children: clean(children))
            case .block(let kind, let attrs, let children): return .block(kind, attrs: attrs, children: clean(children))
            case .text: return node
            }
        }
    }

    private static func prepending(_ label: String, to node: DocumentNode) -> DocumentNode {
        let mark: [DocumentNode] = [.inline(.superscriptText, children: [.text(label)]), .text("\u{00A0}")]
        guard case .block(let kind, let attrs, let children) = node else { return node }
        if let index = children.firstIndex(where: \.isBlock) {
            var copy = children
            copy[index] = prepending(label, to: children[index])
            return .block(kind, attrs: attrs, children: copy)
        }
        return .block(kind, attrs: attrs, children: mark + children)
    }

    /// Маркеры сносок в диапазоне главы, по порядку: идентификатор, подпись, где стоит.
    public static func markers(in chapter: TypesetChapter, range: NSRange? = nil) -> [(id: String, label: String, range: NSRange)] {
        let whole = NSRange(location: 0, length: chapter.length)
        let range = range.map { NSIntersectionRange($0, whole) } ?? whole
        guard range.length > 0 else { return [] }
        let string = chapter.attributed.string as NSString
        var result: [(id: String, label: String, range: NSRange)] = []
        chapter.attributed.enumerateAttribute(footnoteAttributeName, in: range) { value, subrange, _ in
            guard let id = value as? String else { return }
            result.append((id, FootnoteMark.label(string.substring(with: subrange)), subrange))
        }
        return result
    }
}

private extension DocumentNode {
    var isBlock: Bool { if case .block = self { true } else { false } }
}

extension FootnoteMark {
    /// Текст маркера без скобок и мягких переносов: «[12]» → «12».
    static func label(_ raw: String) -> String {
        raw.replacingOccurrences(of: "\u{00AD}", with: "")
            .trimmingCharacters(in: CharacterSet(charactersIn: "[]() ").union(.whitespaces))
    }
}

/// Раскладка сносок по страницам (ADR-084). Чистая функция от того, что уже
/// известно о странице: хвост с прошлой страницы, маркеры на этой и место под
/// сноски. Её же зовёт пагинатор и восстановление страниц из кэша — поэтому
/// кэшу достаточно хранить место, а куски сносок выводятся заново бит в бит.
struct FootnoteFlow {
    /// Сноска, которая ещё не показана целиком: с какой строки продолжать.
    struct Pending: Sendable, Hashable {
        let id: String
        let line: Int
    }

    struct Placement {
        var slices: [FootnoteSlice] = []
        var carry: [Pending] = []
        var height: CGFloat = 0
    }

    let area: FootnoteArea

    /// Сноски, чьи маркеры в диапазоне, — без повторов и без тех, что уже в хвосте.
    func ids(in range: NSRange, chapter: TypesetChapter, excluding carry: [Pending]) -> [String] {
        var seen = Set(carry.map(\.id))
        var result: [String] = []
        for marker in FootnoteArea.markers(in: chapter, range: range)
        where area.bodies[marker.id] != nil && seen.insert(marker.id).inserted {
            result.append(marker.id)
        }
        return result
    }

    /// Сколько места снизу нужно под эти сноски вместе с линейкой; 0 — сносок нет.
    func reserve(for placement: Placement) -> CGFloat {
        placement.slices.isEmpty ? 0 : (area.separator + placement.height).rounded(.up)
    }

    /// Разложить хвост и новые сноски в высоту `capacity` (без линейки). Хвост идёт
    /// первым: так в наборе продолжение сноски стоит над сносками этой страницы.
    /// `last` — последняя страница главы: что не поместилось, обрезается
    /// с «продолжение →», дальше страниц нет.
    func fill(carry: [Pending], ids: [String], capacity: CGFloat, last: Bool) -> Placement {
        let queue = carry.filter { area.bodies[$0.id] != nil } + ids.map { Pending(id: $0, line: 0) }
        var result = Placement()
        for (position, item) in queue.enumerated() {
            guard let body = area.bodies[item.id], item.line < body.lineCount else { continue }
            let gap = result.slices.isEmpty ? 0 : area.noteGap
            let room = capacity - result.height - gap
            let remaining = body.lineCount - item.line
            let fits = body.fit(from: item.line, room: room)
            if fits == remaining {
                result.slices.append(FootnoteSlice(id: item.id, lines: item.line..<body.lineCount))
                result.height += gap + body.height(of: item.line..<body.lineCount)
                continue
            }
            if last {
                let cut = body.fit(from: item.line, room: room - area.moreHeight)
                if cut > 0 {
                    let lines = item.line..<(item.line + cut)
                    result.slices.append(FootnoteSlice(id: item.id, lines: lines, truncated: true))
                    result.height += gap + body.height(of: lines) + area.moreHeight
                }
                return result
            }
            // Одна строка начала сноски под чужими — обрывок: сноска целиком едет
            // дальше. Первая сноска страницы режется как есть, иначе хвост
            // мог бы ездить вечно.
            var take = fits
            if take == 1, remaining > 1, !result.slices.isEmpty { take = 0 }
            if take > 0 {
                let lines = item.line..<(item.line + take)
                result.slices.append(FootnoteSlice(id: item.id, lines: lines))
                result.height += gap + body.height(of: lines)
                result.carry = [Pending(id: item.id, line: item.line + take)]
            } else {
                result.carry = [item]
            }
            result.carry += queue[(position + 1)...]
            return result
        }
        return result
    }

    /// Каждая сноска из `ids` начинается на этой странице: целиком или хотя бы
    /// двумя строками — одна строка начала под линейкой выглядит обрывком.
    func startsAll(_ ids: [String], in placement: Placement) -> Bool {
        ids.allSatisfy { id in
            guard let body = area.bodies[id],
                  let slice = placement.slices.first(where: { $0.id == id && $0.lines.lowerBound == 0 }) else { return false }
            return slice.lines.count >= 2 || slice.lines.count == body.lineCount
        }
    }

    /// Сноски страницы, когда текст и место под сноски уже известны. На последней
    /// странице главы под сноски идёт и пустой низ под текстом.
    func place(carry: [Pending], ids: [String], reserve: CGFloat, textHeight: CGFloat,
               columnHeight: CGFloat, last: Bool) -> Placement {
        var capacity = reserve > 0 ? reserve - area.separator : 0
        if last { capacity = max(capacity, columnHeight - textHeight - area.separator) }
        guard capacity > 0 else {
            return Placement(carry: last ? [] : carry + ids.map { Pending(id: $0, line: 0) })
        }
        return fill(carry: carry, ids: ids, capacity: capacity, last: last)
    }

    /// Куски сносок для страниц из кэша: тот же расчёт, что у пагинатора, по
    /// сохранённому месту под сноски.
    static func restore(_ pages: [PageBox], chapter: TypesetChapter, columnHeight: CGFloat) -> [PageBox] {
        guard let area = chapter.footnoteArea, !area.bodies.isEmpty else { return pages }
        let flow = FootnoteFlow(area: area)
        var carry: [Pending] = []
        return pages.enumerated().map { index, page in
            let ids = flow.ids(in: page.range, chapter: chapter, excluding: carry)
            let placement = flow.place(
                carry: carry, ids: ids, reserve: page.footnoteReserve, textHeight: page.contentHeight,
                columnHeight: columnHeight, last: index == pages.count - 1
            )
            carry = placement.carry
            return page.with(footnotes: placement.slices)
        }
    }
}
