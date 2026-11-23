import Foundation
import MBookDomain
import MBookXML

/// Мини-CSS книги (FORMATS §1.4, ADR-024). Селекторы — `CSSSelector`: тег, `.класс`,
/// `#id`, `*`, атрибуты, потомок (`div.poem p`) и ребёнок (`blockquote > p`), `:not(…)`.
/// Простые (`div.title4`, `span.italic` — так размечают конвертеры) проверяются сразу,
/// остальные — по цепочке предков элемента. Соседи (`+`, `~`), номер среди них
/// (`:first-child`), прочие псевдоклассы и `@media` пропускаются: при разборе главы по
/// ходу соседей справа ещё нет. Правила применяются между стилем по тегу и инлайновым
/// `style` — по специфичности, при равной — по порядку.
///
/// `@font-face` собирается отдельно: семейство, начертание и путь файла в архиве.
/// `font-family` правил хранится списком имён — разрешает его `FontResolver`, когда
/// известны все таблицы главы (шрифты часто описаны в отдельном `fonts.css`).
struct StyleSheet: Sendable {
    struct Rule: Sendable {
        let tag: String?
        let id: String?
        let classes: [String]
        let specificity: Int
        var order: Int
        let style: ComputedStyle?
        let hidden: Bool
        var fontFamilies: [String]? = nil
        /// Селектор с предками, атрибутами или псевдоклассами, номер его варианта и что он
        /// требует от предков; nil — хватает тега, `id` и классов.
        var complex: (selector: CSSSelector, alternative: Int, requirements: CSSSelector.Requirements)? = nil
    }

    /// Начертание из `@font-face`. Семейство — в нижнем регистре, без кавычек.
    struct FontFace: Sendable, Hashable {
        let family: String
        let bold: Bool
        let italic: Bool
        let path: String
    }

    private(set) var rules: [Rule] = []
    private(set) var fontFaces: [FontFace] = []

    static let empty = StyleSheet()

    init() {}

    /// `directory` — каталог файла CSS в архиве: от него считаются `url(…)` шрифтов.
    init(css: String, directory: String = "") {
        (rules, fontFaces) = Self.parse(css, startingOrder: 0, directory: directory)
        needsAncestors = rules.contains { $0.complex != nil }
    }

    /// Несколько таблиц подряд: порядок правил сохраняется сквозной.
    init(combining sheets: [StyleSheet]) {
        var order = 0
        for sheet in sheets {
            for var rule in sheet.rules {
                rule.order = order
                rules.append(rule)
                order += 1
            }
            fontFaces += sheet.fontFaces
        }
        needsAncestors = rules.contains { $0.complex != nil }
    }

    var isEmpty: Bool { rules.isEmpty && fontFaces.isEmpty }

    /// Есть правила, которым нужны предки элемента, — без них разбор их не собирает.
    private(set) var needsAncestors = false

    /// Стиль элемента по правилам таблицы, признак `display: none` и список
    /// `font-family` самого специфичного правила, где он задан. `ancestors` — от корня
    /// документа до родителя; нужны только сложным селекторам.
    func resolve(_ element: MarkupElement, ancestors: [MarkupElement] = []) -> (style: ComputedStyle?, hidden: Bool, fontFamilies: [String]?) {
        resolve(element, lineage: CSSSelector.Lineage(ancestors))
    }

    /// То же с цепочкой предков, которую разбор ведёт сам.
    func resolve(_ element: MarkupElement, lineage: CSSSelector.Lineage) -> (style: ComputedStyle?, hidden: Bool, fontFamilies: [String]?) {
        guard !rules.isEmpty else { return (nil, false, nil) }
        let classList = element.classes
        let classes = Set(classList)
        let id = element["id"]
        let matching = rules
            .filter { rule in
                guard (rule.tag == nil || rule.tag == element.name), rule.id == nil || rule.id == id,
                      rule.classes.allSatisfy(classes.contains) else { return false }
                guard let complex = rule.complex else { return true }
                return complex.selector.matches(complex.alternative, element: element, classes: classList, lineage: lineage,
                                                requirements: complex.requirements)
            }
            .sorted { ($0.specificity, $0.order) < ($1.specificity, $1.order) }
        guard !matching.isEmpty else { return (nil, false, nil) }
        var style: ComputedStyle?
        var hidden = false
        var families: [String]?
        for rule in matching {
            if let ruleStyle = rule.style { style = Styles.merge(style ?? ComputedStyle(), ruleStyle) }
            if rule.hidden { hidden = true }
            if let ruleFamilies = rule.fontFamilies { families = ruleFamilies }
        }
        return (style, hidden, families)
    }

    // MARK: - Разбор

