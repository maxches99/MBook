import Foundation

/// CSS-селектор по разобранной странице — подмножество, которого хватает правилам
/// источников: теги, `#id`, `.class`, атрибуты (`[a]`, `=`, `~=`, `^=`, `$=`, `*=`, `|=`),
/// потомок и прямой потомок (` `, `>`), соседи (`+`, `~`), перечисление через запятую,
/// `:first-child`, `:last-child`, `:nth-child(n)`, `:not(…)` и `:contains(текст)`.
public struct CSSSelector: Sendable, Hashable {
    enum Combinator: Sendable, Hashable {
        case descendant, child, adjacent, sibling
    }

    enum AttributeOperator: String, Sendable, Hashable {
        case exists = "", equals = "=", word = "~=", prefix = "^=", suffix = "$=", contains = "*=", dash = "|="
    }

    struct Attribute: Sendable, Hashable {
        var name: String
        var op: AttributeOperator
        var value: String
    }

    indirect enum Pseudo: Sendable, Hashable {
        case firstChild, lastChild
        case nthChild(Int)
        case not(Compound)
        case contains(String)
    }

    struct Compound: Sendable, Hashable {
        var tag: String?
        var id: String?
        var classes: [String] = []
        var attributes: [Attribute] = []
        var pseudos: [Pseudo] = []
    }

    /// Шаг цепочки: условие на элемент и связь с предыдущим (левым) шагом.
    struct Step: Sendable, Hashable {
        var combinator: Combinator
        var compound: Compound
    }

    /// Варианты через запятую, каждый — цепочка шагов слева направо.
    let alternatives: [[Step]]

    public struct ParseError: Error, CustomStringConvertible {
        public let selector: String
        public let reason: String
        public var description: String { "CSS «\(selector)»: \(reason)" }
    }

    public init(_ source: String) throws {
        var parser = Parser(source: source)
        alternatives = try parser.parse()
    }

    // MARK: - Поиск

    /// Место элемента в дереве: соседи-элементы у родителя и номер среди них.
    struct Position {
        let element: MarkupElement
        let siblings: [MarkupElement]
        let index: Int
    }

    /// Все подходящие потомки `root` в порядке документа, без повторов.
    public func select(in root: MarkupElement) -> [MarkupElement] {
        var result: [MarkupElement] = []
        var path: [Position] = []
        walk(root, path: &path, into: &result, firstOnly: false)
        return result
    }

    public func first(in root: MarkupElement) -> MarkupElement? {
        var result: [MarkupElement] = []
        var path: [Position] = []
        walk(root, path: &path, into: &result, firstOnly: true)
        return result.first
    }

    private func walk(_ element: MarkupElement, path: inout [Position], into result: inout [MarkupElement], firstOnly: Bool) {
        let children = element.elements
        for (index, child) in children.enumerated() {
            if firstOnly, !result.isEmpty { return }
            path.append(Position(element: child, siblings: children, index: index))
            if alternatives.contains(where: { Self.matches($0, path: path) }) { result.append(child) }
            walk(child, path: &path, into: &result, firstOnly: firstOnly)
            path.removeLast()
        }
    }

    /// Цепочка сверяется справа налево: последний шаг — сам элемент, дальше
    /// предки или соседи слева. Путь — от верхнего потомка корня до элемента.
    static func matches(_ steps: [Step], path: [Position]) -> Bool {
        guard let last = steps.last, let position = path.last, matches(last.compound, position) else { return false }
        return matchesLeft(steps, step: steps.count - 1, path: path, position: position)
    }

    /// Остаток цепочки левее `step` для элемента `position` на глубине `path.count - 1`.
    private static func matchesLeft(_ steps: [Step], step: Int, path: [Position], position: Position) -> Bool {
        guard step > 0 else { return true }
        let previous = steps[step - 1].compound
        switch steps[step].combinator {
        case .child:
            guard path.count >= 2 else { return false }
            let parentPath = Array(path.dropLast())
            let parent = parentPath[parentPath.count - 1]
            return matches(previous, parent) && matchesLeft(steps, step: step - 1, path: parentPath, position: parent)
        case .descendant:
            var ancestors = Array(path.dropLast())
            while let ancestor = ancestors.last {
                if matches(previous, ancestor), matchesLeft(steps, step: step - 1, path: ancestors, position: ancestor) { return true }
                ancestors.removeLast()
            }
            return false
        case .adjacent, .sibling:
            let range = steps[step].combinator == .adjacent
                ? max(0, position.index - 1)..<position.index
                : 0..<position.index
            for index in range.reversed() {
                let sibling = Position(element: position.siblings[index], siblings: position.siblings, index: index)
                var siblingPath = Array(path.dropLast())
                siblingPath.append(sibling)
                if matches(previous, sibling), matchesLeft(steps, step: step - 1, path: siblingPath, position: sibling) { return true }
            }
            return false
        }
    }

