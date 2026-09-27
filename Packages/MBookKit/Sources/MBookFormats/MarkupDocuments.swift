import CoreText
import Foundation
#if canImport(UIKit)
import UIKit
#endif
import MBookDomain
import MBookFormatEPUB
import MBookXML

enum HTMLChapters {
    static func chapters(
        _ html: String, path: String = "index.html", splitHeadings: [String] = ["h1", "h2", "h3"]
    ) -> [SimpleDocument.Chapter] {
        HTMLContent.chapters(fromHTML: html, path: path, splitHeadings: splitHeadings)
            .map { SimpleDocument.Chapter(title: $0.title, node: $0.node) }
    }
}

/// Одиночный HTML-файл: сохранённая страница, экспорт из редактора.
/// Кодировка — из `<meta charset>`, иначе угадываем.
public enum HTMLDocument {
    public static func open(data: Data, name: String?) throws -> SimpleDocument {
        let html = decode(data)
        let title = HTMLContent.title(ofHTML: html) ?? name.map { ($0 as NSString).deletingPathExtension } ?? String(localized: "Без названия")
        return try SimpleDocument(
            metadata: BookMetadata(title: title, language: TextDocument.language(of: html)),
            chapters: HTMLChapters.chapters(html)
        )
    }

    static func decode(_ data: Data) -> String {
        let head = String(decoding: data.prefix(2048), as: UTF8.self).lowercased()
        if let range = head.range(of: #"charset=["']?([a-z0-9_\-]+)"#, options: .regularExpression) {
            let name = head[range].replacingOccurrences(of: #"charset=["']?"#, with: "", options: .regularExpression)
            let encoding = CFStringConvertIANACharSetNameToEncoding(name as CFString)
            if encoding != kCFStringEncodingInvalidId,
               let text = String(data: data, encoding: String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(encoding))) {
                return text
            }
        }
        return TextDecoding.decode(data)
    }
}

/// RTF: системный разбор в NSAttributedString, дальше — абзацы с жирным и
/// курсивом; крупный шрифт — заголовок и начало главы.
public enum RTFDocument {
    public static func open(data: Data, name: String?) throws -> SimpleDocument {
        let attributed = try NSAttributedString(
            data: data, options: [.documentType: NSAttributedString.DocumentType.rtf], documentAttributes: nil
        )
        let string = attributed.string as NSString
        guard string.length > 0 else { throw BookError.corrupted(String(localized: "файл пуст")) }

        // Обычный размер текста — самый частый по знакам.
        var sizes: [CGFloat: Int] = [:]
        attributed.enumerateAttribute(.font, in: NSRange(location: 0, length: attributed.length)) { value, range, _ in
            sizes[fontInfo(value).size, default: 0] += range.length
        }
        let bodySize = sizes.max { $0.value < $1.value }?.key ?? 12

        var chapters: [SimpleDocument.Chapter] = []
        var current: [DocumentNode] = []
        var title: String?
        string.enumerateSubstrings(in: NSRange(location: 0, length: string.length), options: .byParagraphs) { text, range, _, _ in
            guard let text, !text.trimmingCharacters(in: .whitespaces).isEmpty else { return }
            let first = fontInfo(attributed.attribute(.font, at: range.location, effectiveRange: nil))
            if first.size >= bodySize * 1.25, text.count <= 120 {
                if !current.isEmpty { chapters.append(.init(title: title, node: SimpleDocument.section(current))) }
                current = [SimpleDocument.heading(text.trimmingCharacters(in: .whitespaces))]
                title = text.trimmingCharacters(in: .whitespaces)
                return
            }
            var runs: [DocumentNode] = []
            attributed.enumerateAttribute(.font, in: range) { value, run, _ in
                let piece = string.substring(with: run)
                let info = fontInfo(value)
                var node = DocumentNode.text(piece)
                if info.italic { node = .inline(.emphasis, children: [node]) }
                if info.bold { node = .inline(.strong, children: [node]) }
                runs.append(node)
            }
            current.append(.block(.paragraph, attrs: NodeAttributes(style: SimpleDocument.firstLineStyle), children: runs))
        }
        if !current.isEmpty { chapters.append(.init(title: title, node: SimpleDocument.section(current))) }
        let bookTitle = chapters.first?.title ?? name.map { ($0 as NSString).deletingPathExtension } ?? String(localized: "Без названия")
        return try SimpleDocument(metadata: BookMetadata(title: bookTitle, language: TextDocument.language(of: attributed.string)), chapters: chapters)
    }

    /// Шрифт платформы (UIFont/NSFont) — это CTFont: берём размер и начертание из него.
    static func fontInfo(_ value: Any?) -> (size: CGFloat, bold: Bool, italic: Bool) {
        guard let value, CFGetTypeID(value as CFTypeRef) == CTFontGetTypeID() else { return (12, false, false) }
        let font = value as! CTFont
        let traits = CTFontGetSymbolicTraits(font)
        return (CTFontGetSize(font), traits.contains(.traitBold), traits.contains(.traitItalic))
    }
}

