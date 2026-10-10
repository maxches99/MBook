import Foundation

/// Формула MathML (ADR-073): поддерево разметки как есть плюс текст, которым она
/// живёт в строке главы, — для поиска, копирования, чтения вслух и выделения.
public struct MathFormula: Sendable, Equatable {
    /// Корень — сам `<math>` (вёрстка разбирает его как `mrow`).
    public var root: MathNode
    /// `display="block"`: отдельным абзацем по центру; иначе — в строке.
    public var display: Bool
    /// Исходник TeX из `<annotation encoding="application/x-tex">` или `alttext`.
    public var source: String?

    public init(root: MathNode, display: Bool, source: String? = nil) {
        self.root = root
        self.display = display
        self.source = source
    }

    /// Текст формулы для читателя: TeX или подпись книги, иначе линейная запись.
    public var text: String {
        if let source, !source.isEmpty { return source }
        return root.linearText
    }
}

/// Элемент MathML. Имя — без префикса пространства имён, в нижнем регистре
/// (`m:mfrac` → `mfrac`); атрибуты — только нужные вёрстке; у листьев
/// (`mi`, `mn`, `mo`, `mtext`, `ms`) — текст с уже схлопнутыми пробелами.
/// Незнакомый элемент не теряется: вёрстка покажет линейную запись его содержимого.
public struct MathNode: Sendable, Equatable {
    public var name: String
    public var attributes: [String: String]
    public var children: [MathNode]
    public var text: String

    public init(name: String, attributes: [String: String] = [:], children: [MathNode] = [], text: String = "") {
        self.name = name
        self.attributes = attributes
        self.children = children
        self.text = text
    }

    public subscript(attribute: String) -> String? { attributes[attribute] }

    /// Листья с текстом.
    public static let tokenNames: Set<String> = ["mi", "mn", "mo", "mtext", "ms"]

    public var isToken: Bool { Self.tokenNames.contains(name) }
}

// MARK: - Линейная запись

extension MathNode {
    /// Запись формулы одной строкой: `(a+b)/2`, `x^2`, `√(x+1)`, `∑_(i=1)^n`.
    /// Её видит поиск и слышит чтение вслух, если книга не дала TeX.
    public var linearText: String {
        Self.collapse(linear)
    }

    /// Отношения — с пробелами по краям: `a = b` читается лучше, чем `a=b`.
    public static let spacedOperators: Set<String> = [
        "=", "<", ">", "≤", "≥", "≠", "≈", "≡", "→", "←", "↔", "⇒", "⇐", "⇔", "∈", "∉", "⊂", "⊃", "⊆", "⊇",
        "∼", "≅", "∝", "≪", "≫", ":=", "⟶", "↦",
    ]

    private var linear: String {
        switch name {
        case "mi", "mn", "mtext":
            return text
        case "mo":
            let symbol = text == "-" ? "−" : text
            return Self.spacedOperators.contains(symbol) ? " \(symbol) " : symbol
        case "ms":
            return (self["lquote"] ?? "\"") + text + (self["rquote"] ?? "\"")
        case "mspace":
            return " "
        case "mphantom", "none", "mprescripts", "annotation", "annotation-xml":
            return ""
        case "msup":
            return script(0) + "^" + Self.group(script(1))
        case "msub":
            return script(0) + "_" + Self.group(script(1))
        case "msubsup":
            return script(0) + "_" + Self.group(script(1)) + "^" + Self.group(script(2))
        case "mover":
            return script(0) + "^" + Self.group(script(1))
        case "munder":
            return script(0) + "_" + Self.group(script(1))
        case "munderover":
            return script(0) + "_" + Self.group(script(1)) + "^" + Self.group(script(2))
        case "mfrac" where children.count == 2:
            return Self.group(script(0)) + "/" + Self.group(script(1))
        case "msqrt":
            return "√" + Self.group(Self.collapse(children.map(\.linear).joined()), always: children.count > 1)
        case "mroot" where children.count == 2:
            let index = Self.collapse(script(1))
            let radicand = Self.group(script(0))
            switch index {
            case "3": return "∛" + radicand
            case "4": return "∜" + radicand
            default: return "√[\(index)]" + radicand
            }
        case "mfenced":
            let open = self["open"] ?? "("
            let close = self["close"] ?? ")"
            let separators = Array((self["separators"] ?? ",").filter { !$0.isWhitespace })
            var result = open
            for (index, child) in children.enumerated() {
                if index > 0, !separators.isEmpty {
                    result += String(separators[min(index - 1, separators.count - 1)]) + " "
                }
                result += child.linear
            }
            return result + close
        case "mtable":
            let rows = children.map { row -> String in
                let cells = row.name == "mtr" || row.name == "mlabeledtr"
                    ? (row.name == "mlabeledtr" ? Array(row.children.dropFirst()) : row.children)
                    : [row]
                return cells.map { Self.collapse($0.linear) }.joined(separator: ", ")
            }
            return "[" + rows.joined(separator: "; ") + "]"
        case "semantics", "maction":
            return children.first?.linear ?? ""
        default:
            return children.map(\.linear).joined()
        }
    }

    private func script(_ index: Int) -> String {
        index < children.count ? Self.collapse(children[index].linear) : ""
    }

    /// Составное — в скобки: `(a+b)/2`, а не `a+b/2`.
    private static func group(_ text: String, always: Bool = false) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return "()" }
        if !always, trimmed.count == 1 || trimmed.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "." || $0 == "," }) {
            return trimmed
        }
        if !always, isWrapped(trimmed) { return trimmed }
        return "(" + trimmed + ")"
    }

    /// Уже целиком в скобках: `(a+b)`, но не `(a)+(b)`.
    private static func isWrapped(_ text: String) -> Bool {
        guard text.hasPrefix("("), text.hasSuffix(")") else { return false }
        var depth = 0
        for (offset, character) in text.enumerated() {
            if character == "(" { depth += 1 }
            if character == ")" { depth -= 1 }
            if depth == 0, offset < text.count - 1 { return false }
        }
        return depth == 0
    }

    /// Пробелы схлопнуты, по краям — нет.
    public static func collapse(_ text: String) -> String {
        text.split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\t" }).joined(separator: " ")
    }
}
