import Foundation

/// Поиск по разобранной веб-странице: классы, атрибуты, условия. Страницы сайтов —
/// не книги: нужное находится по `class` и `rel`, а не по имени тега.
extension MarkupElement {
    /// Классы элемента: `class="title heading"` → ["title", "heading"].
    public var classes: [String] {
        (self["class"] ?? "").split(whereSeparator: \.isWhitespace).map { $0.lowercased() }
    }

    public func hasClass(_ name: String) -> Bool { classes.contains(name.lowercased()) }

    /// Все потомки, подходящие под условие, в порядке документа.
    public func descendants(where match: (MarkupElement) -> Bool) -> [MarkupElement] {
        var result: [MarkupElement] = []
        for element in elements {
            if match(element) { result.append(element) }
            result.append(contentsOf: element.descendants(where: match))
        }
        return result
    }

    /// Первый потомок, подходящий под условие.
    public func firstDescendant(where match: (MarkupElement) -> Bool) -> MarkupElement? {
        for element in elements {
            if match(element) { return element }
            if let found = element.firstDescendant(where: match) { return found }
        }
        return nil
    }

    /// Текст со схлопнутыми пробелами — для подписей, названий и счётчиков.
    public var collapsedText: String {
        text.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Подготовка HTML страницы к терпимому разбору: скрипты, стили и прочее, внутри
/// чего бывают `<` и `</div>` в строках, вырезаются до разбора — иначе они
/// ломают дерево.
public enum WebPage {
    public static func stripScripts(_ html: String) -> String {
        var result = html
        for tag in ["script", "style", "noscript", "template", "svg", "iframe", "object"] {
            result = result.replacingOccurrences(
                of: "(?is)<\(tag)\\b[^>]*>.*?</\(tag)\\s*>", with: " ", options: .regularExpression
            )
        }
        return result.replacingOccurrences(of: "(?s)<!--.*?-->", with: " ", options: .regularExpression)
    }

    /// Разобранная страница без скриптов.
    public static func parse(_ html: String) -> MarkupElement {
        XMLReader.parse(stripScripts(html))
    }
}
