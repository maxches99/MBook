import Foundation
import MBookDomain

/// Простой текст. Абзацы — по пустым строкам, а если их нет — по строкам.
/// Главы — по строкам вида «Глава 5», «ЧАСТЬ ВТОРАЯ», «Chapter 12», «Пролог»,
/// «XIV». Без глав длинный текст режется на части по ~30 тысяч знаков:
/// одна глава на мегабайт — медленная вёрстка.
public enum TextDocument {
    public static func open(data: Data, name: String?) throws -> SimpleDocument {
        let text = TextDecoding.decode(data)
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let paragraphs = Self.paragraphs(text)
        guard !paragraphs.isEmpty else { throw BookError.corrupted(String(localized: "файл пуст")) }
        let chapters = Self.chapters(paragraphs, centered: Self.centeredLines(text))
        let title = name.map { ($0 as NSString).deletingPathExtension }.flatMap { $0.isEmpty ? nil : $0 } ?? String(localized: "Без названия")
        return try SimpleDocument(metadata: BookMetadata(title: title, language: Self.language(of: text)), chapters: chapters)
    }

    static func paragraphs(_ text: String) -> [String] {
        let lines = text.components(separatedBy: "\n")
        let blankRuns = lines.filter { $0.trimmingCharacters(in: .whitespaces).isEmpty }.count
        // Пустые строки между абзацами — если их хотя бы каждая десятая.
        if blankRuns * 10 >= lines.count {
            var result: [String] = []
            var block: [String] = []
            for line in lines {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.isEmpty {
                    if !block.isEmpty { result.append(block.joined(separator: " ")) }
                    block = []
                } else {
                    block.append(trimmed)
                }
            }
            if !block.isEmpty { result.append(block.joined(separator: " ")) }
            return result
        }
        return lines.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    /// Короткие строки с большим отступом слева — заголовки, выровненные пробелами
    /// по центру (ADR-085). Текст не меняется, абзац только встаёт по центру —
    /// и подсказка «строки по центру» в разметке глав их узнаёт.
    static func centeredLines(_ text: String) -> Set<String> {
        var result: Set<String> = []
        for line in text.components(separatedBy: "\n") {
            let indent = line.prefix { $0 == " " || $0 == "\t" }.reduce(0) { $0 + ($1 == "\t" ? 4 : 1) }
            guard indent >= 8 else { continue }
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty, trimmed.count <= 60 { result.insert(trimmed) }
        }
        return result
    }

    static let centeredStyle: ComputedStyle = {
        var style = ComputedStyle()
        style.alignment = .center
        return style
    }()

    static let headingPattern = try! NSRegularExpression(
        pattern: #"^(глава|часть|книга|пролог|эпилог|послесловие|предисловие|chapter|part|book|prologue|epilogue)\b.{0,60}$|^([IVXLC]+|\d{1,3})\.?$|^\*\s*\*\s*\*$"#,
        options: [.caseInsensitive]
    )

    static func isHeading(_ line: String) -> Bool {
        guard line.count <= 70 else { return false }
        return headingPattern.firstMatch(in: line, range: NSRange(location: 0, length: (line as NSString).length)) != nil
    }

    static func chapters(_ paragraphs: [String], centered: Set<String> = []) -> [SimpleDocument.Chapter] {
        var chapters: [SimpleDocument.Chapter] = []
        var current: [DocumentNode] = []
        var title: String?
        var length = 0
        let headings = paragraphs.filter(isHeading).count
        func flush() {
            if !current.isEmpty { chapters.append(.init(title: title, node: SimpleDocument.section(current))) }
            current = []
            title = nil
            length = 0
        }
        for paragraph in paragraphs {
            if headings >= 2, isHeading(paragraph), paragraph != "* * *", paragraph != "***" {
                flush()
                title = paragraph
                current.append(SimpleDocument.heading(paragraph))
                continue
            }
            if paragraph.replacingOccurrences(of: " ", with: "") == "***" {
                current.append(.rule)
                continue
            }
            if centered.contains(paragraph) {
                current.append(.block(.paragraph, attrs: NodeAttributes(style: centeredStyle), children: [.text(paragraph)]))
            } else {
                current.append(SimpleDocument.paragraph(paragraph))
            }
            length += paragraph.count
            if headings < 2, length > 30_000 { flush() }
        }
        flush()
        return chapters
    }

    /// Кириллица — русский, иначе — английский: для переносов и голоса.
    static func language(of text: String) -> String {
        let sample = text.prefix(4000)
        let cyrillic = sample.unicodeScalars.filter { (0x0400...0x04FF).contains($0.value) }.count
        let latin = sample.unicodeScalars.filter { ($0.value >= 0x41 && $0.value <= 0x7A) }.count
        return cyrillic >= latin ? "ru" : "en"
    }
}

/// Markdown → HTML → главы по заголовкам `#`/`##`. Подмножество: заголовки,
/// абзацы, *курсив*, **жирный**, `код`, списки, цитаты, блоки кода, разделители.
public enum MarkdownDocument {
    public static func open(data: Data, name: String?) throws -> SimpleDocument {
        let source = TextDecoding.decode(data).replacingOccurrences(of: "\r\n", with: "\n")
        let html = html(source)
        let chapters = HTMLChapters.chapters(html)
        let firstHeading = source.split(separator: "\n").first { $0.hasPrefix("# ") }.map { String($0.dropFirst(2)).trimmingCharacters(in: .whitespaces) }
        let title = firstHeading ?? name.map { ($0 as NSString).deletingPathExtension } ?? String(localized: "Без названия")
        return try SimpleDocument(metadata: BookMetadata(title: title, language: TextDocument.language(of: source)), chapters: chapters)
    }

