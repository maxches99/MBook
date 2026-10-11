import Foundation
import MBookDomain

/// Блоки книги по порядку — то, из чего разметка собирает главы (ADR-085).
public struct ChapterUnits: Sendable {
    public enum Kind: Sendable, Hashable {
        case paragraph, heading, rule, other
    }

    public struct Unit: Sendable {
        public var node: DocumentNode
        /// Глава файла, где блок лежит.
        public var spine: Int
        /// Начало текста: пробелы схлопнуты, мягкие переносы убраны, не длиннее 200.
        public var text: String
        /// Длина полного текста блока — для размера глав.
        public var length: Int
        public var kind: Kind
        /// Абзац выровнен по центру (в TXT — строка с большим отступом слева).
        public var centered: Bool

        public var isRule: Bool { kind == .rule }
        public var isHeadingCandidate: Bool { kind != .other }
    }

    /// Начало главы из самого файла: блок и название из оглавления.
    public struct FileChapter: Sendable, Hashable {
        public var unit: Int
        public var title: String
    }

    public var units: [Unit]
    /// Блоки по главам файла: глава `i` — `fileRanges[i]` (пустой диапазон — в главе нет блоков).
    public var fileRanges: [Range<Int>]
    public var fileChapterStarts: [FileChapter]
    /// id якоря (элемента, секции, `<a id>`) → блок, в котором он лежит.
    public var anchors: [String: Int]

    public var count: Int { units.count }

    /// Блоки документа. Главы, которые не разобрались, пропускаются: место в них
    /// не переносится, но книга открывается.
    public static func make(_ document: any BookDocument) async -> ChapterUnits {
        var units: [Unit] = []
        var ranges: [Range<Int>] = []
        var anchors: [String: Int] = [:]
        for item in document.spine {
            let start = units.count
            if let node = try? await document.content(of: item) {
                var flat: [DocumentNode] = []
                flatten(node, into: &flat)
                for block in flat {
                    let index = units.count
                    collectAnchors(block) { if anchors[$0] == nil { anchors[$0] = index } }
                    units.append(unit(block, spine: item.index))
                }
            }
            ranges.append(start..<units.count)
        }
        var result = ChapterUnits(units: units, fileRanges: ranges, fileChapterStarts: [], anchors: anchors)
        result.fileChapterStarts = result.fileChapters(toc: document.toc)
        return result
    }

    /// Главы файла, которые настоящие главы: с якорем в оглавлении, с заголовком
    /// в начале или с названием, которое есть в первых строках. «Часть N», которые
    /// TXT нарезал сам по 30 тысяч знаков, сюда не попадают.
    private func fileChapters(toc: [TOCEntry]) -> [FileChapter] {
        var seen: Set<Int> = []
        var result: [FileChapter] = []
        func visit(_ entries: [TOCEntry]) {
            for entry in entries {
                defer { visit(entry.children) }
                guard fileRanges.indices.contains(entry.spineIndex) else { continue }
                let range = fileRanges[entry.spineIndex]
                var unit: Int?
                if let anchor = entry.anchor, let found = anchors[anchor] {
                    unit = found
                } else if let first = range.first {
                    let title = Self.normalized(entry.title)
                    let head = range.prefix(3)
                    if units[first].kind == .heading || head.contains(where: { units[$0].text == title }) { unit = first }
                }
                guard let unit, !seen.contains(unit) else { continue }
                seen.insert(unit)
                result.append(FileChapter(unit: unit, title: entry.title))
            }
        }
        visit(toc)
        return result.sorted { $0.unit < $1.unit }
    }

    /// Отметка блока вручную.
    public func mark(_ unit: Int) -> ChapterMarkup.Mark {
        ChapterMarkup.Mark(unit: unit, text: String(units[unit].text.prefix(40)))
    }