    static func matches(_ compound: Compound, _ position: Position) -> Bool {
        let element = position.element
        if let tag = compound.tag, element.name.lowercased() != tag { return false }
        if let id = compound.id, element["id"] != id { return false }
        if !compound.classes.isEmpty {
            let classes = element.classes
            guard compound.classes.allSatisfy(classes.contains) else { return false }
        }
        for attribute in compound.attributes {
            guard let value = element[attribute.name] else { return false }
            let expected = attribute.value
            switch attribute.op {
            case .exists: break
            case .equals: if value != expected { return false }
            case .word: if !value.split(whereSeparator: \.isWhitespace).contains(Substring(expected)) { return false }
            case .prefix: if expected.isEmpty || !value.hasPrefix(expected) { return false }
            case .suffix: if expected.isEmpty || !value.hasSuffix(expected) { return false }
            case .contains: if expected.isEmpty || !value.contains(expected) { return false }
            case .dash: if value != expected && !value.hasPrefix(expected + "-") { return false }
            }
        }
        for pseudo in compound.pseudos {
            switch pseudo {
            case .firstChild: if position.index != 0 { return false }
            case .lastChild: if position.index != position.siblings.count - 1 { return false }
            case .nthChild(let n): if position.index + 1 != n { return false }
            case .not(let inner): if matches(inner, position) { return false }
            case .contains(let text): if !element.text.localizedCaseInsensitiveContains(text) { return false }
            }
        }
        return true
    }

    // MARK: - Разбор

    struct Parser {
        let source: String
        var characters: [Character]
        var index = 0

        init(source: String) {
            self.source = source
            characters = Array(source)
        }

        func fail(_ reason: String) -> ParseError { ParseError(selector: source, reason: reason) }

        var current: Character? { index < characters.count ? characters[index] : nil }

        mutating func skipSpaces() -> Bool {
            var skipped = false
            while let character = current, character.isWhitespace { index += 1; skipped = true }
            return skipped
        }

        mutating func parse() throws -> [[Step]] {
            var alternatives: [[Step]] = []
            repeat {
                _ = skipSpaces()
                alternatives.append(try chain())
                _ = skipSpaces()
            } while consume(",")
            guard current == nil else { throw fail("лишний символ «\(current!)»") }
            return alternatives
        }

        mutating func consume(_ character: Character) -> Bool {
            guard current == character else { return false }
            index += 1
            return true
        }

        mutating func chain() throws -> [Step] {
            var steps = [Step(combinator: .descendant, compound: try compound())]
            while true {
                let spaced = skipSpaces()
                guard let character = current, character != "," , character != ")" else { break }
                let combinator: Combinator
                switch character {
                case ">": index += 1; combinator = .child
                case "+": index += 1; combinator = .adjacent
                case "~": index += 1; combinator = .sibling
                default:
                    guard spaced else { throw fail("ожидался пробел или комбинатор перед «\(character)»") }
                    combinator = .descendant
                }
                _ = skipSpaces()
                steps.append(Step(combinator: combinator, compound: try compound()))
            }
            return steps
        }

        static func isNameCharacter(_ character: Character) -> Bool {
            character.isLetter || character.isNumber || character == "-" || character == "_"
        }

        mutating func name() -> String {
            var result = ""
            while let character = current {
                if character == "\\", index + 1 < characters.count {
                    result.append(characters[index + 1]); index += 2; continue
                }
                guard Self.isNameCharacter(character) else { break }
                result.append(character); index += 1
            }
            return result
        }

