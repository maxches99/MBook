import Foundation
import MBookDomain
import MBookXML

/// Мини-CSS книги (FORMATS §1.4, ADR-024): простые селекторы `тег`, `.класс`,
/// `тег.класс`, `.а.б` — ими размечают конвертеры (royallib, Calibre, fb2→epub):
/// `div.title4` — заголовок, `div.epigraph` — эпиграф, `span.italic` — курсив.
/// Потомки, соседи, псевдоклассы и `@media` пропускаются: на книгах они почти не
/// встречаются, а ошибиться с ними легко. Правила применяются между стилем по тегу
/// и инлайновым `style` — по специфичности, при равной — по порядку.
///
/// `@font-face` собирается отдельно: семейство, начертание и путь файла в архиве.
/// `font-family` правил хранится списком имён — разрешает его `FontResolver`, когда
/// известны все таблицы главы (шрифты часто описаны в отдельном `fonts.css`).
struct StyleSheet: Sendable {
    struct Rule: Sendable {
        let tag: String?
        let classes: [String]
        let specificity: Int
        let order: Int
        let style: ComputedStyle?
        let hidden: Bool
        var fontFamilies: [String]? = nil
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
    }

    /// Несколько таблиц подряд: порядок правил сохраняется сквозной.
    init(combining sheets: [StyleSheet]) {
        var order = 0
        for sheet in sheets {
            for rule in sheet.rules {
                rules.append(Rule(tag: rule.tag, classes: rule.classes, specificity: rule.specificity,
                                  order: order, style: rule.style, hidden: rule.hidden, fontFamilies: rule.fontFamilies))
                order += 1
            }
            fontFaces += sheet.fontFaces
        }
    }

    var isEmpty: Bool { rules.isEmpty && fontFaces.isEmpty }

    /// Стиль элемента по правилам таблицы, признак `display: none` и список
    /// `font-family` самого специфичного правила, где он задан.
    func resolve(_ element: MarkupElement) -> (style: ComputedStyle?, hidden: Bool, fontFamilies: [String]?) {
        guard !rules.isEmpty else { return (nil, false, nil) }
        let classes = Set((element["class"] ?? "").lowercased().split(whereSeparator: \.isWhitespace).map(String.init))
        let matching = rules
            .filter { rule in
                (rule.tag == nil || rule.tag == element.name) && rule.classes.allSatisfy(classes.contains)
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
            for selector in prelude.split(separator: ",") {
                // `p.first::first-letter { font-size: 3em; float: left }` — буквица книги
                // (ADR-090): помечаем сам абзац, кегль буквы на абзац не переносим.
                if let base = firstLetterBase(selector.trimmed) {
                    guard let (tag, classes) = simpleSelector(base),
                          style?.initialLetter == true || (style?.fontScale ?? 1) >= 1.4
                            || declarations.lowercased().contains("float") else { continue }
                    var marker = ComputedStyle()
                    marker.initialLetter = true
                    rules.append(Rule(tag: tag, classes: classes, specificity: classes.count * 10 + (tag == nil ? 0 : 1),
                                      order: order, style: marker, hidden: false))
                    order += 1
                    continue
                }
                guard let (tag, classes) = simpleSelector(selector.trimmed) else { continue }
                rules.append(Rule(tag: tag, classes: classes, specificity: classes.count * 10 + (tag == nil ? 0 : 1),
                                  order: order, style: style, hidden: hidden, fontFamilies: families))
                order += 1
            }
        }
        return (rules, faces)
    }

    /// `@font-face { font-family: "Literata"; src: url(../fonts/L-Bold.otf) format("opentype");
    /// font-weight: bold }` → начертание. Из `src` берётся первый `url(…)`: `local(…)`
    /// нам ничего не даёт, а WOFF CoreText не читает — такой шрифт отпадёт при регистрации.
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

    /// Первый `url(…)` в значении `src`, без кавычек.
    private static func firstURL(in value: String) -> String? {
        guard let start = value.range(of: "url(", options: .caseInsensitive),
              let end = value[start.upperBound...].firstIndex(of: ")") else { return nil }
        let unquoted = value[start.upperBound..<end].trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "\"'")).trimmed
        return unquoted.isEmpty ? nil : unquoted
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
        let directory = (path as NSString).deletingLastPathComponent
        let sheet = load().map { StyleSheet(css: $0, directory: directory) } ?? .empty
        lock.lock()
        sheets[path] = sheet
        lock.unlock()
        return sheet
    }
}
