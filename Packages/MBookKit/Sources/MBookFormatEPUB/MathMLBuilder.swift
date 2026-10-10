import Foundation
import MBookDomain
import MBookXML

/// `<math>` → `MathFormula` (ADR-073). Префикс `m:` уже снят разбором XML.
/// Сохраняется поддерево презентационной разметки; аннотации (`annotation`,
/// `annotation-xml`) в дерево не идут — из них берётся только TeX.
enum MathMLBuilder {
    /// Атрибуты, которые читает вёрстка; остальные (id, class, xmlns) — шум в снапшотах.
    static let keptAttributes: Set<String> = [
        "mathvariant", "displaystyle", "scriptlevel", "linethickness", "open", "close", "separators",
        "stretchy", "fence", "largeop", "movablelimits", "accent", "accentunder", "form", "lspace", "rspace",
        "width", "height", "depth", "columnalign", "notation", "lquote", "rquote", "mathsize", "selection",
    ]

    /// Глубже — не формула, а мусор или атака на стек: остаток становится текстом.
    static let maxDepth = 40

    static func formula(_ element: MarkupElement) -> MathFormula? {
        let display = element["display"]?.lowercased() == "block" || element["mode"]?.lowercased() == "display"
        var root = node(element, depth: 0)
        root.name = "math"
        let source = texSource(in: element) ?? element["alttext"].map(MathNode.collapse)
        let hasContent = !root.linearText.trimmingCharacters(in: .whitespaces).isEmpty
        guard hasContent || source?.isEmpty == false else { return nil }
        return MathFormula(root: root, display: display, source: source?.isEmpty == false ? source : nil)
    }

    /// TeX из `<annotation encoding="application/x-tex">` (бывает и `TeX`, `LaTeX`).
    private static func texSource(in element: MarkupElement) -> String? {
        for annotation in element.descendants(named: "annotation") {
            let encoding = (annotation["encoding"] ?? "").lowercased()
            guard encoding.contains("tex") else { continue }
            let text = MathNode.collapse(annotation.text.replacingOccurrences(of: "\n", with: " "))
            if !text.isEmpty { return text }
        }
        return nil
    }

    private static func node(_ element: MarkupElement, depth: Int) -> MathNode {
        var attributes: [String: String] = [:]
        for (key, value) in element.attributes where keptAttributes.contains(key) {
            attributes[key] = value.trimmingCharacters(in: .whitespaces)
        }
        if MathNode.tokenNames.contains(element.name) {
            return MathNode(name: element.name, attributes: attributes, text: MathNode.collapse(element.text))
        }
        // Слишком глубоко — содержимое одной строкой, без структуры.
        guard depth < maxDepth else {
            return MathNode(name: "mtext", text: MathNode.collapse(element.text))
        }
        var children: [MathNode] = []
        for content in element.children {
            switch content {
            case .text(let string):
                // Текст прямо в `mrow` — ошибка разметки, но терять его нельзя.
                let text = MathNode.collapse(string)
                if !text.isEmpty { children.append(MathNode(name: "mtext", text: text)) }
            case .element(let child) where child.name == "annotation" || child.name == "annotation-xml":
                continue
            case .element(let child) where child.name == "semantics":
                // Первое — презентационная разметка, остальное — аннотации.
                if let presentation = child.elements.first(where: { $0.name != "annotation" && $0.name != "annotation-xml" }) {
                    children.append(node(presentation, depth: depth + 1))
                }
            case .element(let child):
                children.append(node(child, depth: depth + 1))
            }
        }
        return MathNode(name: element.name, attributes: attributes, children: children)
    }
}