        mutating func compound() throws -> Compound {
            var compound = Compound()
            var empty = true
            if consume("*") {
                empty = false
            } else if let character = current, Self.isNameCharacter(character) {
                compound.tag = name().lowercased()
                empty = false
            }
            while let character = current {
                switch character {
                case "#":
                    index += 1
                    let id = name()
                    guard !id.isEmpty else { throw fail("пустой #id") }
                    compound.id = id
                case ".":
                    index += 1
                    let name = name()
                    guard !name.isEmpty else { throw fail("пустой .class") }
                    compound.classes.append(name.lowercased())
                case "[":
                    index += 1
                    compound.attributes.append(try attribute())
                case ":":
                    index += 1
                    compound.pseudos.append(try pseudo())
                default:
                    guard !empty else { throw fail("ожидался селектор") }
                    return compound
                }
                empty = false
            }
            guard !empty else { throw fail("ожидался селектор") }
            return compound
        }

        mutating func attribute() throws -> Attribute {
            _ = skipSpaces()
            let attributeName = name().lowercased()
            guard !attributeName.isEmpty else { throw fail("пустое имя атрибута") }
            _ = skipSpaces()
            var op = AttributeOperator.exists
            if let character = current, "~^$*|".contains(character), index + 1 < characters.count, characters[index + 1] == "=" {
                op = AttributeOperator(rawValue: String([character, "="]))!
                index += 2
            } else if consume("=") {
                op = .equals
            }
            var value = ""
            if op != .exists {
                _ = skipSpaces()
                value = try quotedOrBare(until: "]")
                _ = skipSpaces()
            }
            guard consume("]") else { throw fail("нет «]»") }
            return Attribute(name: attributeName, op: op, value: value)
        }

        mutating func quotedOrBare(until terminator: Character) throws -> String {
            if let quote = current, quote == "\"" || quote == "'" {
                index += 1
                var value = ""
                while let character = current, character != quote {
                    if character == "\\", index + 1 < characters.count { value.append(characters[index + 1]); index += 2; continue }
                    value.append(character); index += 1
                }
                guard consume(quote) else { throw fail("незакрытая кавычка") }
                return value
            }
            var value = ""
            while let character = current, character != terminator, !character.isWhitespace {
                value.append(character); index += 1
            }
            return value
        }

        mutating func pseudo() throws -> Pseudo {
            let pseudoName = name().lowercased()
            switch pseudoName {
            case "first-child": return .firstChild
            case "last-child": return .lastChild
            case "nth-child":
                guard consume("(") else { throw fail("нет «(» у :nth-child") }
                _ = skipSpaces()
                let number = name()
                _ = skipSpaces()
                guard let n = Int(number), n > 0, consume(")") else { throw fail(":nth-child понимает только число") }
                return .nthChild(n)
            case "not":
                guard consume("(") else { throw fail("нет «(» у :not") }
                _ = skipSpaces()
                let inner = try compound()
                _ = skipSpaces()
                guard consume(")") else { throw fail("нет «)» у :not") }
                return .not(inner)
            case "contains":
                guard consume("(") else { throw fail("нет «(» у :contains") }
                _ = skipSpaces()
                let text = try quotedOrBare(until: ")")
                _ = skipSpaces()
                guard consume(")") else { throw fail("нет «)» у :contains") }
                return .contains(text)
            default:
                throw fail("незнакомый псевдокласс :\(pseudoName)")
            }
        }
    }
}

extension MarkupElement {
    /// Элементы по CSS-селектору; при ошибке в селекторе — пусто.
    public func select(_ selector: String) -> [MarkupElement] {
        (try? CSSSelector(selector))?.select(in: self) ?? []
    }

    public func selectFirst(_ selector: String) -> MarkupElement? {
        (try? CSSSelector(selector))?.first(in: self)
    }

    /// Разметка элемента обратно в HTML — чтобы регулярные выражения правил
    /// работали и внутри найденного блока.
    public var outerHTML: String {
        var result = ""
        Self.write(self, into: &result)
        return result
    }

    private static func write(_ element: MarkupElement, into result: inout String) {
        let isDocument = element.name.hasPrefix("#")
        if !isDocument {
            result += "<" + element.name
            for (name, value) in element.attributes.sorted(by: { $0.key < $1.key }) {
                result += " \(name)=\"\(escape(value, quotes: true))\""
            }
            result += ">"
        }
        for child in element.children {
            switch child {
            case .text(let text): result += escape(text, quotes: false)
            case .element(let inner): write(inner, into: &result)
            }
        }
        if !isDocument, !XMLReader.voidElements.contains(element.name) {
            result += "</\(element.name)>"
        }
    }

    private static func escape(_ text: String, quotes: Bool) -> String {
        var result = text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
        if quotes { result = result.replacingOccurrences(of: "\"", with: "&quot;") }
        return result
    }
}
