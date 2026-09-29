import Foundation
import MBookDomain
import MBookFormatEPUB

/// Файл «книга с заметками» — `.mbookshare` (ADR-063): ZIP без сжатия с тремя
/// частями — `manifest.json` (кто, какая книга, из каких она глав), `notes.json`
/// (цитаты, закладки, рукописные заметки) и `book/<файл>` (сама книга, необязательно).
///
/// Заметки привязаны к тексту, а не к страницам: у каждой есть смещение в главе (как
/// в ADR-014 и ADR-054), сам текст цитаты и кусок текста до и после неё. У получателя
/// файл книги может оказаться другим — другой формат, другая редакция (ADR-048), другая
/// нарезка на главы (ADR-061); тогда место находится по тексту, а размеры глав из
/// манифеста нужны, чтобы прикинуть его по доле книги, если текст не нашёлся.
public struct SharePackage: Sendable {
    public static let fileExtension = "mbookshare"
    public static let typeIdentifier = "com.maxchesnikov.mbook.share"
    /// Версия формата: новее известной — файл читается «как получится», а если
    /// без чего-то важного нельзя — честная ошибка.
    public static let formatVersion = 1

    public struct Manifest: Codable, Hashable, Sendable {
        public var format: Int
        /// Идентификатор присылки: тот же файл, открытый дважды, слой не удваивает.
        public var id: UUID
        public var senderID: UUID?
        public var senderName: String?
        public var createdAt: Date
        public var title: String
        public var authors: [String]
        /// SHA-256 файла книги у отправителя: равен — та же книга, смещения верны как есть.
        public var contentHash: String
        /// Как назывался файл книги; по расширению определяется формат.
        public var bookFileName: String
        public var hasBook: Bool
        public var spineVersion: Int?
        /// Длины глав в знаках текста — для прикидки места по доле книги.
        public var chapterSizes: [Int]
        public var language: String?
        public var isbn: String?

        public init(
            format: Int = SharePackage.formatVersion, id: UUID = UUID(), senderID: UUID? = nil, senderName: String? = nil,
            createdAt: Date = Date(), title: String, authors: [String], contentHash: String, bookFileName: String,
            hasBook: Bool, spineVersion: Int? = nil, chapterSizes: [Int] = [], language: String? = nil, isbn: String? = nil
        ) {
            self.format = format
            self.id = id
            self.senderID = senderID
            self.senderName = senderName
            self.createdAt = createdAt
            self.title = title
            self.authors = authors
            self.contentHash = contentHash
            self.bookFileName = bookFileName
            self.hasBook = hasBook
            self.spineVersion = spineVersion
            self.chapterSizes = chapterSizes
            self.language = language
            self.isbn = isbn
        }
    }

    /// Кусок текста рядом с якорем: по нему выбирается нужное из нескольких
    /// одинаковых мест, когда цитату ищут по тексту в другой книге.
    public struct Context: Codable, Hashable, Sendable {
        public var before: String
        public var after: String

        public init(before: String, after: String) {
            self.before = before
            self.after = after
        }
    }

    public struct Notes: Codable, Hashable, Sendable {
        public var highlights: [Highlight]
        public var bookmarks: [Bookmark]
        public var inks: [InkNote]
        /// Окружение якорей: цитата, закладка или рукописная заметка → текст до и после.
        public var contexts: [UUID: Context]

        public init(highlights: [Highlight] = [], bookmarks: [Bookmark] = [], inks: [InkNote] = [], contexts: [UUID: Context] = [:]) {
            self.highlights = highlights
            self.bookmarks = bookmarks
            self.inks = inks
            self.contexts = contexts
        }

        public var count: Int { highlights.count + bookmarks.count + inks.count }
    }

    public var manifest: Manifest
    public var notes: Notes
    public var book: Data?

    public init(manifest: Manifest, notes: Notes, book: Data?) {
        self.manifest = manifest
        self.notes = notes
        self.book = book
    }

    public enum PackageError: LocalizedError {
        case notAPackage
        case newerFormat

