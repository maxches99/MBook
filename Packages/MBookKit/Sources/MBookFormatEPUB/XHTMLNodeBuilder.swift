import Foundation
import MBookDomain
import MBookXML

/// XHTML → `DocumentNode`. Поддерживается подмножество из FORMATS: всё остальное
/// молча игнорируется, но текст внутри сохраняется — терять содержимое нельзя.
enum XHTMLNodeBuilder {
    static let blockTags: Set<String> = [
        "p", "div", "section", "article", "aside", "blockquote", "h1", "h2", "h3", "h4", "h5", "h6",
        "ul", "ol", "li", "pre", "table", "tr", "figure", "figcaption", "hr", "header", "footer", "main", "nav",
    ]

    static func build(_ body: MarkupElement, baseDirectory: String) -> DocumentNode {
        .block(.section(id: body["id"]), attrs: NodeAttributes(id: body["id"]),
               children: blocks(in: body, baseDirectory: baseDirectory, depth: 0))
    }

    /// Разбор смешанного содержимого: голый текст между блоками не теряется,
    /// а заворачивается в абзац.
    private static func blocks(in element: MarkupElement, baseDirectory: String, depth: Int) -> [DocumentNode] {
        var result: [DocumentNode] = []
        var pendingInlines: [DocumentNode] = []

        func flush() {
            let text = pendingInlines.map(\.plainText).joined()
            defer { pendingInlines.removeAll() }
            guard !TextNormalizer.isBlank(text) else { return }
            result.append(.block(.paragraph, attrs: NodeAttributes(style: Styles.paragraph()), children: pendingInlines))
        }

        for content in element.children {
            switch content {
            case .text(let string):
                if !string.isEmpty { pendingInlines.append(.text(string)) }
            case .element(let child) where blockTags.contains(child.name):
                flush()
                result.append(contentsOf: block(child, baseDirectory: baseDirectory, depth: depth))
            case .element(let child):
                pendingInlines.append(contentsOf: inline(child, baseDirectory: baseDirectory))
            }
        }
        flush()
        return result
    }

    private static func block(_ element: MarkupElement, baseDirectory: String, depth: Int) -> [DocumentNode] {
        let id = element["id"]
        let classes = (element["class"] ?? "").lowercased()
        let inlineStyle = Styles.parse(element["style"])
        let lang = element["lang"]

        func attributes(_ base: ComputedStyle) -> NodeAttributes {
            NodeAttributes(id: id, style: Styles.merge(base, inlineStyle), lang: lang)
        }

        switch element.name {
        case "hr":
            return [.rule]

        case "h1", "h2", "h3", "h4", "h5", "h6":
            let level = Int(String(element.name.dropFirst())) ?? 1
            return [.block(.heading(level: level), attrs: attributes(Styles.heading(level: level)),
                           children: inlines(in: element, baseDirectory: baseDirectory))]

        case "p":
            if classes.contains("verse") || classes.contains("stanza") {
                return [.block(.verse, attrs: attributes(Styles.verse()), children: inlines(in: element, baseDirectory: baseDirectory))]
            }
            return [.block(.paragraph, attrs: attributes(Styles.paragraph()),
                           children: inlines(in: element, baseDirectory: baseDirectory))]

        case "blockquote":
            let kind: BlockKind = classes.contains("epigraph") ? .epigraph : .blockquote
            return [.block(kind, attrs: attributes(Styles.quote(isEpigraph: kind == .epigraph)),
                           children: blocks(in: element, baseDirectory: baseDirectory, depth: depth + 1))]

        case "pre":
            var style = ComputedStyle()
            style.monospaced = true
            style.spaceBefore = 0.6
            style.spaceAfter = 0.6
            return [.block(.codeBlock, attrs: attributes(style), children: inlines(in: element, baseDirectory: baseDirectory))]

        case "ul", "ol":
            let ordered = element.name == "ol"
            let items = element.children(named: "li").map { item -> DocumentNode in
                var style = ComputedStyle()
                style.marginLeading = 1.5
                return .block(.listItem, attrs: NodeAttributes(id: item["id"], style: style),
                              children: blocks(in: item, baseDirectory: baseDirectory, depth: depth + 1))
            }
            return [.block(.list(ordered: ordered), attrs: attributes(ComputedStyle()), children: items)]

        case "li":
            return blocks(in: element, baseDirectory: baseDirectory, depth: depth + 1)

        case "table":
            // Таблицы в v1 не верстаются: строка читается как абзац из ячеек.
            return element.descendants(named: "tr").map { row in
                let cells = row.elements.map { TextNormalizer.normalize($0.text) }.filter { !$0.isEmpty }
                return .block(.paragraph, attrs: NodeAttributes(), children: [.text(cells.joined(separator: " · "))])
            }

        case "figure":
            return [.block(.figure, attrs: attributes(ComputedStyle()),
                           children: blocks(in: element, baseDirectory: baseDirectory, depth: depth + 1))]

        case "figcaption":
            var style = ComputedStyle()
            style.italic = true
            style.alignment = .center
            style.fontScale = 0.9
            return [.block(.paragraph, attrs: attributes(style), children: inlines(in: element, baseDirectory: baseDirectory))]

        default:
            var base = ComputedStyle()
            if classes.contains("poem") || classes.contains("stanza") { base.marginLeading = 1.5 }
            let children = blocks(in: element, baseDirectory: baseDirectory, depth: depth + 1)
            guard !children.isEmpty else { return [] }
            if id != nil || base.marginLeading != 0 {
                return [.block(.section(id: id), attrs: attributes(base), children: children)]
            }
            return children
        }
    }

