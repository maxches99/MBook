import Foundation

/// Терпимый разбор XML/XHTML. Строгий `XMLParser` на реальной библиотеке не живёт:
/// битые атрибуты, незакрытые теги, HTML-сущности вне XML-набора встречаются регулярно.
/// Здесь ничего не считается фатальным — разбор продолжается, мусор пропускается.
public enum XMLReader {
    /// Теги, которые не имеют содержимого даже без `/>` (HTML-наследие).
    static let voidElements: Set<String> = [
        "br", "img", "hr", "meta", "link", "input", "area", "base", "col", "embed",
        "param", "source", "track", "wbr", "image", "empty-line",
    ]

    public static func parse(_ source: String) -> MarkupElement {
        var scanner = Scanner(text: source)
        var stack: [MarkupElement] = [MarkupElement(name: "#document")]

        while let token = scanner.nextToken() {
            switch token {
            case .text(let raw, let entities):
                guard !raw.isEmpty else { break }
                stack[stack.count - 1].children.append(.text(entities ? Entities.decode(raw) : raw))

            case .open(let name, let attributes, let selfClosing):
                closeOpenParagraph(before: name, in: &stack)
                let element = MarkupElement(name: name, attributes: attributes)
                if selfClosing || voidElements.contains(name) {
                    stack[stack.count - 1].children.append(.element(element))
                } else {
                    stack.append(element)
                }

            case .close(let name):
                // Закрывающий тег без пары игнорируем, лишние открытые — закрываем сами.
                guard let depth = stack.lastIndex(where: { $0.name == name }), depth > 0 else { break }
                while stack.count > depth {
                    let finished = stack.removeLast()
                    stack[stack.count - 1].children.append(.element(finished))
                }
            }
        }

        while stack.count > 1 {
            let finished = stack.removeLast()
            stack[stack.count - 1].children.append(.element(finished))
        }
        return stack[0]
    }

    /// Теги, перед которыми незакрытый `<p>` закрывается сам — правило HTML.
    static let closesParagraph: Set<String> = [
        "p", "div", "h1", "h2", "h3", "h4", "h5", "h6", "ul", "ol", "table", "blockquote", "pre",
        "section", "article", "aside", "header", "footer", "figure",
    ]

    /// Контейнеры, внутрь которых неявное закрытие не заглядывает: `<p>` в `<li>`
    /// или `<td>` закрывается только внутри них.
    static let paragraphBoundaries: Set<String> = [
        "div", "li", "td", "th", "blockquote", "section", "article", "aside", "table", "ul", "ol",
        "figure", "body", "html", "epigraph", "cite", "poem", "stanza", "annotation", "title",
    ]

    /// Незакрытый `<p>` перед новым блоком закрывается вместе со всем, что в нём
    /// осталось открытым: иначе один забытый `</p>` или `</emphasis>` вкладывает
    /// в абзац всю главу — и вся глава становится одним абзацем курсивом.
    private static func closeOpenParagraph(before name: String, in stack: inout [MarkupElement]) {
        guard closesParagraph.contains(name) else { return }
        guard let paragraph = stack.lastIndex(where: { $0.name == "p" }), paragraph > 0,
              !stack[(paragraph + 1)...].contains(where: { paragraphBoundaries.contains($0.name) }) else { return }
        while stack.count > paragraph {
            let finished = stack.removeLast()
            stack[stack.count - 1].children.append(.element(finished))
        }
    }

    // MARK: - Токенизатор

    enum Token {
        case open(name: String, attributes: [String: String], selfClosing: Bool)
        case close(name: String)
        /// `entities` — в тексте есть «&»: сканер это видит по пути, и
        /// `Entities.decode` не проходит по тексту книги второй раз.
        case text(String, entities: Bool)
    }

    /// Сканер по байтам UTF-8. Вся разметка XML — ASCII, а байты многобайтных
    /// символов UTF-8 никогда не совпадают с ASCII, поэтому границы тегов ищутся
    /// по байтам, а текст вырезается срезом целиком. На FB2 в 7 МБ это вчетверо
    /// меньше памяти и в разы быстрее посимвольной сборки строк.
    struct Scanner {
        let source: [UInt8]
        /// Исходная строка — срезы текста берутся из неё: она уже проверена как
        /// UTF-8, а `String(decoding:)` из байтов проверял бы каждый кусок заново
        /// (треть разбора FB2, ADR-061). Строка непрерывная — индекс по смещению O(1).
        private let text: String
        var index: Int = 0

        init(text: String) {
            var text = text
            text.makeContiguousUTF8()
            self.text = text
            source = Array(text.utf8)
        }

        var isAtEnd: Bool { index >= source.count }

        private static let lessThan = UInt8(ascii: "<")
        private static let greaterThan = UInt8(ascii: ">")
        private static let slash = UInt8(ascii: "/")
        private static let equals = UInt8(ascii: "=")
        private static let ampersand = UInt8(ascii: "&")

        /// Границы срезов — у ASCII-разметки, то есть на границе скаляра; если в
        /// битом файле это не так — старый путь с проверкой байтов.
        private func string(_ range: Range<Int>) -> String {
            func isContinuation(_ offset: Int) -> Bool { offset < source.count && source[offset] & 0xC0 == 0x80 }
            guard !isContinuation(range.lowerBound), !isContinuation(range.upperBound) else {
                return String(decoding: source[range], as: UTF8.self)
            }
            let utf8 = text.utf8
            let start = utf8.index(utf8.startIndex, offsetBy: range.lowerBound)
            let end = utf8.index(start, offsetBy: range.count)
            return String(Substring(utf8[start..<end]))
        }

