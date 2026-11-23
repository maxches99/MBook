import Foundation
import MBookDomain
import MBookFormatEPUB

/// «Склеить файлы в одну книгу» (ADR-085): несколько TXT, Markdown, DOCX —
/// одна книга EPUB, файл — глава. Результат — настоящий файл: он ложится на полку,
/// синхронизируется и отдаётся через «Поделиться», как любая книга.
public enum BookConcatenation {
    /// Что можно склеивать: простые текстовые форматы, где файл — кусок одной книги.
    public static let formats: Set<BookFormat> = [.txt, .md, .docx, .rtf, .odt, .html, .doc]

    public struct Part: Sendable {
        public var title: String
        public var document: any BookDocument

        public init(title: String, document: any BookDocument) {
            self.title = title
            self.document = document
        }
    }

    /// Естественный порядок имён: «Глава 2» раньше «Глава 10».
    public static func naturalOrder(_ urls: [URL]) -> [URL] {
        urls.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    /// Название главы по имени файла: без расширения, подчёркивания — пробелы.
    public static func title(for url: URL) -> String {
        let name = url.deletingPathExtension().lastPathComponent.replacingOccurrences(of: "_", with: " ")
        return name.trimmingCharacters(in: .whitespaces).isEmpty ? url.lastPathComponent : name
    }

    /// Общее начало имён — название книги по умолчанию: «Роман — 01», «Роман — 02» → «Роман».
    public static func suggestedTitle(_ urls: [URL]) -> String {
        let names = urls.map(title(for:))
        guard var prefix = names.first else { return String(localized: "Без названия") }
        for name in names.dropFirst() {
            while !name.hasPrefix(prefix) { prefix.removeLast() }
        }
        let trimmed = prefix.trimmingCharacters(in: CharacterSet.whitespaces.union(.punctuationCharacters).union(.decimalDigits))
        return trimmed.count >= 3 ? trimmed : (names.first ?? String(localized: "Без названия"))
    }

    /// EPUB из частей: глава на файл, картинки DOCX — внутри.
    public static func epub(title: String, author: String?, language: String? = nil, parts: [Part]) async throws -> Data {
        guard !parts.isEmpty else { throw BookError.corrupted(String(localized: "нет файлов")) }
        let identity = parts.map { "\($0.title):\($0.document.spine.map(\.characterCount).reduce(0, +))" }.joined(separator: "|")
        var writer = EPUBWriter(identifier: "urn:mbook:merged:\(fnv(title + "|" + identity))", title: title)
        writer.authors = author.map { [$0] }?.filter { !$0.isEmpty } ?? []
        writer.language = language ?? parts.first?.document.metadata.language ?? "ru"
        for part in parts {
            var serializer = Serializer(document: part.document, resourceBase: writer.resources.count)
            var body = ""
            var nodes: [DocumentNode] = []
            for item in part.document.spine {
                if let node = try? await part.document.content(of: item) { nodes.append(node) }
            }
            // Заголовок файла — если файл сам не начинается с заголовка.
            if !startsWithHeading(nodes) { body += "<h1>\(EPUBWriter.escape(part.title))</h1>\n" }
            for node in nodes { body += await serializer.xhtml(node) }
            writer.resources += serializer.resources
            writer.chapters.append(.init(title: part.title, body: body))
        }
        return writer.data()
    }

    static func startsWithHeading(_ nodes: [DocumentNode]) -> Bool {
        var current = nodes.first
        while let node = current {
            switch node {
            case .block(.heading, _, _): return true
            case let .block(.section, _, children): current = children.first
            default: return false
            }
        }
        return false
    }

    static func fnv(_ text: String) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in text.utf8 { hash = (hash ^ UInt64(byte)) &* 0x100_0000_01b3 }
        return String(hash, radix: 16)
    }

    /// Дерево документа → XHTML главы. Внутренние ссылки и якоря не переносятся:
    /// между файлами они всё равно никуда не вели.
    struct Serializer {
        let document: any BookDocument
        let resourceBase: Int
        var resources: [EPUBWriter.Resource] = []
        private var images: [String: String] = [:]

        init(document: any BookDocument, resourceBase: Int) {
            self.document = document
            self.resourceBase = resourceBase
        }

        mutating func xhtml(_ node: DocumentNode) async -> String {
            switch node {
            case let .text(text):
                return EPUBWriter.escape(text)
            case .rule:
                return "<hr/>\n"
            case let .math(formula):
                return EPUBWriter.escape(formula.text)
            case let .image(ref, alt, _):
                guard let path = await image(ref) else { return "" }
                return "<img src=\"../\(path)\" alt=\"\(EPUBWriter.escape(alt ?? ""))\"/>"
            case let .inline(kind, children):
                let inner = await join(children)
                switch kind {
                case .emphasis: return "<em>\(inner)</em>"
                case .strong: return "<strong>\(inner)</strong>"
                case .strikethrough: return "<s>\(inner)</s>"
                case .underline: return "<u>\(inner)</u>"
                case .code: return "<code>\(inner)</code>"
                case .subscriptText: return "<sub>\(inner)</sub>"
                case .superscriptText: return "<sup>\(inner)</sup>"
                case .smallCaps(let all):
                    return "<span style=\"font-variant-caps: \(all ? "all-small-caps" : "small-caps")\">\(inner)</span>"
                case .fontScale(let scale):
                    return "<span style=\"font-size: \(String(format: "%.2f", scale))em\">\(inner)</span>"
                case let .link(.external(url)): return "<a href=\"\(EPUBWriter.escape(url.absoluteString))\">\(inner)</a>"
                case .link, .footnote, .anchor: return inner
                }
            case let .block(kind, attrs, children):
                let inner = await join(children)
                let style = attrs.style.alignment == .center ? " style=\"text-align: center\"" : ""
                switch kind {
                case .paragraph: return "<p\(style)>\(inner)</p>\n"
                case let .heading(level): return "<h\(min(level + 1, 6))\(style)>\(inner)</h\(min(level + 1, 6))>\n"
                case .blockquote: return "<blockquote>\n\(inner)</blockquote>\n"
                case .epigraph: return "<blockquote class=\"epigraph\">\n\(inner)</blockquote>\n"
                case .poem: return "<div class=\"poem\">\n\(inner)</div>\n"
                case .verse: return "<p class=\"verse\">\(inner)</p>\n"
                case let .list(ordered): return ordered ? "<ol>\n\(inner)</ol>\n" : "<ul>\n\(inner)</ul>\n"
                case .listItem: return "<li>\(inner)</li>\n"
                case .codeBlock: return "<pre>\(inner)</pre>\n"
                case .figure: return "<figure>\(inner)</figure>\n"
                case .section: return "<section>\n\(inner)</section>\n"
                case .table: return "<table>\n\(inner)</table>\n"
                case .tableRow: return "<tr>\(inner)</tr>\n"
                case let .tableCell(header): return header ? "<th>\(inner)</th>" : "<td>\(inner)</td>"
                }
            }
        }

        private mutating func join(_ nodes: [DocumentNode]) async -> String {
            var result = ""
            for node in nodes { result += await xhtml(node) }
            return result
        }

        private mutating func image(_ ref: ResourceRef) async -> String? {
            if let path = images[ref.identifier] { return path }
            guard let data = try? await document.resource(ref), let type = ArticleBook.imageType(data) else { return nil }
            let path = "images/\(resourceBase + resources.count + 1).\(type.fileExtension)"
            resources.append(.init(path: path, data: data, mediaType: type.mediaType))
            images[ref.identifier] = path
            return path
        }
    }
}