        public var errorDescription: String? {
            switch self {
            case .notAPackage: String(localized: "Это не файл «книга с заметками».")
            case .newerFormat: String(localized: "Файл сделан более новой версией MBook. Обновите приложение, чтобы открыть его.")
            }
        }
    }

    public static func isPackage(_ url: URL) -> Bool {
        url.pathExtension.lowercased() == fileExtension
    }

    // MARK: - Запись и чтение

    private static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }

    private static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    public func data() throws -> Data {
        var zip = ZIPWriter()
        zip.add("manifest.json", try Self.encoder().encode(manifest))
        zip.add("notes.json", try Self.encoder().encode(notes))
        if let book {
            zip.add("book/" + Self.safeName(manifest.bookFileName), book)
        }
        return zip.finish()
    }

    public init(data: Data) throws {
        guard let archive = try? ZIPArchive(data: data), archive.contains("manifest.json"), archive.contains("notes.json") else {
            throw PackageError.notAPackage
        }
        let decoder = Self.decoder()
        guard let manifest = try? decoder.decode(Manifest.self, from: archive.data(for: "manifest.json")) else {
            throw PackageError.notAPackage
        }
        guard manifest.format <= Self.formatVersion else { throw PackageError.newerFormat }
        guard let notes = try? decoder.decode(Notes.self, from: archive.data(for: "notes.json")) else {
            throw PackageError.notAPackage
        }
        self.manifest = manifest
        self.notes = notes
        let name = "book/" + Self.safeName(manifest.bookFileName)
        book = manifest.hasBook && archive.contains(name) ? try archive.data(for: name) : nil
    }

    public init(contentsOf url: URL) throws {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        try self.init(data: try Data(contentsOf: url, options: .mappedIfSafe))
    }

    /// Имя файла без путей и служебных знаков: оно становится частью пути в архиве.
    public static func safeName(_ name: String) -> String {
        let cleaned = name.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_")
        return cleaned.isEmpty ? "book" : cleaned
    }

    /// Имя файла для «Поделиться»: «Название.mbookshare».
    public static func fileName(for title: String) -> String {
        let forbidden = CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters)
        let cleaned = title.components(separatedBy: forbidden).joined(separator: " ")
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return String(cleaned.prefix(80)).trimmingCharacters(in: .whitespaces).nonEmpty(or: "MBook") + "." + fileExtension
    }
}

extension String {
    fileprivate func nonEmpty(or fallback: String) -> String { isEmpty ? fallback : self }
}

extension BookVersions {
    /// Книга на полке, которой соответствует присланная: тот же файл (по хешу), а если
    /// такого нет — та же книга в другом файле или версии (название и фамилия автора,
    /// как в «Дубликатах»; при наличии текста — ещё и сходство текста, ADR-048).
    /// `texts` — главы присланной книги простым текстом; без них (файл только с
    /// заметками) берётся самая недавняя с тем же названием и автором.
    public static func shelfMatch(
        title: String, authors: [String], contentHash: String, texts: [String]?, in store: LibraryStore
    ) async -> (book: BookRecord, relation: VersionRelation?)? {
        let books = await store.books().filter { !$0.format.isAudio }
        if let same = books.first(where: { $0.contentHash == contentHash }) { return (same, .same) }
        let probe = BookRecord(title: title, authors: authors, format: .epub, fileName: "", fileSize: 0, contentHash: "", hasCover: false)
        let key = Duplicates.key(probe)
        let candidates = books.filter { Duplicates.key($0) == key }
        guard !candidates.isEmpty else { return nil }
        guard let texts else { return (candidates[0], nil) }
        var best: (book: BookRecord, relation: VersionRelation)?
        for candidate in candidates {
            guard let document = try? await store.open(candidate),
                  let relation = compare(old: await chapterTexts(document), new: texts) else { continue }
            if best.map({ rank(relation) > rank($0.relation) }) ?? true { best = (candidate, relation) }
        }
        return best.map { ($0.book, $0.relation) }
    }
}
