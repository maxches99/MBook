import Foundation
import MBookDomain
import MBookXML

/// Мини-CSS книги (FORMATS §1.4, ADR-024): простые селекторы `тег`, `.класс`,
/// `тег.класс`, `.а.б` — ими размечают конвертеры (royallib, Calibre, fb2→epub):
/// `div.title4` — заголовок, `div.epigraph` — эпиграф, `span.italic` — курсив.
/// Потомки, соседи, псевдоклассы и `@media` пропускаются: на книгах они почти не
/// встречаются, а ошибиться с ними легко. Правила применяются между стилем по тегу
/// и инлайновым `style` — по специфичности, при равной — по порядку.
struct StyleSheet: Sendable {
    struct Rule: Sendable {
        let tag: String?
        let classes: [String]
        let specificity: Int
        let order: Int
        let style: ComputedStyle?
        let hidden: Bool
    }

    private(set) var rules: [Rule] = []

    static let empty = StyleSheet()

    init() {}

    init(css: String) {
        rules = Self.parse(css, startingOrder: 0)
    }

    /// Несколько таблиц подряд: порядок правил сохраняется сквозной.
    init(combining sheets: [StyleSheet]) {
        var order = 0
        for sheet in sheets {
            for rule in sheet.rules {
                rules.append(Rule(tag: rule.tag, classes: rule.classes, specificity: rule.specificity,
                                  order: order, style: rule.style, hidden: rule.hidden))
                order += 1
            }
        }
    }

    var isEmpty: Bool { rules.isEmpty }

    /// Стиль элемента по правилам таблицы и признак `display: none`.
    func resolve(_ element: MarkupElement) -> (style: ComputedStyle?, hidden: Bool) {
        guard !rules.isEmpty else { return (nil, false) }
        let classes = Set((element["class"] ?? "").lowercased().split(whereSeparator: \.isWhitespace).map(String.init))
        let matching = rules
            .filter { rule in
                (rule.tag == nil || rule.tag == element.name) && rule.classes.allSatisfy(classes.contains)
            }
            .sorted { ($0.specificity, $0.order) < ($1.specificity, $1.order) }
        guard !matching.isEmpty else { return (nil, false) }
        var style: ComputedStyle?
        var hidden = false
        for rule in matching {
            if let ruleStyle = rule.style { style = Styles.merge(style ?? ComputedStyle(), ruleStyle) }
            if rule.hidden { hidden = true }
        }
        return (style, hidden)
    }

    // MARK: - Разбор

    private static func parse(_ css: String, startingOrder: Int) -> [Rule] {
        let source = stripComments(css)
        var rules: [Rule] = []
        var order = startingOrder
        var index = source.startIndex

        while index < source.endIndex {
            guard let open = source[index...].firstIndex(where: { $0 == "{" || $0 == ";" }) else { break }
            let prelude = source[index..<open].trimmed
            if source[open] == ";" {
                // `@import …;`, `@charset …;` и мусор между правилами.
                index = source.index(after: open)
                continue
            }
            let (body, next) = block(in: source, openingAt: open)
            index = next
            if prelude.hasPrefix("@") { continue }  // @media, @font-face, @page — пропускаем целиком

            let declarations = String(body)
            let style = Styles.parse(declarations)
            let hidden = declarations.lowercased()
                .replacingOccurrences(of: " ", with: "")
                .contains("display:none")
            for selector in prelude.split(separator: ",") {
                guard let (tag, classes) = simpleSelector(selector.trimmed) else { continue }
                rules.append(Rule(tag: tag, classes: classes, specificity: classes.count * 10 + (tag == nil ? 0 : 1),
                                  order: order, style: style, hidden: hidden))
                order += 1
            }
        }
        return rules
    }

    /// Содержимое блока `{…}` с учётом вложенных скобок (для `@media`) и позиция за ним.
    private static func block(in source: String, openingAt open: String.Index) -> (Substring, String.Index) {
        var depth = 0
        var index = open
        while index < source.endIndex {
            if source[index] == "{" { depth += 1 }
            if source[index] == "}" {
                depth -= 1
                if depth == 0 {
                    return (source[source.index(after: open)..<index], source.index(after: index))
                }
            }
            index = source.index(after: index)
        }
        return (source[source.index(after: open)...], source.endIndex)
    }

    /// `p`, `.title`, `div.epigraph`, `.a.b` → (тег, классы); остальное — nil.
    private static func simpleSelector(_ selector: String) -> (String?, [String])? {
        guard !selector.isEmpty,
              !selector.contains(where: { " >+~:[#*".contains($0) }) else { return nil }
        let parts = selector.lowercased().split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        let tag = parts[0].isEmpty ? nil : parts[0]
        let classes = parts.dropFirst().filter { !$0.isEmpty }
        guard tag != nil || !classes.isEmpty else { return nil }
        return (tag, Array(classes))
    }

    private static func stripComments(_ css: String) -> String {
        var result = ""
        var rest = css[...]
        while let start = rest.range(of: "/*") {
            result += rest[..<start.lowerBound]
            guard let end = rest[start.upperBound...].range(of: "*/") else { return result }
            rest = rest[end.upperBound...]
        }
        return result + rest
    }
}

/// Таблицы стилей книги, разобранные один раз: главы ссылаются на одни и те же
/// файлы CSS. Главы верстаются параллельно — доступ под замком.
final class StyleSheetCache: @unchecked Sendable {
    private var sheets: [String: StyleSheet] = [:]
    private let lock = NSLock()

    func sheet(for path: String, load: () -> String?) -> StyleSheet {
        lock.lock()
        if let cached = sheets[path] {
            lock.unlock()
            return cached
        }
        lock.unlock()
        let sheet = load().map { StyleSheet(css: $0) } ?? .empty
        lock.lock()
        sheets[path] = sheet
        lock.unlock()
        return sheet
    }
}
