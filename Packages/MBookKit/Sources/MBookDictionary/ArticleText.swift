import Foundation

/// Текст словарной статьи без привязки к UIKit и AppKit: абзацы с отступом и
/// куски с начертанием, ролью и ссылкой. В атрибутированную строку его
/// превращает экран (`MBookSharedUI`) — цвета и шрифты там свои у каждой темы.
public struct ArticleText: Sendable, Hashable {
    public struct Style: OptionSet, Sendable, Hashable {
        public let rawValue: UInt8
        public init(rawValue: UInt8) { self.rawValue = rawValue }
        public static let bold = Style(rawValue: 1)
        public static let italic = Style(rawValue: 2)
        public static let underline = Style(rawValue: 4)
        public static let superscript = Style(rawValue: 8)
        public static let `subscript` = Style(rawValue: 16)
    }

    /// Что это за кусок по смыслу — от этого цвет.
    public enum Role: Sendable, Hashable {
        case plain
        /// Перевод (`[trn]` в DSL, `<dtrn>` в XDXF) — из него «В словарик».
        case translation
        /// Пример употребления.
        case example
        /// Комментарий, необязательная часть (`[com]`, `[*]`).
        case comment
        /// Помета: «сущ.», «разг.» (`[p]`, `<abr>`).
        case label
        /// Транскрипция.
        case transcription
    }

    public struct Span: Sendable, Hashable {
        public var text: String
        public var style: Style
        public var role: Role
        /// Ссылка на другую статью — слово, которое искать.
        public var link: String?

        public init(text: String, style: Style = [], role: Role = .plain, link: String? = nil) {
            self.text = text
            self.style = style
            self.role = role
            self.link = link
        }
    }

    public struct Paragraph: Sendable, Hashable {
        public var indent: Int
        public var spans: [Span]

        public init(indent: Int = 0, spans: [Span] = []) {
            self.indent = indent
            self.spans = spans
        }

        public var text: String { spans.map(\.text).joined() }
    }

    public var paragraphs: [Paragraph]

    public init(paragraphs: [Paragraph] = []) {
        self.paragraphs = paragraphs
    }

    public var isEmpty: Bool { paragraphs.allSatisfy { $0.text.trimmingCharacters(in: .whitespaces).isEmpty } }

    /// Текст без оформления: абзацы — строками.
    public var plainText: String {
        paragraphs.map { $0.text.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: "\n")
    }

    /// Ссылки статьи по порядку.
    public var links: [String] { paragraphs.flatMap { $0.spans.compactMap(\.link) } }

    /// Что положить в словарик переводом: размеченные переводы через «; », а если
    /// разметки нет — текст статьи, обрезанный по словам до `limit` знаков.
    public func summary(limit: Int = 300) -> String {
        var translations: [String] = []
        for paragraph in paragraphs {
            var current = ""
            for span in paragraph.spans {
                if span.role == .translation {
                    current += span.text
                } else if !current.isEmpty {
                    translations.append(current)
                    current = ""
                }
            }
            if !current.isEmpty { translations.append(current) }
        }
        var seen = Set<String>()
        let cleaned = translations
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ",;"))) }
            .filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
        let text = cleaned.isEmpty ? plainText.replacingOccurrences(of: "\n", with: "; ") : cleaned.joined(separator: "; ")
        return Self.truncate(text, limit: limit)
    }

    static func truncate(_ text: String, limit: Int) -> String {
        guard text.count > limit else { return text }
        var cut = String(text.prefix(limit))
        if let space = cut.lastIndex(where: { $0 == " " }), cut.distance(from: cut.startIndex, to: space) > limit / 2 {
            cut = String(cut[..<space])
        }
        return cut.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ",;"))) + "…"
    }
}

/// Сборка статьи по ходу разбора разметки: стек начертаний и ролей.
struct ArticleBuilder {
    private(set) var paragraphs: [ArticleText.Paragraph] = []
    private var current = ArticleText.Paragraph()
    private var hasCurrent = false
    var style: ArticleText.Style = []
    var role: ArticleText.Role = .plain
    var link: String?
    /// Отступ следующего абзаца.
    var indent = 0

    mutating func append(_ text: String) {
        guard !text.isEmpty else { return }
        if !hasCurrent {
            current = ArticleText.Paragraph(indent: indent)
            hasCurrent = true
        }
        if var last = current.spans.last, last.style == style, last.role == role, last.link == link {
            last.text += text
            current.spans[current.spans.count - 1] = last
        } else {
            current.spans.append(ArticleText.Span(text: text, style: style, role: role, link: link))
        }
    }

    /// Закончить абзац; пустой не заводится.
    mutating func breakParagraph() {
        if hasCurrent {
            // Пробелы по краям абзаца — от разметки, не от текста.
            if var first = current.spans.first {
                first.text = String(first.text.drop { $0 == " " || $0 == "\t" })
                current.spans[0] = first
            }
            if var last = current.spans.last {
                while last.text.last == " " || last.text.last == "\t" { last.text.removeLast() }
                current.spans[current.spans.count - 1] = last
            }
            current.spans.removeAll { $0.text.isEmpty }
            if !current.spans.isEmpty { paragraphs.append(current) }
        }
        hasCurrent = false
    }

    /// Ссылкам-заготовкам `[ref]` (адрес «\0») в текущем абзаце — настоящий адрес:
    /// он известен только после закрывающего тега.
    mutating func retarget(link target: String) {
        for i in current.spans.indices where current.spans[i].link == "\u{0}" {
            current.spans[i].link = target.isEmpty ? nil : target
        }
    }

    mutating func finish() -> ArticleText {
        breakParagraph()
        // Незакрытый [ref]: ссылка — на свой текст.
        for p in paragraphs.indices {
            for s in paragraphs[p].spans.indices where paragraphs[p].spans[s].link == "\u{0}" {
                paragraphs[p].spans[s].link = paragraphs[p].spans[s].text.trimmingCharacters(in: .whitespaces)
            }
        }
        return ArticleText(paragraphs: paragraphs)
    }
}