    /// Блок отметки: тот же номер с тем же текстом, а если файл сменился — ближайший
    /// блок с таким текстом. nil — такой строки в книге больше нет.
    public func resolve(_ mark: ChapterMarkup.Mark) -> Int? {
        func same(_ index: Int) -> Bool { units.indices.contains(index) && units[index].text.hasPrefix(mark.text) }
        if same(mark.unit) { return mark.unit }
        for distance in 1...400 {
            if same(mark.unit - distance) { return mark.unit - distance }
            if same(mark.unit + distance) { return mark.unit + distance }
        }
        return nil
    }

    /// Блок главы файла по смещению в её тексте — по началам блоков в тексте главы.
    public func unit(spine: Int, starts: [Int], offset: Int) -> Int? {
        guard fileRanges.indices.contains(spine), !fileRanges[spine].isEmpty else { return nil }
        let local = (starts.lastIndex { $0 <= offset }) ?? 0
        return fileRanges[spine].lowerBound + local
    }

    // MARK: - Разбор

    static func flatten(_ node: DocumentNode, into out: inout [DocumentNode]) {
        if case let .block(.section(id), attrs, children) = node {
            let start = out.count
            for child in children { flatten(child, into: &out) }
            if let anchor = id ?? attrs.id, out.count > start { out[start] = withAnchor(out[start], anchor) }
            return
        }
        out.append(node)
    }

    /// Якорь раскрытой секции переезжает на её первый блок: ссылки на секцию работают.
    private static func withAnchor(_ node: DocumentNode, _ anchor: String) -> DocumentNode {
        guard case let .block(kind, attrs, children) = node else { return node }
        if attrs.id == nil {
            var copy = attrs
            copy.id = anchor
            return .block(kind, attrs: copy, children: children)
        }
        if attrs.id == anchor { return node }
        return .block(kind, attrs: attrs, children: [.inline(.anchor(id: anchor), children: [])] + children)
    }

    private static func collectAnchors(_ node: DocumentNode, _ add: (String) -> Void) {
        switch node {
        case let .block(kind, attrs, children):
            if case let .section(id?) = kind { add(id) }
            if let id = attrs.id { add(id) }
            for child in children { collectAnchors(child, add) }
        case let .inline(kind, children):
            if case let .anchor(id) = kind { add(id) }
            for child in children { collectAnchors(child, add) }
        default:
            break
        }
    }

    static func unit(_ node: DocumentNode, spine: Int) -> Unit {
        let plain = node.plainText
        var kind = Kind.other
        var centered = false
        switch node {
        case let .block(.paragraph, attrs, _):
            kind = .paragraph
            centered = attrs.style.alignment == .center
        case let .block(.heading, attrs, _):
            kind = .heading
            centered = attrs.style.alignment == .center
        case .rule:
            kind = .rule
        default:
            break
        }
        return Unit(node: node, spine: spine, text: normalized(String(plain.prefix(400))), length: plain.count,
                    kind: kind, centered: centered)
    }

    public static func normalized(_ text: String) -> String {
        let collapsed = text.replacingOccurrences(of: "\u{00AD}", with: "")
            .components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
        return String(collapsed.prefix(200))
    }
}

/// Книга, нарезанная на главы по разметке (ADR-085). Блоки те же и в том же
/// порядке, что в файле, меняются только границы глав и вид строк-заголовков:
/// абзац, отмеченный заголовком, становится заголовком с тем же текстом. Поэтому
/// любое место переносится между нарезками точно: блок и смещение внутри него.
public final class ChapterMarkupDocument: BookDocument {
    /// Длиннее — глава режется на части по блокам: одна глава на мегабайт верстается медленно.
    static let longChapter = 60_000
    static let partLength = 30_000

    public let base: any BookDocument
    public let units: ChapterUnits
    public let markup: ChapterMarkup
    /// Главы — подряд идущие блоки.
    public let ranges: [Range<Int>]
    public let spine: [SpineItem]
    public let toc: [TOCEntry]
    /// Блок-заголовок → уровень (0 — часть, 1 — глава).
    private let headings: [Int: Int]
    private let chapterOfUnit: [Int]