    private static func inlines(in element: MarkupElement, baseDirectory: String) -> [DocumentNode] {
        element.children.flatMap { content -> [DocumentNode] in
            switch content {
            case .text(let string): return string.isEmpty ? [] : [.text(string)]
            case .element(let child): return inline(child, baseDirectory: baseDirectory)
            }
        }
    }

    private static func inline(_ element: MarkupElement, baseDirectory: String) -> [DocumentNode] {
        switch element.name {
        case "em", "i", "cite", "dfn": return [.inline(.emphasis, children: inlines(in: element, baseDirectory: baseDirectory))]
        case "strong", "b": return [.inline(.strong, children: inlines(in: element, baseDirectory: baseDirectory))]
        case "s", "del", "strike": return [.inline(.strikethrough, children: inlines(in: element, baseDirectory: baseDirectory))]
        case "code", "kbd", "samp", "tt": return [.inline(.code, children: inlines(in: element, baseDirectory: baseDirectory))]
        case "sub": return [.inline(.subscriptText, children: inlines(in: element, baseDirectory: baseDirectory))]
        case "sup": return [.inline(.superscriptText, children: inlines(in: element, baseDirectory: baseDirectory))]
        case "br": return [.text("\u{2028}")]
        case "img", "image":
            let href = element["src"] ?? element["href"] ?? ""
            guard !href.isEmpty else { return [] }
            return [.image(ResourceRef(EPUBPath.resolve(href, relativeTo: baseDirectory)), alt: element["alt"], intrinsicSize: nil)]
        case "svg":
            guard let image = element.firstDescendant(named: "image"), let href = image["href"] else { return [] }
            return [.image(ResourceRef(EPUBPath.resolve(href, relativeTo: baseDirectory)), alt: nil, intrinsicSize: nil)]
        case "a":
            let children = inlines(in: element, baseDirectory: baseDirectory)
            guard let href = element["href"], !href.isEmpty else { return children }
            if let url = URL(string: href), let scheme = url.scheme, scheme != "file" {
                return [.inline(.link(target: .external(url)), children: children)]
            }
            let anchor = href.hasPrefix("#")
                ? String(href.dropFirst())
                : EPUBPath.resolve(href, relativeTo: baseDirectory)
            return [.inline(.link(target: .internalAnchor(anchor)), children: children)]
        default:
            return inlines(in: element, baseDirectory: baseDirectory)
        }
    }
}