/// DOCX (Word): `word/document.xml` — абзацы `w:p` из прогонов `w:r` с
/// жирным и курсивом; стили «Заголовок»/«Heading»/«Title» — заголовки и главы.
public enum DOCXDocument {
    public static func open(data: Data, name: String?) throws -> SimpleDocument {
        let archive = try ZIPArchive(data: data)
        guard archive.contains("word/document.xml") else { throw BookError.corrupted("нет word/document.xml") }
        let document = XMLReader.parse(TextDecoding.decode(try archive.data(for: "word/document.xml")))
        guard let body = document.firstDescendant(named: "body") else { throw BookError.corrupted(String(localized: "пустой документ Word")) }

        var chapters: [SimpleDocument.Chapter] = []
        var current: [DocumentNode] = []
        var title: String?
        let paragraphs = body.descendants(named: "p")
        let levels = paragraphs.compactMap(headingLevel)
        let splitLevel = levels.min()
        for paragraph in paragraphs {
            var runs: [DocumentNode] = []
            for run in paragraph.descendants(named: "r") {
                let properties = run.firstChild(named: "rpr")
                var text = ""
                for child in run.elements {
                    switch child.name {
                    case "t": text += child.text
                    case "tab": text += "\t"
                    case "br", "cr": text += "\u{2028}"
                    default: break
                    }
                }
                guard !text.isEmpty else { continue }
                var node = DocumentNode.text(text)
                if isOn(properties?.firstChild(named: "i")) { node = .inline(.emphasis, children: [node]) }
                if isOn(properties?.firstChild(named: "b")) { node = .inline(.strong, children: [node]) }
                runs.append(node)
            }
            let plain = runs.map(\.plainText).joined().trimmingCharacters(in: .whitespaces)
            guard !plain.isEmpty else { continue }
            if let level = headingLevel(paragraph) {
                if level == splitLevel {
                    if !current.isEmpty { chapters.append(.init(title: title, node: SimpleDocument.section(current))) }
                    current = []
                    title = plain
                }
                current.append(.block(.heading(level: min(level, 6)), attrs: NodeAttributes(), children: runs))
            } else {
                current.append(.block(.paragraph, attrs: NodeAttributes(style: SimpleDocument.firstLineStyle), children: runs))
            }
        }
        if !current.isEmpty { chapters.append(.init(title: title, node: SimpleDocument.section(current))) }

        let core = (try? archive.data(for: "docProps/core.xml")).map { XMLReader.parse(TextDecoding.decode($0)) }
        let metaTitle = core?.firstDescendant(named: "title")?.text.trimmed
        let creator = core?.firstDescendant(named: "creator")?.text.trimmed
        let text = chapters.map(\.node.plainText).joined(separator: " ")
        return try SimpleDocument(
            metadata: BookMetadata(
                title: metaTitle?.isEmpty == false ? metaTitle! : (name.map { ($0 as NSString).deletingPathExtension } ?? String(localized: "Без названия")),
                authors: creator?.isEmpty == false ? [creator!] : [],
                language: TextDocument.language(of: text)
            ),
            chapters: chapters
        )
    }

    /// Уровень заголовка из стиля абзаца: Heading1, Заголовок1, Title.
    static func headingLevel(_ paragraph: MarkupElement) -> Int? {
        guard let style = paragraph.firstChild(named: "ppr")?.firstChild(named: "pstyle")?["val"]?.lowercased() else { return nil }
        if style == "title" || style.contains("название") { return 1 }
        guard style.hasPrefix("heading") || style.hasPrefix("заголовок") else { return nil }
        return Int(style.filter(\.isNumber)).map { max($0, 1) } ?? 1
    }

    /// `<w:b/>` включён, `<w:b w:val="0"/>` или "false" — нет.
    static func isOn(_ element: MarkupElement?) -> Bool {
        guard let element else { return false }
        return !["0", "false", "off"].contains(element["val"]?.lowercased() ?? "")
    }
}

/// ODT (LibreOffice): `content.xml` — `text:h` с уровнем и `text:p`.
public enum ODTDocument {
    public static func open(data: Data, name: String?) throws -> SimpleDocument {
        let archive = try ZIPArchive(data: data)
        let content = XMLReader.parse(TextDecoding.decode(try archive.data(for: "content.xml")))
        guard let body = content.firstDescendant(named: "body") else { throw BookError.corrupted(String(localized: "пустой документ ODT")) }
        var chapters: [SimpleDocument.Chapter] = []
        var current: [DocumentNode] = []
        var title: String?
        // Порядок — как в документе: собираем обходом, а не двумя списками.
        var ordered: [MarkupElement] = []
        func walk(_ element: MarkupElement) {
            for child in element.elements {
                if child.name == "h" || child.name == "p" { ordered.append(child) } else { walk(child) }
            }
        }
        walk(body)
        let levels = ordered.filter { $0.name == "h" }.compactMap { Int($0["outline-level"] ?? "1") }
        let splitLevel = levels.min()
        for block in ordered {
            let text = block.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            if block.name == "h" {
                let level = Int(block["outline-level"] ?? "1") ?? 1
                if level == splitLevel {
                    if !current.isEmpty { chapters.append(.init(title: title, node: SimpleDocument.section(current))) }
                    current = []
                    title = text
                }
                current.append(SimpleDocument.heading(text, level: min(level, 6)))
            } else {
                current.append(SimpleDocument.paragraph(text))
            }
        }
        if !current.isEmpty { chapters.append(.init(title: title, node: SimpleDocument.section(current))) }
        let meta = (try? archive.data(for: "meta.xml")).map { XMLReader.parse(TextDecoding.decode($0)) }
        let metaTitle = meta?.firstDescendant(named: "title")?.text.trimmed
        let creator = meta?.firstDescendant(named: "initial-creator")?.text.trimmed ?? meta?.firstDescendant(named: "creator")?.text.trimmed
        return try SimpleDocument(
            metadata: BookMetadata(
                title: metaTitle?.isEmpty == false ? metaTitle! : (name.map { ($0 as NSString).deletingPathExtension } ?? String(localized: "Без названия")),
                authors: creator?.isEmpty == false ? [creator!] : [],
                language: TextDocument.language(of: chapters.map(\.node.plainText).joined(separator: " "))
            ),
            chapters: chapters
        )
    }
}