    public var metadata: BookMetadata { base.metadata }
    public var layout: BookLayout { base.layout }
    public var pageProgression: PageProgression { base.pageProgression }
    public var footnotes: [String: DocumentNode] { base.footnotes }
    public var spineVersion: Int { base.spineVersion }

    public init(base: any BookDocument, units: ChapterUnits, markup: ChapterMarkup) {
        self.base = base
        self.units = units
        self.markup = markup
        let headings = ChapterDetector.headings(markup, units: units)
        self.headings = headings
        let layout = Self.layout(units: units, headings: headings)
        ranges = layout.ranges
        var owner = [Int](repeating: 0, count: units.count)
        for (chapter, range) in layout.ranges.enumerated() { for unit in range { owner[unit] = chapter } }
        chapterOfUnit = owner
        spine = layout.ranges.enumerated().map { index, range in
            SpineItem(id: "markup-\(index)", index: index,
                      characterCount: max(range.reduce(0) { $0 + units.units[$1].length }, 1))
        }
        toc = Self.toc(titles: layout.titles, levels: layout.levels)
    }

    /// Разметка применяется к книге, только если в ней есть что применять.
    public static func open(base: any BookDocument, markup: ChapterMarkup?) async -> any BookDocument {
        guard let markup, !markup.isOriginal, base.layout == .reflowable else { return base }
        let units = await ChapterUnits.make(base)
        guard !units.units.isEmpty else { return base }
        return ChapterMarkupDocument(base: base, units: units, markup: markup)
    }

    public func chapter(ofUnit unit: Int) -> Int { chapterOfUnit.indices.contains(unit) ? chapterOfUnit[unit] : 0 }

    public func content(of item: SpineItem) async throws -> DocumentNode {
        guard ranges.indices.contains(item.index) else { throw BookError.corrupted("глава \(item.index) отсутствует") }
        let children = ranges[item.index].map { index -> DocumentNode in
            let unit = units.units[index]
            guard let level = headings[index], unit.kind == .paragraph,
                  case let .block(_, attrs, children) = unit.node else { return unit.node }
            // Тот же текст, но заголовком: без красной строки абзаца.
            return .block(.heading(level: level + 1), attrs: NodeAttributes(id: attrs.id, lang: attrs.lang), children: children)
        }
        return .block(.section(id: nil), attrs: NodeAttributes(), children: children)
    }

    public func resource(_ ref: ResourceRef) async throws -> Data { try await base.resource(ref) }

    public func footnote(_ id: String) async -> DocumentNode? { await base.footnote(id) }

    /// Ссылка разрешается файлом, а глава — по блоку, где лежит якорь.
    public func resolveLink(_ target: String) -> LinkLocation? {
        guard let location = base.resolveLink(target) else { return nil }
        if let anchor = location.anchor, let unit = units.anchors[anchor] {
            return LinkLocation(spineIndex: chapter(ofUnit: unit), anchor: anchor)
        }
        guard units.fileRanges.indices.contains(location.spineIndex) else { return nil }
        let first = units.fileRanges[location.spineIndex].lowerBound
        return LinkLocation(spineIndex: chapter(ofUnit: min(first, max(units.count - 1, 0))), anchor: location.anchor)
    }

    /// Глава в предпросмотре разметки: первый блок, название, длина.
    public struct Preview: Sendable, Hashable, Identifiable {
        public var unit: Int
        public var title: String?
        public var length: Int
        public var level: Int
        public var id: Int { unit }
    }

