import Foundation
import MBookDomain
import MBookXML

/// FB2 → `DocumentNode`. Стилей в формате нет, поэтому `ComputedStyle` заполняется
/// из фиксированной таблицы соответствий (ARCHITECTURE §2).
enum FB2NodeBuilder {
    static func build(_ element: MarkupElement, depth: Int) -> DocumentNode {
        .block(.section(id: element["id"]), attrs: NodeAttributes(id: element["id"]), children: blocks(in: element, depth: depth))
    }

    static func sectionTitle(_ section: MarkupElement) -> String? {
        let title = section.firstChild(named: "title")?.text.trimmed
        if let title, !title.isEmpty { return TextNormalizer.normalize(title) }
        let firstParagraph = section.firstDescendant(named: "p")?.text.trimmed ?? ""
        guard !firstParagraph.isEmpty else { return nil }
        // Первый абзац вместо заголовка — обрезаем по слову, с многоточием.
        let text = TextNormalizer.normalize(firstParagraph)
        guard text.count > 60 else { return text }
        let cut = text.prefix(60)
        let word = cut.lastIndex(of: " ").map { cut[..<$0] } ?? cut
        return word.trimmingCharacters(in: .punctuationCharacters.union(.whitespaces)) + "…"
    }

    private static func blocks(in element: MarkupElement, depth: Int) -> [DocumentNode] {
        element.elements.flatMap { block($0, depth: depth) }
    }

    private static func block(_ element: MarkupElement, depth: Int) -> [DocumentNode] {
        let id = element["id"]
        switch element.name {
        case "section":
            return [.block(.section(id: id), attrs: NodeAttributes(id: id), children: blocks(in: element, depth: depth + 1))]

        case "title":
            // <title> — контейнер абзацев, каждый становится строкой заголовка.
            var style = ComputedStyle()
            style.alignment = .center
            style.weight = .bold
            style.keepWithNext = true
            style.spaceBefore = depth == 0 ? 0 : 1.2
            style.spaceAfter = 0.8
            style.fontScale = depth == 0 ? 1.5 : 1.25
            let level = min(6, depth + 1)
            return element.children(named: "p").map { paragraph in
                .block(.heading(level: level), attrs: NodeAttributes(id: paragraph["id"] ?? id, style: style),
                       children: inlines(in: paragraph))
            }

        case "subtitle":
            var style = ComputedStyle()
            style.alignment = .center
            style.weight = .bold
            style.keepWithNext = true
            style.spaceBefore = 1.0
            style.spaceAfter = 0.5
            return [.block(.heading(level: min(6, depth + 2)), attrs: NodeAttributes(id: id, style: style),
                           children: inlines(in: element))]

        case "p":
            var style = ComputedStyle()
            style.firstLineIndent = 1.2
            return [.block(.paragraph, attrs: NodeAttributes(id: id, style: style), children: inlines(in: element))]

        case "empty-line":
            return [.rule]

        case "epigraph":
            var style = ComputedStyle()
            style.italic = true
            style.marginLeading = 2.0
            style.alignment = .trailing
            style.spaceBefore = 0.8
            style.spaceAfter = 0.8
            return [.block(.epigraph, attrs: NodeAttributes(id: id, style: style), children: blocks(in: element, depth: depth))]

        case "cite":
            var style = ComputedStyle()
            style.italic = true
            style.marginLeading = 1.5
            style.marginTrailing = 1.5
            style.spaceBefore = 0.6
            style.spaceAfter = 0.6
            return [.block(.blockquote, attrs: NodeAttributes(id: id, style: style), children: blocks(in: element, depth: depth))]

        case "poem":
            var style = ComputedStyle()
            style.spaceBefore = 0.8
            style.spaceAfter = 0.8
            style.marginLeading = 1.5
            return [.block(.poem, attrs: NodeAttributes(id: id, style: style), children: blocks(in: element, depth: depth))]

        case "stanza":
            // Промежуток между строфами вешаем на последнюю строку строфы:
            // отступы контейнеров вёрстка не видит, она работает по абзацам.
            var lines = blocks(in: element, depth: depth)
            if case .block(.verse, var attrs, let children)? = lines.last {
                attrs.style.spaceAfter = 0.9
                lines[lines.count - 1] = .block(.verse, attrs: attrs, children: children)
            }
            return lines

        case "v":
            var style = ComputedStyle()
            style.alignment = .leading
            // Висячий отступ: продолжение длинной строки видно как продолжение.
            style.firstLineIndent = -1.2
            return [.block(.verse, attrs: NodeAttributes(id: id, style: style), children: inlines(in: element))]

        case "image":
            return [imageNode(element)]

        case "table":
            let rows: [DocumentNode] = element.children(named: "tr").compactMap { row in
                let cells = row.elements.filter { $0.name == "td" || $0.name == "th" }.map { cell in
                    DocumentNode.block(.tableCell(header: cell.name == "th"), attrs: NodeAttributes(id: cell["id"]),
                                       children: inlines(in: cell))
                }
                return cells.isEmpty ? nil : .block(.tableRow, attrs: NodeAttributes(id: row["id"]), children: cells)
            }
            return rows.isEmpty ? [] : [.block(.table, attrs: NodeAttributes(id: id), children: rows)]

        case "text-author":
            var style = ComputedStyle()
            style.italic = true
            style.alignment = .trailing
            style.spaceAfter = 0.6
            return [.block(.paragraph, attrs: NodeAttributes(id: id, style: style), children: inlines(in: element))]

        case "annotation", "epigraph-author":
            return blocks(in: element, depth: depth)

        default:
            let children = blocks(in: element, depth: depth)
            if children.isEmpty {
                let text = element.text
                guard !TextNormalizer.isBlank(text) else { return [] }
                return [.block(.paragraph, attrs: NodeAttributes(id: id), children: [.text(text)])]
            }
            return children
        }
    }

    private static func inlines(in element: MarkupElement) -> [DocumentNode] {
        element.children.flatMap { content -> [DocumentNode] in
            switch content {
            case .text(let string):
                return string.isEmpty ? [] : [.text(string)]
            case .element(let child):
                return inline(child)
            }
        }
    }

    private static func inline(_ element: MarkupElement) -> [DocumentNode] {
        switch element.name {
        case "strong": return [.inline(.strong, children: inlines(in: element))]
        case "emphasis": return [.inline(.emphasis, children: inlines(in: element))]
        case "strikethrough": return [.inline(.strikethrough, children: inlines(in: element))]
        case "code": return [.inline(.code, children: inlines(in: element))]
        case "sub": return [.inline(.subscriptText, children: inlines(in: element))]
        case "sup": return [.inline(.superscriptText, children: inlines(in: element))]
        case "image": return [imageNode(element)]
        case "a":
            let href = element["href"] ?? ""
            let anchor = href.hasPrefix("#") ? String(href.dropFirst()) : href
            if (element["type"] ?? "") == "note" {
                return [.inline(.footnote(id: anchor), children: inlines(in: element))]
            }
            if let url = URL(string: href), url.scheme != nil {
                return [.inline(.link(target: .external(url)), children: inlines(in: element))]
            }
            return [.inline(.link(target: .internalAnchor(anchor)), children: inlines(in: element))]
        case "style", "emphasis-alt":
            return inlines(in: element)
        default:
            return inlines(in: element)
        }
    }

    private static func imageNode(_ element: MarkupElement) -> DocumentNode {
        let href = element["href"] ?? element["src"] ?? ""
        let identifier = href.hasPrefix("#") ? String(href.dropFirst()) : href
        return .image(ResourceRef(identifier), alt: element["alt"], intrinsicSize: nil)
    }
}
