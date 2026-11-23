import CoreGraphics
import Foundation

public enum BookFormat: String, Sendable, Codable, CaseIterable {
    case epub, fb2
    case txt, html, md, rtf, docx, odt, mobi, cbz, pdf
    case doc
    /// Комиксы в RAR, 7z и tar — через системный libarchive.
    case cbr, cb7, cbt
    /// Аудиокнига: M4B/M4A/MP3 одним файлом или папка файлов (ADR про аудиокниги).
    /// Не документ: её не верстают, не ищут по ней и не собирают «Имена».
    case audio
    case djvu

    /// Расширения файлов, которые читалка берёт.
    public static let fileExtensions: Set<String> = Set([
        "epub", "fb2", "fbz", "txt", "text", "html", "htm", "xhtml", "md", "markdown", "rtf", "docx", "odt",
        "doc",
        "mobi", "azw", "azw3", "prc", "cbz", "pdf", "djvu", "djv",
        "cbr", "cb7", "cbt",
    ]).union(audioExtensions)

    /// Звуковые файлы аудиокниг.
    public static let audioExtensions: Set<String> = ["m4b", "m4a", "mp3", "aac"]

    public static func isAudioFile(_ url: URL) -> Bool { audioExtensions.contains(url.pathExtension.lowercased()) }

    public var isAudio: Bool { self == .audio }

    /// Книга ли это по имени файла — включая архив с книгой: «.fb2.zip», «.txt.zip», «.epub.rar».
    public static func isBookFile(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        if fileExtensions.contains(ext) { return true }
        return ["zip", "rar", "7z"].contains(ext) && fileExtensions.contains(url.deletingPathExtension().pathExtension.lowercased())
    }

    public var title: String {
        switch self {
        case .md: "Markdown"
        case .mobi: "MOBI/AZW3"
        case .audio: String(localized: "Аудиокнига")
        case .djvu: "DjVu"
        default: rawValue.uppercased()
        }
    }
}

public struct BookMetadata: Sendable, Codable, Equatable {
    public var title: String
    public var authors: [String]
    public var series: String?
    public var seriesIndex: Double?
    public var language: String?
    public var annotation: String?
    public var isDRMProtected: Bool
    /// ISBN издания, если книга его называет, — для «Хочу прочитать» и импорта истории.
    public var isbn: String?
    /// Идентификатор самой книги: `unique-identifier` EPUB, `document-info/id` FB2.
    /// Одна книга, скачанная дважды из того же места, узнаётся по нему (ADR-077).
    public var identifier: String?
    /// DOI работы из метаданных файла (EPUB `dc:identifier` вида `doi:…`, ADR-118).
    public var doi: String?

    public init(
        title: String,
        authors: [String] = [],
        series: String? = nil,
        seriesIndex: Double? = nil,
        language: String? = nil,
        annotation: String? = nil,
        isDRMProtected: Bool = false,
        isbn: String? = nil,
        identifier: String? = nil
    ) {
        self.title = title
        self.authors = authors
        self.series = series
        self.seriesIndex = seriesIndex
        self.language = language
        self.annotation = annotation
        self.isDRMProtected = isDRMProtected
        self.isbn = isbn
        self.identifier = identifier
    }
}

public struct SpineItem: Sendable, Identifiable, Equatable {
    public let id: String
    public let index: Int
    public var characterCount: Int
    /// В основном потоке чтения. `false` — `linear="no"` EPUB: обложка, файл примечаний,
    /// колофон; при чтении подряд такую главу пропускают, открывают по ссылке.
    public var isLinear: Bool

    public init(id: String, index: Int, characterCount: Int = 0, isLinear: Bool = true) {
        self.id = id
        self.index = index
        self.characterCount = characterCount
        self.isLinear = isLinear
    }
}

extension Array where Element == SpineItem {
    /// Глава, с которой открывается новая книга: первая в основном потоке.
    public var firstReadingIndex: Int { firstIndex(where: \.isLinear) ?? 0 }

    /// Следующая глава при чтении подряд. Из главы основного потока — следующая в нём:
    /// главы вне потока пропускаются. Из главы вне потока (пришли по ссылке или из
    /// оглавления) — соседняя: так дочитывают файл примечаний из нескольких частей.
    /// Номера глав не меняются — позиции и закладки у открытых книг на месте.
    public func readingIndex(after index: Int) -> Int? {
        guard indices.contains(index) else { return nil }
        guard self[index].isLinear else { return index + 1 < count ? index + 1 : nil }
        return (index + 1 ..< count).first { self[$0].isLinear }
    }

    /// Предыдущая глава при чтении подряд — по тому же правилу, что `readingIndex(after:)`.
    public func readingIndex(before index: Int) -> Int? {
        guard indices.contains(index) else { return nil }
        guard self[index].isLinear else { return index > 0 ? index - 1 : nil }
        return (0 ..< index).last { self[$0].isLinear }
    }
}

