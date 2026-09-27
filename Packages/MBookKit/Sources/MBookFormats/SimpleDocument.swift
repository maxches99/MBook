import CoreGraphics
import Foundation
import MBookDomain

/// Книга из готовых глав: так устроены все «простые» форматы — TXT, HTML,
/// Markdown, RTF, DOCX, ODT, MOBI, комиксы. Разбираются целиком при открытии
/// (файлы небольшие), дальше — тот же движок, что у EPUB и FB2.
public final class SimpleDocument: BookDocument {
    public struct Chapter: Sendable {
        public var title: String?
        public var node: DocumentNode

        public init(title: String?, node: DocumentNode) {
            self.title = title
            self.node = node
        }
    }

    public let metadata: BookMetadata
    public let spine: [SpineItem]
    public let toc: [TOCEntry]
    public let footnotes: [String: DocumentNode]
    public let coverData: Data?
    private let chapters: [Chapter]
    private let resources: [String: Data]
    /// Файл исходника → глава: цели внутренних ссылок «файл#якорь» (MOBI KF8).
    private let chapterByPath: [String: Int]

    /// `toc` — готовое оглавление из самого файла (NCX в KF8); без него —
    /// по названиям глав.
    public init(
        metadata: BookMetadata, chapters: [Chapter], resources: [String: Data] = [:], coverData: Data? = nil,
        toc: [TOCEntry]? = nil, chapterByPath: [String: Int] = [:], footnotes: [String: DocumentNode] = [:]
    ) throws {
        guard !chapters.isEmpty else { throw BookError.corrupted(String(localized: "в файле нет текста")) }
        self.metadata = metadata
        self.chapters = chapters
        self.resources = resources
        self.coverData = coverData
        self.chapterByPath = chapterByPath
        self.footnotes = footnotes
        spine = chapters.enumerated().map { index, chapter in
            SpineItem(id: "chapter-\(index)", index: index, characterCount: max(chapter.node.plainText.count, 1))
        }
        // Оглавление — только у глав с названием; если названий нет ни у одной,
        // а глав несколько, — «Часть N».
        let titled = chapters.enumerated().filter { $0.element.title != nil }
        if let toc, !toc.isEmpty {
            self.toc = toc
        } else if titled.isEmpty, chapters.count > 1 {
            self.toc = chapters.indices.map { TOCEntry(title: String(localized: "Часть \($0 + 1)"), spineIndex: $0) }
        } else {
            self.toc = titled.map { TOCEntry(title: $0.element.title ?? "", spineIndex: $0.offset) }
        }
    }

    public func content(of item: SpineItem) async throws -> DocumentNode {
        guard chapters.indices.contains(item.index) else { throw BookError.corrupted("глава \(item.index) отсутствует") }
        return chapters[item.index].node
    }

    public func resource(_ ref: ResourceRef) async throws -> Data {
        guard let data = resources[ref.identifier] else { throw BookError.resourceMissing(ref.identifier) }
        return data
    }

    /// «файл#якорь» → глава; работает, только если формат сообщил свои файлы.
    public func resolveLink(_ target: String) -> LinkLocation? {
        let parts = target.split(separator: "#", maxSplits: 1)
        guard let path = parts.first, let index = chapterByPath[String(path)] else { return nil }
        return LinkLocation(spineIndex: index, anchor: parts.count > 1 ? String(parts[1]) : nil)
    }

    // MARK: - Сборка

    static func paragraph(_ text: String) -> DocumentNode {
        .block(.paragraph, attrs: NodeAttributes(style: firstLineStyle), children: [.text(text)])
    }

    static func heading(_ text: String, level: Int = 1) -> DocumentNode {
        .block(.heading(level: level), attrs: NodeAttributes(), children: [.text(text)])
    }

    static func section(_ children: [DocumentNode]) -> DocumentNode {
        .block(.section(id: nil), attrs: NodeAttributes(), children: children)
    }

    /// Красная строка, как у абзацев FB2: простые форматы её не задают.
    static let firstLineStyle: ComputedStyle = {
        var style = ComputedStyle()
        style.firstLineIndent = 1.5
        return style
    }()
}

/// Текст из байтов неизвестной кодировки: BOM, затем UTF-8, затем cp1251
/// (русские TXT из нулевых), затем Latin-1 — он декодирует что угодно.
public enum TextDecoding {
    public static func decode(_ data: Data) -> String {
        if data.starts(with: [0xEF, 0xBB, 0xBF]) { return String(decoding: data.dropFirst(3), as: UTF8.self) }
        if data.starts(with: [0xFF, 0xFE]) { return String(data: data, encoding: .utf16LittleEndian) ?? "" }
        if data.starts(with: [0xFE, 0xFF]) { return String(data: data, encoding: .utf16BigEndian) ?? "" }
        if let utf8 = String(data: data, encoding: .utf8) { return utf8 }
        let cp1251 = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.windowsCyrillic.rawValue)))
        if let text = String(data: data, encoding: cp1251) { return text }
        return String(data: data, encoding: .isoLatin1) ?? ""
    }
}
