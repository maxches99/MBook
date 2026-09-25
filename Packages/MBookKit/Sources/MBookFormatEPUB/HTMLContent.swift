import Foundation
import MBookDomain
import MBookXML

/// Разбор HTML вне EPUB — для одиночных HTML-файлов, Markdown и MOBI: тот же
/// терпимый разбор и те же правила, что у глав EPUB.
public enum HTMLContent {
    public struct Chapter: Sendable {
        public let title: String?
        public let node: DocumentNode
    }

    /// Страница HTML → главы. Режем по разрывам страниц (`mbp:pagebreak` в MOBI)
    /// и по заголовкам из `splitHeadings` у прямых детей body; без них — одна глава.
    public static func chapters(
        fromHTML html: String, path: String = "index.html", splitHeadings: [String] = ["h1", "h2", "h3"]
    ) -> [Chapter] {
        let root = XMLReader.parse(html)
        let body = root.firstDescendant(named: "body") ?? root
        var groups: [[MarkupContent]] = [[]]
        var titles: [String?] = [nil]
        // Заголовки режут, только если это прямые дети body (или одного обёрточного div).
        let container = body.elements.count == 1 && ["div", "section", "article"].contains(body.elements[0].name)
            && body.children.allSatisfy({ if case .element = $0 { true } else if case .text(let t) = $0 { TextNormalizer.isBlank(t) } else { true } })
            ? body.elements[0] : body
        // Режем по старшему уровню, который встречается хотя бы дважды: один
        // «#» — это название книги, а главы — «##».
        let headingLevel = splitHeadings.first { level in container.elements.filter { $0.name == level }.count >= 2 }
        for content in container.children {
            if case .element(let element) = content {
                if element.name == "pagebreak" {
                    if !groups[groups.count - 1].isEmpty { groups.append([]); titles.append(nil) }
                    continue
                }
                if element.name == headingLevel, !groups[groups.count - 1].isEmpty {
                    groups.append([])
                    titles.append(nil)
                }
                if element.name == headingLevel || (titles[titles.count - 1] == nil && element.name.first == "h" && element.name.count == 2) {
                    let text = element.text.trimmed
                    if !text.isEmpty, titles[titles.count - 1] == nil { titles[titles.count - 1] = text }
                }
            }
            groups[groups.count - 1].append(content)
        }
        return zip(groups, titles).compactMap { group, title in
            let element = MarkupElement(name: "body", children: group)
            guard !TextNormalizer.isBlank(element.text) || !element.descendants(named: "img").isEmpty else { return nil }
            return Chapter(title: title, node: XHTMLNodeBuilder.build(element, filePath: path))
        }
    }

    /// Заголовок страницы из `<title>`.
    public static func title(ofHTML html: String) -> String? {
        XMLReader.parse(html).firstDescendant(named: "title")?.text.trimmed.nilIfEmpty
    }
}

extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
