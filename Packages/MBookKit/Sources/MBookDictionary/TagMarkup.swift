import Foundation

/// Статьи StarDict с разметкой — HTML (`h`), Pango (`g`) и XDXF (`x`) — в
/// `ArticleText`. Не браузер: берём начертание, абзацы, ссылки на слова и роли
/// XDXF, остальное (цвета, шрифты, таблицы, картинки) — просто текстом.
enum TagMarkup {
    /// `collapsesWhitespace` — HTML: перевод строки в тексте значит пробел.
    /// В Pango и XDXF перевод строки — новый абзац.
    static func render(_ source: String, collapsesWhitespace: Bool) -> ArticleText {
        var builder = ArticleBuilder()
        // <tr> в HTML — строка таблицы, в XDXF — транскрипция.
        func isBlock(_ name: String) -> Bool { blocks.contains(name) && (name != "tr" || collapsesWhitespace) }
        var stack: [(name: String, style: ArticleText.Style, role: ArticleText.Role, link: String?, indent: Int)] = []
        var skipping = 0  // внутри <script>, <style>, <head>
        let chars = Array(source.unicodeScalars)
        var index = 0
        var text = String.UnicodeScalarView()

        func flush() {
            guard !text.isEmpty else { return }
            var string = String(text)
            text = String.UnicodeScalarView()
            guard skipping == 0 else { return }
            string = decodeEntities(string)
            if collapsesWhitespace {
                string = string.replacingOccurrences(of: "[ \\t\\n\\r\\f]+", with: " ", options: .regularExpression)
                builder.append(string)
            } else {
                let lines = string.components(separatedBy: "\n")
                for (number, line) in lines.enumerated() {
                    if number > 0 { builder.breakParagraph() }
                    builder.append(line)
                }
            }
        }

        while index < chars.count {
            let scalar = chars[index]
            guard scalar == "<" else {
                text.append(scalar)
                index += 1
                continue
            }
            // Комментарий <!-- … -->
            if index + 3 < chars.count, chars[index + 1] == "!", chars[index + 2] == "-", chars[index + 3] == "-" {
                flush()
                var end = index + 4
                while end + 2 < chars.count, !(chars[end] == "-" && chars[end + 1] == "-" && chars[end + 2] == ">") { end += 1 }
                index = min(chars.count, end + 3)
                continue
            }
            guard let close = chars[index...].firstIndex(of: ">") else {
                text.append(scalar)
                index += 1
                continue
            }
            let raw = String(String.UnicodeScalarView(chars[(index + 1)..<close]))
            index = close + 1
            flush()
            let tag = parseTag(raw)
            if ["script", "style", "head"].contains(tag.name) {
                skipping = max(0, skipping + (tag.isClosing ? -1 : (tag.isSelfClosing ? 0 : 1)))
                continue
            }
            if tag.isClosing {
                if isBlock(tag.name) { builder.breakParagraph() }
                if let position = stack.lastIndex(where: { $0.name == tag.name }) {
                    if tag.name == "tr", !collapsesWhitespace { builder.append("]") }
                    let saved = stack[position]
                    stack.removeSubrange(position...)
                    builder.style = saved.style
                    builder.role = saved.role
                    builder.link = saved.link
                    builder.indent = saved.indent
                }
                continue
            }
            if tag.name == "br" {
                builder.breakParagraph()
                continue
            }
            if ["img", "hr", "meta", "link", "input", "rref"].contains(tag.name) || tag.isSelfClosing {
                if tag.name == "hr" { builder.breakParagraph() }
                continue
            }
            if isBlock(tag.name) { builder.breakParagraph() }
            stack.append((tag.name, builder.style, builder.role, builder.link, builder.indent))
            switch tag.name {
            case "b", "strong", "k": builder.style.insert(.bold)
            case "i", "em", "cite": builder.style.insert(.italic)
            case "u": builder.style.insert(.underline)
            case "sup": builder.style.insert(.superscript)
            case "sub": builder.style.insert(.subscript)
            case "blockquote", "ul", "ol", "dd": builder.indent += 1
            case "a":
                builder.link = link(from: tag.attributes["href"])
            case "kref":
                builder.link = ""  // слово — текст внутри, подставится при закрытии
                builder.style.insert(.underline)
            case "ex": builder.role = .example
            case "co": builder.role = .comment
            case "abr", "abbr": builder.role = .label; builder.style.insert(.italic)
            case "tr" where !collapsesWhitespace: builder.role = .transcription
            case "dtrn": builder.role = .translation
            default: break
            }
            if tag.name == "tr", !collapsesWhitespace { builder.append("[") }
        }
        flush()
        var result = builder.finish()
        // <kref>слово</kref> и <a> без адреса: ссылка — сам текст.
        for p in result.paragraphs.indices {
            for s in result.paragraphs[p].spans.indices where result.paragraphs[p].spans[s].link == "" {
                result.paragraphs[p].spans[s].link = result.paragraphs[p].spans[s].text.trimmingCharacters(in: .whitespaces)
            }
        }
        return result
    }

