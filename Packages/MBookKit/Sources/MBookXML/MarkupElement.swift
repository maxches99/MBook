import Foundation

/// Узел разобранного XML/XHTML. Имя тега приводится к нижнему регистру без префикса
/// пространства имён: для наших форматов префиксы не несут смысла, а книги в дикой
/// природе ставят их как попало.
public struct MarkupElement: Sendable {
    public var name: String
    public var attributes: [String: String]
    public var children: [MarkupContent]

    public init(name: String, attributes: [String: String] = [:], children: [MarkupContent] = []) {
        self.name = name
        self.attributes = attributes
        self.children = children
    }

    public subscript(attribute: String) -> String? { attributes[attribute] }

    public var elements: [MarkupElement] {
        children.compactMap { if case .element(let element) = $0 { element } else { nil } }
    }

    public func children(named name: String) -> [MarkupElement] {
        elements.filter { $0.name == name }
    }

    public func firstChild(named name: String) -> MarkupElement? {
        elements.first { $0.name == name }
    }

    /// Первый потомок с таким именем на любой глубине.
    public func firstDescendant(named name: String) -> MarkupElement? {
        for element in elements {
            if element.name == name { return element }
            if let found = element.firstDescendant(named: name) { return found }
        }
        return nil
    }

    public func descendants(named name: String) -> [MarkupElement] {
        var result: [MarkupElement] = []
        for element in elements {
            if element.name == name { result.append(element) }
            result.append(contentsOf: element.descendants(named: name))
        }
        return result
    }

    /// Цепочка от прямого потомка до элемента с данным `id` включительно.
    public func path(toElementWithID id: String) -> [MarkupElement]? {
        for element in elements {
            if element["id"] == id { return [element] }
            if let tail = element.path(toElementWithID: id) { return [element] + tail }
        }
        return nil
    }

    public var text: String {
        children.map { content in
            switch content {
            case .text(let string): string
            case .element(let element): element.text
            }
        }.joined()
    }
}

public enum MarkupContent: Sendable {
    case element(MarkupElement)
    case text(String)
}