/// Подмножество CSS ограничено инлайновым `style` и таблицей по тегам.
/// Полный каскад из внешних таблиц — задача M1, здесь он сознательно не делается.
enum Styles {
    static func paragraph() -> ComputedStyle {
        var style = ComputedStyle()
        style.firstLineIndent = 1.2
        return style
    }

    static func heading(level: Int) -> ComputedStyle {
        var style = ComputedStyle()
        style.weight = .bold
        style.alignment = .center
        style.keepWithNext = true
        style.spaceBefore = level <= 2 ? 1.4 : 1.0
        style.spaceAfter = 0.7
        style.fontScale = [1.6, 1.45, 1.3, 1.2, 1.1, 1.05][max(0, min(5, level - 1))]
        return style
    }

    static func quote(isEpigraph: Bool) -> ComputedStyle {
        var style = ComputedStyle()
        style.italic = true
        style.marginLeading = isEpigraph ? 2.0 : 1.5
        style.marginTrailing = isEpigraph ? 0 : 1.5
        style.alignment = isEpigraph ? .trailing : .inherited
        style.spaceBefore = 0.7
        style.spaceAfter = 0.7
        return style
    }

    static func verse() -> ComputedStyle {
        var style = ComputedStyle()
        style.alignment = .leading
        style.marginLeading = 1.5
        return style
    }

    static func parse(_ declaration: String?) -> ComputedStyle? {
        guard let declaration, !declaration.isEmpty else { return nil }
        var style = ComputedStyle()
        var touched = false
        for chunk in declaration.split(separator: ";") {
            let parts = chunk.split(separator: ":", maxSplits: 1).map { $0.trimmed.lowercased() }
            guard parts.count == 2 else { continue }
            touched = true
            switch parts[0] {
            case "text-align":
                switch parts[1] {
                case "center": style.alignment = .center
                case "right", "end": style.alignment = .trailing
                case "left", "start": style.alignment = .leading
                case "justify": style.alignment = .justified
                default: break
                }
            case "font-style" where parts[1] == "italic" || parts[1] == "oblique":
                style.italic = true
            case "font-weight":
                if parts[1] == "bold" || (Int(parts[1]) ?? 0) >= 600 { style.weight = .bold }
            case "text-indent":
                style.firstLineIndent = length(parts[1])
            case "margin-left":
                style.marginLeading = length(parts[1]) ?? 0
            case "margin-right":
                style.marginTrailing = length(parts[1]) ?? 0
            case "margin-top":
                style.spaceBefore = length(parts[1]) ?? 0
            case "margin-bottom":
                style.spaceAfter = length(parts[1]) ?? 0
            default:
                touched = touched || false
            }
        }
        return touched ? style : nil
    }

    /// Инлайновый стиль перекрывает табличный только по тем полям, что реально заданы.
    static func merge(_ base: ComputedStyle, _ override: ComputedStyle?) -> ComputedStyle {
        guard let override else { return base }
        var result = base
        if override.alignment != .inherited { result.alignment = override.alignment }
        if override.italic { result.italic = true }
        if override.weight == .bold { result.weight = .bold }
        if let indent = override.firstLineIndent { result.firstLineIndent = indent }
        if override.marginLeading != 0 { result.marginLeading = override.marginLeading }
        if override.marginTrailing != 0 { result.marginTrailing = override.marginTrailing }
        if override.spaceBefore != 0 { result.spaceBefore = override.spaceBefore }
        if override.spaceAfter != 0 { result.spaceAfter = override.spaceAfter }
        return result
    }

    /// em, rem и проценты — в em; пиксели приводим к em грубо, по 16 px.
    private static func length(_ value: String) -> Double? {
        if value.hasSuffix("em") { return Double(value.dropLast(2).trimmed) }
        if value.hasSuffix("rem") { return Double(value.dropLast(3).trimmed) }
        if value.hasSuffix("px") { return Double(value.dropLast(2).trimmed).map { $0 / 16 } }
        if value.hasSuffix("%") { return Double(value.dropLast().trimmed).map { $0 / 100 } }
        return Double(value)
    }
}
