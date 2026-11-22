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
    /// Варианты, которым нужны соседи элемента, — считается один раз при разборе.
    private let siblingDependent: [Bool]

    public struct ParseError: Error, CustomStringConvertible {
        public let selector: String
        public let reason: String
        public var description: String { "CSS «\(selector)»: \(reason)" }
    }

    public init(_ source: String) throws {
        var parser = Parser(source: source)
        alternatives = try parser.parse()
        siblingDependent = alternatives.map(Self.needsSiblings)
    }

    // MARK: - Поиск

    /// Место элемента в дереве: соседи-элементы у родителя и номер среди них.
    struct Position {
        let element: MarkupElement
        let siblings: [MarkupElement]
        let index: Int
        /// Классы элемента, посчитанные заранее, — у цепочки предков книги (`Lineage`).
        var classes: [String]? = nil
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
        return matchesLeft(steps, step: steps.count - 1, path: path, depth: path.count - 1, position: position)
    }

    /// Остаток цепочки левее `step` для элемента `position` на глубине `depth`: предки —
    /// `path[..<depth]`. Путь не копируется — сверка идёт на каждом элементе главы.
    private static func matchesLeft(_ steps: [Step], step: Int, path: [Position], depth: Int, position: Position) -> Bool {
        guard step > 0 else { return true }
        let previous = steps[step - 1].compound
        switch steps[step].combinator {
        case .child:
            guard depth >= 1 else { return false }
            let parent = path[depth - 1]
            return matches(previous, parent) && matchesLeft(steps, step: step - 1, path: path, depth: depth - 1, position: parent)
        case .descendant:
            var level = depth - 1
            while level >= 0 {
                let ancestor = path[level]
                if matches(previous, ancestor), matchesLeft(steps, step: step - 1, path: path, depth: level, position: ancestor) { return true }
                level -= 1
            }
            return false
        case .adjacent, .sibling:
            // Сосед стоит на той же глубине: предки у него те же.
            let range = steps[step].combinator == .adjacent
                ? max(0, position.index - 1)..<position.index
                : 0..<position.index
            for index in range.reversed() {
                let sibling = Position(element: position.siblings[index], siblings: position.siblings, index: index)
                if matches(previous, sibling), matchesLeft(steps, step: step - 1, path: path, depth: depth, position: sibling) { return true }
            }
            return false
        }
    }

    static func matches(_ compound: Compound, _ position: Position) -> Bool {
        let element = position.element
        if let tag = compound.tag, element.name != tag, element.name.lowercased() != tag { return false }
        if let id = compound.id, element["id"] != id { return false }
        if !compound.classes.isEmpty {
            let classes = position.classes ?? element.classes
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

// MARK: - Таблицы стилей книги

/// CSS книги применяется по ходу разбора главы: предки элемента известны, соседи справа —
/// ещё нет. Поэтому варианты с соседями (`+`, `~`) и номером среди них (`:first-child`,
/// `:nth-child`) книгам не применяются — остальное проверяется по цепочке предков.
extension CSSSelector {
    /// Вариантов через запятую.
    public var alternativeCount: Int { alternatives.count }

    /// Специфичность варианта: `#id` — сотни, классы, атрибуты и псевдоклассы — десятки,
    /// теги — единицы, как в CSS.
    public func specificity(of alternative: Int) -> Int {
        alternatives[alternative].reduce(0) { total, step in
            let compound = step.compound
            return total + (compound.id == nil ? 0 : 100)
                + (compound.classes.count + compound.attributes.count + compound.pseudos.count) * 10
                + (compound.tag == nil ? 0 : 1)
        }
    }

    /// Нужны ли варианту соседи элемента.
    public func dependsOnSiblings(_ alternative: Int) -> Bool { siblingDependent[alternative] }

    private static func needsSiblings(_ steps: [Step]) -> Bool {
        func positional(_ pseudo: Pseudo) -> Bool {
            switch pseudo {
            case .firstChild, .lastChild, .nthChild: true
            case .not(let inner): inner.pseudos.contains(where: positional)
            case .contains: false
            }
        }
        return steps.contains { step in
            step.combinator == .adjacent || step.combinator == .sibling || step.compound.pseudos.contains(where: positional)
        }
    }

    /// Условия на сам элемент — для быстрого отсева: тег, `#id`, классы (в нижнем регистре).
    /// `simple` — других условий нет: ни предков, ни атрибутов, ни псевдоклассов.
    public func subject(of alternative: Int) -> (tag: String?, id: String?, classes: [String], simple: Bool) {
        let steps = alternatives[alternative]
        let compound = steps[steps.count - 1].compound
        let simple = steps.count == 1 && compound.attributes.isEmpty && compound.pseudos.isEmpty
        return (compound.tag, compound.id, compound.classes, simple)
    }

    /// Цепочка предков разбираемого элемента, от корня документа: ведётся по ходу разбора
    /// (`push` при входе в элемент, `pop` при выходе). Счётчики тегов, `id` и классов
    /// предков отсеивают правило, которому нужен предок, какого нет, — без обхода цепочки.
    public struct Lineage: Sendable {
        fileprivate var path: [Position] = []
        private var tags: [String: Int] = [:]
        private var ids: [String: Int] = [:]
        private var classes: [String: Int] = [:]

        public init() {}

        public init(_ ancestors: [MarkupElement]) {
            for ancestor in ancestors { push(ancestor) }
        }

        public var isEmpty: Bool { path.isEmpty }

        public mutating func push(_ element: MarkupElement) {
            let names = element.classes
            path.append(Position(element: element, siblings: [], index: 0, classes: names))
            tags[element.name, default: 0] += 1
            if let id = element["id"] { ids[id, default: 0] += 1 }
            for name in names { classes[name, default: 0] += 1 }
        }

        public mutating func pop() {
            guard let last = path.popLast() else { return }
            func decrement(_ counts: inout [String: Int], _ key: String) {
                if let count = counts[key] { counts[key] = count > 1 ? count - 1 : nil }
            }
            decrement(&tags, last.element.name)
            if let id = last.element["id"] { decrement(&ids, id) }
            for name in last.classes ?? [] { decrement(&classes, name) }
        }

        /// Есть ли среди предков всё, что вариант требует от них.
        func contains(_ requirements: Requirements) -> Bool {
            requirements.tags.allSatisfy { tags[$0] != nil } && requirements.ids.allSatisfy { ids[$0] != nil }
                && requirements.classes.allSatisfy { classes[$0] != nil }
        }
    }

    /// Что вариант требует от предков: теги, `id` и классы шагов левее самого элемента.
    public struct Requirements: Sendable, Hashable {
        var tags: [String] = []
        var ids: [String] = []
        var classes: [String] = []
    }

    public func ancestorRequirements(of alternative: Int) -> Requirements {
        var result = Requirements()
        for step in alternatives[alternative].dropLast() {
            if let tag = step.compound.tag { result.tags.append(tag) }
            if let id = step.compound.id { result.ids.append(id) }
            result.classes += step.compound.classes
        }
        return result
    }

    /// Подходит ли элемент под вариант при цепочке предков `lineage`. `classes` — его
    /// классы в нижнем регистре, если уже посчитаны. Варианты с соседями не подходят
    /// никогда: соседей в цепочке нет (см. `dependsOnSiblings`).
    public func matches(_ alternative: Int, element: MarkupElement, classes: [String]? = nil, lineage: Lineage,
                        requirements: Requirements? = nil) -> Bool {
        if let requirements, !lineage.contains(requirements) { return false }
        guard !dependsOnSiblings(alternative) else { return false }
        let steps = alternatives[alternative]
        let position = Position(element: element, siblings: [], index: 0, classes: classes)
        guard let last = steps.last, Self.matches(last.compound, position) else { return false }
        return Self.matchesLeft(steps, step: steps.count - 1, path: lineage.path, depth: lineage.path.count, position: position)
    }

    public func matches(_ alternative: Int, element: MarkupElement, ancestors: [MarkupElement]) -> Bool {
        matches(alternative, element: element, lineage: Lineage(ancestors))
    }
}
