import Foundation
import SQLite3

/// Библиотека Calibre: `metadata.db` (SQLite) и папки книг рядом с ним.
/// Читаем только то, что нужно полке, — и ничего в ней не меняем.
public struct CalibreLibrary: Sendable {
    public struct Book: Sendable, Hashable, Identifiable {
        public let id: Int
        public let title: String
        public let authors: [String]
        public let series: String?
        public let seriesIndex: Double?
        public let tags: [String]
        public let comment: String?
        public let language: String?
        /// Файл, который возьмём: EPUB, иначе FB2.
        public let file: URL
        public let cover: URL?
    }

    public enum CalibreError: LocalizedError {
        case noDatabase
        case sqlite(String)

        public var errorDescription: String? {
            switch self {
            case .noDatabase: String(localized: "В этой папке нет metadata.db — выберите корневую папку библиотеки Calibre.")
            case .sqlite(let message): String(localized: "Не читается база Calibre: \(message)")
            }
        }
    }

    public let root: URL

    public init(root: URL) {
        self.root = root
    }

    /// Книги библиотеки в форматах, которые читалка открывает.
    public func books() throws -> [Book] {
        let path = root.appendingPathComponent("metadata.db").path
        guard FileManager.default.fileExists(atPath: path) else { throw CalibreError.noDatabase }
        var db: OpaquePointer?
        // Только чтение и без блокировок: Calibre может быть открыт прямо сейчас.
        guard sqlite3_open_v2("file:\(path)?immutable=1", &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK, let db else {
            throw CalibreError.sqlite(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_close(db) }

        func rows(_ sql: String) throws -> [[String?]] {
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
                throw CalibreError.sqlite(String(cString: sqlite3_errmsg(db)))
            }
            defer { sqlite3_finalize(statement) }
            var result: [[String?]] = []
            let columns = sqlite3_column_count(statement)
            while sqlite3_step(statement) == SQLITE_ROW {
                result.append((0..<columns).map { column in
                    sqlite3_column_text(statement, column).map { String(cString: $0) }
                })
            }
            return result
        }

        func grouped(_ sql: String) throws -> [Int: [String]] {
            var result: [Int: [String]] = [:]
            for row in try rows(sql) {
                guard let book = row[0].flatMap(Int.init), let value = row[1] else { continue }
                result[book, default: []].append(value)
            }
            return result
        }

        let authors = try grouped("SELECT l.book, a.name FROM books_authors_link l JOIN authors a ON a.id = l.author ORDER BY l.id")
        let series = try grouped("SELECT l.book, s.name FROM books_series_link l JOIN series s ON s.id = l.series")
        let tags = try grouped("SELECT l.book, t.name FROM books_tags_link l JOIN tags t ON t.id = l.tag")
        let comments = try grouped("SELECT book, text FROM comments")
        let languages = (try? grouped("SELECT l.book, g.lang_code FROM books_languages_link l JOIN languages g ON g.id = l.lang_code ORDER BY l.item_order")) ?? [:]
        let formats = try grouped("SELECT book, format || '|' || name FROM data")

        return try rows("SELECT id, title, series_index, path, has_cover FROM books ORDER BY id").compactMap { row in
            guard let id = row[0].flatMap(Int.init), let title = row[1], let folder = row[3] else { return nil }
            let available = (formats[id] ?? []).map { $0.split(separator: "|", maxSplits: 1).map(String.init) }
            guard let pick = ["EPUB", "FB2", "FBZ"].lazy.compactMap({ wanted in available.first { $0.first == wanted } }).first,
                  pick.count == 2 else { return nil }
            let directory = root.appendingPathComponent(folder, isDirectory: true)
            let file = directory.appendingPathComponent("\(pick[1]).\(pick[0].lowercased())")
            let cover = row[4] == "1" ? directory.appendingPathComponent("cover.jpg") : nil
            let seriesName = series[id]?.first
            return Book(
                id: id, title: title, authors: authors[id] ?? [],
                series: seriesName, seriesIndex: seriesName == nil ? nil : row[2].flatMap(Double.init),
                tags: tags[id] ?? [], comment: comments[id]?.first.map(Self.plainText),
                language: languages[id]?.first.map(Self.shortLanguage), file: file, cover: cover
            )
        }
    }

    /// Аннотация Calibre — HTML: абзацы в переводы строк, теги прочь.
    static func plainText(_ html: String) -> String {
        html.replacingOccurrences(of: #"</p>|<br\s*/?>"#, with: "\n", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: #"\n{3,}"#, with: "\n\n", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Calibre хранит языки трёхбуквенными кодами: «rus» → «ru».
    static func shortLanguage(_ code: String) -> String {
        ["rus": "ru", "eng": "en", "ukr": "uk", "deu": "de", "ger": "de", "fra": "fr", "fre": "fr", "spa": "es", "ita": "it",
         "pol": "pl", "bel": "be", "jpn": "ja", "zho": "zh", "chi": "zh"][code.lowercased()] ?? code
    }
}

extension LibraryStore {
    public struct CalibreReport: Sendable {
        public var imported = 0
        public var duplicates = 0
        public var failures: [String] = []
    }

    /// Книги Calibre — на полку с метаданными Calibre (они обычно лучше, чем в
    /// файле). Теги — коллекциями, если просят.
    public func importCalibre(
        _ books: [CalibreLibrary.Book], tagsAsCollections: Bool,
        progress: @Sendable (Int) async -> Void = { _ in }
    ) async -> CalibreReport {
        var report = CalibreReport()
        var tagMembers: [String: [UUID]] = [:]
        for (number, book) in books.enumerated() {
            await progress(number)
            do {
                let result = try await importBook(from: book.file)
                let record: BookRecord
                switch result {
                case .imported(let new):
                    record = new
                    report.imported += 1
                case .duplicate(let existing):
                    record = existing
                    report.duplicates += 1
                }
                var edited = record
                edited.title = book.title
                if !book.authors.isEmpty { edited.authors = book.authors }
                edited.series = book.series ?? record.series
                edited.seriesIndex = book.seriesIndex ?? record.seriesIndex
                edited.annotation = book.comment ?? record.annotation
                edited.language = book.language ?? record.language
                try await update(edited)
                if case .imported = result, let cover = book.cover, let data = try? Data(contentsOf: cover) {
                    try? await setCover(bookID: record.id, data: data)
                }
                for tag in book.tags { tagMembers[tag, default: []].append(record.id) }
            } catch {
                report.failures.append("\(book.title): \(error.localizedDescription)")
            }
        }
        if tagsAsCollections {
            let existing = collections()
            for (tag, ids) in tagMembers.sorted(by: { $0.key < $1.key }) {
                if let collection = existing.first(where: { $0.name == tag }) {
                    for id in ids where !collection.bookIDs.contains(id) { try? setBook(id, in: collection.id, member: true) }
                } else {
                    try? createCollection(named: tag, with: ids)
                }
            }
        }
        return report
    }
}