    /// Какие главы получатся — без сборки документа: для экрана разметки.
    public static func preview(units: ChapterUnits, markup: ChapterMarkup) -> [Preview] {
        let headings = ChapterDetector.headings(markup, units: units)
        let layout = layout(units: units, headings: headings)
        return layout.ranges.indices.map { index in
            let range = layout.ranges[index]
            return Preview(unit: range.lowerBound, title: layout.titles[index],
                           length: range.reduce(0) { $0 + units.units[$1].length }, level: layout.levels[index])
        }
    }

    // MARK: - Нарезка

    struct Layout {
        var ranges: [Range<Int>] = []
        var titles: [String?] = []
        var levels: [Int] = []
    }

    static func layout(units: ChapterUnits, headings: [Int: Int]) -> Layout {
        var starts = headings.keys.sorted()
        if starts.first != 0 { starts.insert(0, at: 0) }
        let fileTitles = Dictionary(units.fileChapterStarts.map { ($0.unit, $0.title) }, uniquingKeysWith: { first, _ in first })
        var result = Layout()
        for (position, start) in starts.enumerated() {
            let end = position + 1 < starts.count ? starts[position + 1] : units.count
            guard start < end else { continue }
            let title: String? = headings[start].map { _ in Self.title(of: start, units: units, fileTitle: fileTitles[start]) }
            // Длинная глава — на части по блокам; оглавление ведёт к первой.
            var pieceStart = start
            var length = 0
            let total = (start..<end).reduce(0) { $0 + units.units[$1].length }
            var first = true
            for index in start..<end {
                length += units.units[index].length
                let last = index + 1 == end
                if !last, total > longChapter, length >= partLength {
                    result.ranges.append(pieceStart..<(index + 1))
                    result.titles.append(first ? title : nil)
                    result.levels.append(headings[start] ?? 1)
                    first = false
                    pieceStart = index + 1
                    length = 0
                }
            }
            result.ranges.append(pieceStart..<end)
            result.titles.append(first ? title : nil)
            result.levels.append(headings[start] ?? 1)
        }
        return result
    }

    /// Название главы: текст строки-заголовка; у разделителя «* * *» — начало
    /// следующего абзаца, иначе в оглавлении был бы столбик звёздочек.
    static func title(of unit: Int, units: ChapterUnits, fileTitle: String?) -> String {
        let text = units.units[unit].text
        let isSeparator = units.units[unit].isRule || ChapterDetector.matches(units.units[unit], .stars)
        if !isSeparator, !text.isEmpty { return String(text.prefix(80)) }
        if let fileTitle, !fileTitle.isEmpty { return fileTitle }
        if let next = units.units[(unit + 1)...].prefix(5).first(where: { !$0.text.isEmpty && $0.kind != .rule }) {
            let words = next.text.prefix(40)
            return words.count < next.text.count ? words + "…" : String(words)
        }
        return "* * *"
    }

    /// Оглавление: части — с главами внутри, если есть и те и другие.
    static func toc(titles: [String?], levels: [Int]) -> [TOCEntry] {
        let titled = titles.indices.filter { titles[$0] != nil }
        let hasParts = titled.contains { levels[$0] == 0 } && titled.contains { levels[$0] > 0 }
        guard hasParts else {
            return titled.map { TOCEntry(id: "markup-\($0)", title: titles[$0] ?? "", spineIndex: $0) }
        }
        var result: [TOCEntry] = []
        var part: (index: Int, children: [TOCEntry])?
        func closePart() {
            if let part {
                result.append(TOCEntry(id: "markup-\(part.index)", title: titles[part.index] ?? "", spineIndex: part.index,
                                       children: part.children))
            }
            part = nil
        }
        for index in titled {
            if levels[index] == 0 {
                closePart()
                part = (index, [])
            } else if part != nil {
                part?.children.append(TOCEntry(id: "markup-\(index)", title: titles[index] ?? "", spineIndex: index, level: 1))
            } else {
                result.append(TOCEntry(id: "markup-\(index)", title: titles[index] ?? "", spineIndex: index))
            }
        }
        closePart()
        return result
    }
}