        mutating func nextToken() -> Token? {
            guard !isAtEnd else { return nil }
            if source[index] == Self.lessThan {
                if let token = readTag() { return token }
                return nextToken()
            }
            let start = index
            var entities = false
            while !isAtEnd {
                let byte = source[index]
                if byte == Self.lessThan { break }
                if byte == Self.ampersand { entities = true }
                index += 1
            }
            return .text(string(start..<index), entities: entities)
        }

        /// Возвращает nil для комментариев, деклараций и прочего, что нас не интересует.
        private mutating func readTag() -> Token? {
            let start = index
            index += 1  // '<'
            guard !isAtEnd else { return .text("<", entities: false) }

            if source[index] == UInt8(ascii: "!") {
                if matches("!--") { skip(past: "-->"); return nil }
                if matches("![CDATA[") {
                    index += 8
                    let range = readUntil("]]>")
                    return .text(string(range), entities: source[range].contains(Self.ampersand))
                }
                skipDeclaration()
                return nil
            }
            if source[index] == UInt8(ascii: "?") { skip(past: "?>"); return nil }

            let closing = source[index] == Self.slash
            if closing { index += 1 }

            let name = readName()
            guard !name.isEmpty else {
                index = start + 1
                return .text("<", entities: false)
            }
            if closing {
                skip(past: ">")
                return .close(name: name)
            }

            var attributes: [String: String] = [:]
            var selfClosing = false
            while !isAtEnd {
                skipWhitespace()
                guard !isAtEnd else { break }
                if source[index] == Self.greaterThan { index += 1; break }
                if source[index] == Self.slash {
                    selfClosing = true
                    index += 1
                    continue
                }
                let attributeName = readName()
                if attributeName.isEmpty { index += 1; continue }
                skipWhitespace()
                var value = ""
                if !isAtEnd, source[index] == Self.equals {
                    index += 1
                    skipWhitespace()
                    value = readAttributeValue()
                }
                attributes[attributeName] = Entities.decode(value)
            }
            return .open(name: name, attributes: attributes, selfClosing: selfClosing)
        }

        /// `<!DOCTYPE ...>` с внутренним подмножеством `[...]`.
        private mutating func skipDeclaration() {
            var bracketDepth = 0
            while !isAtEnd {
                let byte = source[index]
                index += 1
                if byte == UInt8(ascii: "[") { bracketDepth += 1 }
                if byte == UInt8(ascii: "]") { bracketDepth = max(0, bracketDepth - 1) }
                if byte == Self.greaterThan, bracketDepth == 0 { return }
            }
        }

        private mutating func readName() -> String {
            let start = index
            var needsLowercasing = false
            var colon: Int?
            while !isAtEnd {
                let byte = source[index]
                if byte == Self.greaterThan || byte == Self.slash || byte == Self.equals || isWhitespace(byte) { break }
                if byte >= 0x80 || (byte >= UInt8(ascii: "A") && byte <= UInt8(ascii: "Z")) { needsLowercasing = true }
                if byte == UInt8(ascii: ":") { colon = index }
                index += 1
            }
            // Отбрасываем префикс пространства имён: dc:title → title.
            let from = colon.map { $0 == start ? start : $0 + 1 } ?? start
            let name = string(from..<index)
            return needsLowercasing ? name.lowercased() : name
        }

        private mutating func readAttributeValue() -> String {
            guard !isAtEnd else { return "" }
            let quote = source[index]
            if quote == UInt8(ascii: "\"") || quote == UInt8(ascii: "'") {
                index += 1
                let start = index
                while !isAtEnd, source[index] != quote { index += 1 }
                let value = string(start..<index)
                if !isAtEnd { index += 1 }
                return value
            }
            let start = index
            while !isAtEnd, !isWhitespace(source[index]), source[index] != Self.greaterThan { index += 1 }
            return string(start..<index)
        }

        /// Байты до терминатора (не включая); сам терминатор пропускается.
        private mutating func readUntil(_ terminator: StaticString) -> Range<Int> {
            let start = index
            while !isAtEnd {
                if matchesAhead(terminator) {
                    let end = index
                    index += terminator.utf8CodeUnitCount
                    return start..<end
                }
                index += 1
            }
            return start..<index
        }

        private mutating func skip(past terminator: StaticString) {
            _ = readUntil(terminator)
        }

        private mutating func skipWhitespace() {
            while !isAtEnd, isWhitespace(source[index]) { index += 1 }
        }

        private func matches(_ prefix: StaticString) -> Bool {
            matchesAhead(prefix)
        }

        private func matchesAhead(_ needle: StaticString) -> Bool {
            let count = needle.utf8CodeUnitCount
            guard index + count <= source.count else { return false }
            return needle.withUTF8Buffer { bytes in
                for offset in 0..<count where source[index + offset] != bytes[offset] { return false }
                return true
            }
        }

        private func isWhitespace(_ byte: UInt8) -> Bool {
            byte == 0x20 || byte == 0x0A || byte == 0x0D || byte == 0x09
        }
    }
}