    private static func parse(_ css: String, startingOrder: Int, directory: String) -> ([Rule], [FontFace]) {
        let source = stripComments(css)
        var rules: [Rule] = []
        var faces: [FontFace] = []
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
            if prelude.lowercased() == "@font-face" {
                if let face = fontFace(String(body), directory: directory) { faces.append(face) }
                continue
            }
            if prelude.hasPrefix("@") { continue }  // @media, @page — пропускаем целиком

            let declarations = String(body)
            let style = Styles.parse(declarations)
            let families = Styles.fontFamilies(declarations)
            let hidden = declarations.lowercased()
                .replacingOccurrences(of: " ", with: "")
                .contains("display:none")
            for selector in selectorList(prelude) {
                // `p.first::first-letter { font-size: 3em; float: left }` — буквица книги
                // (ADR-090): помечаем сам абзац, кегль буквы на абзац не переносим.
                if let base = firstLetterBase(selector) {
                    guard style?.initialLetter == true || (style?.fontScale ?? 1) >= 1.4
                            || declarations.lowercased().contains("float") else { continue }
                    var marker = ComputedStyle()
                    marker.initialLetter = true
                    for rule in Self.rules(for: base, order: order, style: marker, hidden: false, fontFamilies: nil) {
                        rules.append(rule)
                        order += 1
                    }
                    continue
                }
                for rule in Self.rules(for: selector, order: order, style: style, hidden: hidden, fontFamilies: families) {
                    rules.append(rule)
                    order += 1
                }
            }
        }
        return (rules, faces)
    }

    /// `@font-face { font-family: "Literata"; src: url(../fonts/L-Bold.otf) format("opentype");
    /// font-weight: bold }` → начертание. Из `src` берётся `url(…)` на TTF или OTF, иначе
    /// первый: `local(…)` нам ничего не даёт, а WOFF при регистрации может отпасть.
    private static func fontFace(_ body: String, directory: String) -> FontFace? {
        var family: String?
        var source: String?
        var bold = false
        var italic = false
        for (name, value) in Styles.declarations(body) {
            switch name {
            case "font-family":
                family = Styles.familyList(value).first
            case "src":
                source = firstURL(in: value)
            case "font-weight":
                let weight = value.lowercased()
                bold = weight == "bold" || weight == "bolder" || (Int(weight) ?? 0) >= 600
            case "font-style":
                let style = value.lowercased()
                italic = style.hasPrefix("italic") || style.hasPrefix("oblique")
            default:
                continue
            }
        }
        guard let family, let source, !source.hasPrefix("data:") else { return nil }
        return FontFace(family: family, bold: bold, italic: italic, path: EPUBPath.resolve(source, relativeTo: directory))
    }

    /// `url(…)` из значения `src`, без кавычек: TrueType и OpenType, если они есть среди
    /// вариантов, — иначе первый. `src: url(a.woff2), url(a.ttf)` даёт `a.ttf`.
    private static func firstURL(in value: String) -> String? {
        var urls: [String] = []
        var rest = value[...]
        while let start = rest.range(of: "url(", options: .caseInsensitive),
              let end = rest[start.upperBound...].firstIndex(of: ")") {
            let unquoted = rest[start.upperBound..<end].trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "\"'")).trimmed
            if !unquoted.isEmpty, !unquoted.hasPrefix("data:") { urls.append(unquoted) }
            rest = rest[rest.index(after: end)...]
        }
        let readable = urls.first { url in
            let path = (url.split(separator: "?").first.map(String.init) ?? url).lowercased()
            return path.hasSuffix(".ttf") || path.hasSuffix(".otf")
        }
        return readable ?? urls.first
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

    /// `p.first::first-letter` → `p.first`; селектор без первой буквы — nil.
    private static func firstLetterBase(_ selector: String) -> String? {
        let lowered = selector.lowercased()
        for suffix in ["::first-letter", ":first-letter"] where lowered.hasSuffix(suffix) {
            return String(selector.dropLast(suffix.count)).trimmed
        }
        return nil
    }

    /// Правило на селектор. Непонятный `CSSSelector` селектор (`::before`, `:hover`,
    /// `epub|type`) и селектор с соседями пропускаются — остальные в списке живут.
    private static func rules(for selector: String, order: Int, style: ComputedStyle?, hidden: Bool,
                              fontFamilies: [String]?) -> [Rule] {
        guard !selector.isEmpty, let parsed = try? CSSSelector(selector) else { return [] }
        return (0..<parsed.alternativeCount).compactMap { alternative in
            guard !parsed.dependsOnSiblings(alternative) else { return nil }
            let subject = parsed.subject(of: alternative)
            return Rule(tag: subject.tag, id: subject.id, classes: subject.classes,
                        specificity: parsed.specificity(of: alternative), order: order + alternative, style: style,
                        hidden: hidden, fontFamilies: fontFamilies,
                        complex: subject.simple ? nil : (parsed, alternative, parsed.ancestorRequirements(of: alternative)))
        }
    }

    /// Список селекторов через запятую — запятая внутри `:not(a, b)` и `[a="b,c"]` не режет.
    private static func selectorList(_ prelude: String) -> [String] {
        var result: [String] = []
        var current = ""
        var depth = 0
        var quote: Character?
        for character in prelude {
            if let open = quote {
                if character == open { quote = nil }
            } else if character == "\"" || character == "'" {
                quote = character
            } else if character == "(" || character == "[" {
                depth += 1
            } else if character == ")" || character == "]" {
                depth = max(0, depth - 1)
            } else if character == ",", depth == 0 {
                result.append(current.trimmed)
                current = ""
                continue
            }
            current.append(character)
        }
        result.append(current.trimmed)
        return result.filter { !$0.isEmpty }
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
        let directory = (path as NSString).deletingLastPathComponent
        let sheet = load().map { StyleSheet(css: $0, directory: directory) } ?? .empty
        lock.lock()
        sheets[path] = sheet
        lock.unlock()
        return sheet
    }
}