    static func html(_ source: String) -> String {
        var out: [String] = []
        var paragraph: [String] = []
        var list: String?
        var inCode = false
        func flushParagraph() {
            if !paragraph.isEmpty { out.append("<p>" + inline(paragraph.joined(separator: " ")) + "</p>") }
            paragraph = []
        }
        func closeList() {
            if let tag = list { out.append("</\(tag)>") }
            list = nil
        }
        for raw in source.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("```") {
                flushParagraph(); closeList()
                out.append(inCode ? "</pre>" : "<pre>")
                inCode.toggle()
                continue
            }
            if inCode { out.append(escape(raw)); continue }
            if line.isEmpty { flushParagraph(); closeList(); continue }
            if let level = line.prefix(while: { $0 == "#" }).count as Int?, level > 0, level <= 6, line.dropFirst(level).hasPrefix(" ") {
                flushParagraph(); closeList()
                out.append("<h\(level)>" + inline(String(line.dropFirst(level + 1))) + "</h\(level)>")
                continue
            }
            if ["---", "***", "___"].contains(line.replacingOccurrences(of: " ", with: "")) {
                flushParagraph(); closeList()
                out.append("<hr/>")
                continue
            }
            if line.hasPrefix(">") {
                flushParagraph(); closeList()
                out.append("<blockquote><p>" + inline(String(line.dropFirst()).trimmingCharacters(in: .whitespaces)) + "</p></blockquote>")
                continue
            }
            let bullet = line.hasPrefix("- ") || line.hasPrefix("* ") || line.hasPrefix("+ ")
            let numbered = line.range(of: #"^\d+[.)]\s"#, options: .regularExpression)
            if bullet || numbered != nil {
                flushParagraph()
                let tag = bullet ? "ul" : "ol"
                if list != tag { closeList(); out.append("<\(tag)>"); list = tag }
                let item = bullet ? String(line.dropFirst(2)) : String(line[numbered!.upperBound...])
                out.append("<li>" + inline(item) + "</li>")
                continue
            }
            closeList()
            paragraph.append(line)
        }
        flushParagraph(); closeList()
        if inCode { out.append("</pre>") }
        return "<html><body>" + out.joined(separator: "\n") + "</body></html>"
    }

    static func inline(_ text: String) -> String {
        var html = escape(text)
        let rules: [(String, String)] = [
            (#"`([^`]+)`"#, "<code>$1</code>"),
            (#"\*\*([^*]+)\*\*"#, "<strong>$1</strong>"),
            (#"__([^_]+)__"#, "<strong>$1</strong>"),
            (#"\*([^*]+)\*"#, "<em>$1</em>"),
            (#"(?<![\p{L}\d])_([^_]+)_(?![\p{L}\d])"#, "<em>$1</em>"),
            (#"!\[([^\]]*)\]\([^)]*\)"#, "$1"),
            (#"\[([^\]]+)\]\(([^)\s]+)\)"#, "<a href=\"$2\">$1</a>"),
        ]
        for (pattern, template) in rules {
            html = html.replacingOccurrences(of: pattern, with: template, options: .regularExpression)
        }
        return html
    }

    static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
    }
}