public struct TOCEntry: Sendable, Identifiable, Equatable {
    public let id: String
    public let title: String
    public let spineIndex: Int
    public let anchor: String?
    public let level: Int
    public let children: [TOCEntry]

    public init(
        id: String = UUID().uuidString,
        title: String,
        spineIndex: Int,
        anchor: String? = nil,
        level: Int = 0,
        children: [TOCEntry] = []
    ) {
        self.id = id
        self.title = title
        self.spineIndex = spineIndex
        self.anchor = anchor
        self.level = level
        self.children = children
    }
}

/// Документ книги. Главы разбираются лениво: разворачивать всю книгу в память нельзя.
/// Как книга раскладывается на экран. Фиксированная вёрстка (EPUB 3
/// `rendition:layout pre-paginated`) — комиксы, детские и иллюстрированные книги:
/// каждая глава — готовая страница-макет, её не верстают, а масштабируют.
public enum BookLayout: Sendable, Equatable {
    case reflowable
    /// Размер страницы-макета по умолчанию (`rendition:viewport` или первая страница).
    case fixed(pageSize: CGSize?, spread: Bool)

    public var isFixed: Bool { if case .fixed = self { true } else { false } }
}

/// В какую сторону листается книга: манга и японские/арабские книги-макеты —
/// справа налево (ComicInfo `Manga=YesAndRightToLeft`, EPUB `page-progression-direction`).
public enum PageProgression: String, Sendable, Codable {
    case leftToRight, rightToLeft
}

public protocol BookDocument: Sendable {
    var metadata: BookMetadata { get }
    var layout: BookLayout { get }
    var pageProgression: PageProgression { get }
    var spine: [SpineItem] { get }
    var toc: [TOCEntry] { get }
    var footnotes: [String: DocumentNode] { get }

    func content(of item: SpineItem) async throws -> DocumentNode
    func resource(_ ref: ResourceRef) async throws -> Data
    /// Содержимое сноски по идентификатору из `InlineKind.footnote`.
    func footnote(_ id: String) async -> DocumentNode?
    /// Несколько сносок сразу — для сносок внизу страницы (ADR-084): глава
    /// просит все свои сноски разом. Ненайденных в ответе нет.
    func footnotes(_ ids: [String]) async -> [String: DocumentNode]
    /// Глава и якорь для цели из `LinkTarget.internalAnchor`; nil — цель вне книги.
    func resolveLink(_ target: String) -> LinkLocation?
    /// Схема нарезки на главы: растёт, когда тот же файл режется на spine иначе,
    /// и сохранённые места (глава + смещение) надо переносить (ADR-061). 1 — исходная.
    var spineVersion: Int { get }
}

extension BookDocument {
    public var layout: BookLayout { .reflowable }
    public var pageProgression: PageProgression { .leftToRight }
    public func footnote(_ id: String) async -> DocumentNode? { footnotes[id] }
    public func footnotes(_ ids: [String]) async -> [String: DocumentNode] {
        var result: [String: DocumentNode] = [:]
        for id in ids where result[id] == nil {
            if let node = await footnote(id) { result[id] = node }
        }
        return result
    }
    public func resolveLink(_ target: String) -> LinkLocation? { nil }
    public var spineVersion: Int { 1 }
}

/// Позиция чтения: якорь, а не номер страницы (ARCHITECTURE §5).
public struct ReadingLocator: Codable, Hashable, Sendable {
    public static let normalizerVersion = 1

    public var spineIndex: Int
    public var characterOffset: Int
    public var elementID: String?
    public var progression: Double
    public var normalizerVersion: Int

    public init(
        spineIndex: Int,
        characterOffset: Int,
        elementID: String? = nil,
        progression: Double = 0,
        normalizerVersion: Int = ReadingLocator.normalizerVersion
    ) {
        self.spineIndex = spineIndex
        self.characterOffset = characterOffset
        self.elementID = elementID
        self.progression = progression
        self.normalizerVersion = normalizerVersion
    }

    public static let start = ReadingLocator(spineIndex: 0, characterOffset: 0)
}

public enum BookError: Error, Sendable, LocalizedError {
    case unsupportedFormat(String)
    case corrupted(String)
    case drmProtected
    case resourceMissing(String)

    public var errorDescription: String? {
        switch self {
        case .unsupportedFormat(let detail): String(localized: "Формат не поддерживается: \(detail)")
        case .corrupted(let detail): String(localized: "Файл повреждён: \(detail)")
        case .drmProtected: String(localized: "Книга защищена DRM")
        case .resourceMissing(let name): String(localized: "Ресурс не найден: \(name)")
        }
    }
}