    static let blocks: Set<String> = ["p", "div", "li", "tr", "blockquote", "h1", "h2", "h3", "h4", "h5", "h6", "ul", "ol", "dt", "dd", "def", "table"]

    struct Tag {
        var name: String
        var isClosing: Bool
        var isSelfClosing: Bool
        var attributes: [String: String]
    }

    static func parseTag(_ raw: String) -> Tag {
        var body = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let isClosing = body.hasPrefix("/")
        if isClosing { body.removeFirst() }
        let isSelfClosing = body.hasSuffix("/")
        if isSelfClosing { body.removeLast() }
        let name = String(body.prefix { !$0.isWhitespace }).lowercased()
        var attributes: [String: String] = [:]
        let rest = body.dropFirst(name.count)
        let pattern = #"([A-Za-z_:][-A-Za-z0-9_:.]*)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'>]+))"#
        if let regex = try? NSRegularExpression(pattern: pattern) {
            let string = String(rest)
            let ns = string as NSString
            for match in regex.matches(in: string, range: NSRange(location: 0, length: ns.length)) {
                let key = ns.substring(with: match.range(at: 1)).lowercased()
                for group in 2...4 where match.range(at: group).location != NSNotFound {
                    attributes[key] = decodeEntities(ns.substring(with: match.range(at: group)))
                }
            }
        }
        return Tag(name: name, isClosing: isClosing, isSelfClosing: isSelfClosing, attributes: attributes)
    }

    /// Адрес ссылки → слово. `bword://слово` (StarDict), `entry://слово`
    /// (словари из GoldenDict), относительная ссылка — тоже слово. Веб-адреса и
    /// якоря — не ссылки на статьи.
    static func link(from href: String?) -> String? {
        guard var href = href?.trimmingCharacters(in: .whitespaces), !href.isEmpty, !href.hasPrefix("#") else { return nil }
        for scheme in ["bword://", "entry://", "dict://"] where href.lowercased().hasPrefix(scheme) {
            href = String(href.dropFirst(scheme.count))
            return href.removingPercentEncoding ?? href
        }
        if href.contains("://") || href.lowercased().hasPrefix("mailto:") { return nil }
        return href.removingPercentEncoding ?? href
    }

    static func decodeEntities(_ text: String) -> String {
        guard text.contains("&") else { return text }
        var result = ""
        var rest = Substring(text)
        while let amp = rest.firstIndex(of: "&") {
            result += rest[..<amp]
            let after = rest[amp...]
            guard let semi = after.prefix(12).firstIndex(of: ";") else {
                result += "&"
                rest = rest[rest.index(after: amp)...]
                continue
            }
            let name = String(after[after.index(after: amp)..<semi])
            if let decoded = entity(name) {
                result += decoded
            } else {
                result += after[amp...semi]
            }
            rest = rest[rest.index(after: semi)...]
        }
        return result + rest
    }

    private static func entity(_ name: String) -> String? {
        switch name {
        case "amp": return "&"
        case "lt": return "<"
        case "gt": return ">"
        case "quot": return "\""
        case "apos": return "'"
        case "nbsp": return "\u{00A0}"
        case "mdash": return "—"
        case "ndash": return "–"
        case "laquo": return "«"
        case "raquo": return "»"
        case "hellip": return "…"
        default:
            let number: UInt32?
            if name.hasPrefix("#x") || name.hasPrefix("#X") {
                number = UInt32(name.dropFirst(2), radix: 16)
            } else if name.hasPrefix("#") {
                number = UInt32(name.dropFirst())
            } else {
                number = nil
            }
            return number.flatMap(Unicode.Scalar.init).map { String(Character($0)) }
        }
    }
}
