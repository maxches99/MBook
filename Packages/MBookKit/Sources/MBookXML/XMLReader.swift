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
        var scanner = Scanner(source: Array(source.unicodeScalars))
        var stack: [MarkupElement] = [MarkupElement(name: "#document")]

        while let token = scanner.nextToken() {
            switch token {
            case .text(let raw):
                guard !raw.isEmpty else { break }
                stack[stack.count - 1].children.append(.text(Entities.decode(raw)))

            case .open(let name, let attributes, let selfClosing):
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

    // MARK: - Токенизатор

    enum Token {
        case open(name: String, attributes: [String: String], selfClosing: Bool)
        case close(name: String)
        case text(String)
    }

    struct Scanner {
        let source: [Unicode.Scalar]
        var index: Int = 0

        init(source: [Unicode.Scalar]) { self.source = source }

        var isAtEnd: Bool { index >= source.count }

        mutating func nextToken() -> Token? {
            guard !isAtEnd else { return nil }
            if source[index] == "<" {
                if let token = readTag() { return token }
                return nextToken()
            }
            var text = String.UnicodeScalarView()
            while !isAtEnd, source[index] != "<" {
                text.append(source[index])
                index += 1
            }
            return .text(String(text))
        }

        /// Возвращает nil для комментариев, деклараций и прочего, что нас не интересует.
        private mutating func readTag() -> Token? {
            let start = index
            index += 1  // '<'
            guard !isAtEnd else { return .text("<") }

            if source[index] == "!" {
                if matches("!--") { skip(past: "-->"); return nil }
                if matches("![CDATA[") {
                    index += 8
                    let text = readUntil("]]>")
                    return .text(String(String.UnicodeScalarView(text)))
                }
                skipDeclaration()
                return nil
            }
            if source[index] == "?" { skip(past: "?>"); return nil }

            let closing = source[index] == "/"
            if closing { index += 1 }

            let name = readName()
            guard !name.isEmpty else {
                index = start + 1
                return .text("<")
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
                if source[index] == ">" { index += 1; break }
                if source[index] == "/" {
                    selfClosing = true
                    index += 1
                    continue
                }
                let attributeName = readName()
                if attributeName.isEmpty { index += 1; continue }
                skipWhitespace()
                var value = ""
                if !isAtEnd, source[index] == "=" {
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
                let scalar = source[index]
                index += 1
                if scalar == "[" { bracketDepth += 1 }
                if scalar == "]" { bracketDepth = max(0, bracketDepth - 1) }
                if scalar == ">", bracketDepth == 0 { return }
            }
        }

        private mutating func readName() -> String {
            var name = String.UnicodeScalarView()
            while !isAtEnd {
                let scalar = source[index]
                if scalar == ">" || scalar == "/" || scalar == "=" || isWhitespace(scalar) { break }
                name.append(scalar)
                index += 1
            }
            let full = String(name).lowercased()
            // Отбрасываем префикс пространства имён: dc:title → title.
            if let colon = full.lastIndex(of: ":"), colon != full.startIndex {
                return String(full[full.index(after: colon)...])
            }
            return full
        }

        private mutating func readAttributeValue() -> String {
            guard !isAtEnd else { return "" }
            let quote = source[index]
            var value = String.UnicodeScalarView()
            if quote == "\"" || quote == "'" {
                index += 1
                while !isAtEnd, source[index] != quote {
                    value.append(source[index])
                    index += 1
                }
                if !isAtEnd { index += 1 }
            } else {
                while !isAtEnd, !isWhitespace(source[index]), source[index] != ">" {
                    value.append(source[index])
                    index += 1
                }
            }
            return String(value)
        }

        private mutating func readUntil(_ terminator: String) -> [Unicode.Scalar] {
            let needle = Array(terminator.unicodeScalars)
            var collected: [Unicode.Scalar] = []
            while !isAtEnd {
                if matchesAhead(needle) {
                    index += needle.count
                    return collected
                }
                collected.append(source[index])
                index += 1
            }
            return collected
        }

        private mutating func skip(past terminator: String) {
            _ = readUntil(terminator)
        }

        private mutating func skipWhitespace() {
            while !isAtEnd, isWhitespace(source[index]) { index += 1 }
        }

        private func matches(_ prefix: String) -> Bool {
            matchesAhead(Array(prefix.unicodeScalars))
        }

        private func matchesAhead(_ needle: [Unicode.Scalar]) -> Bool {
            guard index + needle.count <= source.count else { return false }
            for offset in 0..<needle.count where source[index + offset] != needle[offset] {
                return false
            }
            return true
        }

        private func isWhitespace(_ scalar: Unicode.Scalar) -> Bool {
            scalar == " " || scalar == "\n" || scalar == "\r" || scalar == "\t"
        }
    }
}
