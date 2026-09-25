import Foundation
import SQLite3
import Testing
@testable import MBookLibrary

@Suite("Импорт из Calibre")
struct CalibreTests {
    /// Маленькая библиотека в раскладке Calibre: две книги, одна только в PDF.
    static func makeLibrary(at root: URL) throws {
        let folder = root.appendingPathComponent("Frank Herbert/Dune (1)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: CorpusTests.directory.appendingPathComponent("epub-basic.epub"),
                                         to: folder.appendingPathComponent("Dune - Frank Herbert.epub"))
        try Data([0xFF, 0xD8, 0xFF, 0xE0]).write(to: folder.appendingPathComponent("cover.jpg"))
        var db: OpaquePointer?
        sqlite3_open(root.appendingPathComponent("metadata.db").path, &db)
        defer { sqlite3_close(db) }
        let sql = """
        CREATE TABLE books (id INTEGER PRIMARY KEY, title TEXT, series_index REAL, path TEXT, has_cover BOOL);
        CREATE TABLE authors (id INTEGER PRIMARY KEY, name TEXT);
        CREATE TABLE books_authors_link (id INTEGER PRIMARY KEY, book INTEGER, author INTEGER);
        CREATE TABLE series (id INTEGER PRIMARY KEY, name TEXT);
        CREATE TABLE books_series_link (id INTEGER PRIMARY KEY, book INTEGER, series INTEGER);
        CREATE TABLE tags (id INTEGER PRIMARY KEY, name TEXT);
        CREATE TABLE books_tags_link (id INTEGER PRIMARY KEY, book INTEGER, tag INTEGER);
        CREATE TABLE comments (id INTEGER PRIMARY KEY, book INTEGER, text TEXT);
        CREATE TABLE languages (id INTEGER PRIMARY KEY, lang_code TEXT);
        CREATE TABLE books_languages_link (id INTEGER PRIMARY KEY, book INTEGER, lang_code INTEGER, item_order INTEGER);
        CREATE TABLE data (id INTEGER PRIMARY KEY, book INTEGER, format TEXT, uncompressed_size INTEGER, name TEXT);
        INSERT INTO books VALUES (1, 'Дюна', 1.0, 'Frank Herbert/Dune (1)', 1), (2, 'Только PDF', 1.0, 'X/Y (2)', 0);
        INSERT INTO authors VALUES (1, 'Фрэнк Герберт');
        INSERT INTO books_authors_link VALUES (1, 1, 1);
        INSERT INTO series VALUES (1, 'Хроники Дюны');
        INSERT INTO books_series_link VALUES (1, 1, 1);
        INSERT INTO tags VALUES (1, 'Фантастика'), (2, 'Классика');
        INSERT INTO books_tags_link VALUES (1, 1, 1), (2, 1, 2);
        INSERT INTO comments VALUES (1, 1, '<p>Пустынная планета.</p><p>Пряность &amp; черви.</p>');
        INSERT INTO languages VALUES (1, 'rus');
        INSERT INTO books_languages_link VALUES (1, 1, 1, 0);
        INSERT INTO data VALUES (1, 1, 'EPUB', 100, 'Dune - Frank Herbert'), (2, 2, 'PDF', 100, 'only');
        """
        #expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
    }

    @Test("Книги, метаданные и обложка из Calibre, теги — коллекциями")
    func importLibrary() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("calibre-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try Self.makeLibrary(at: root.appendingPathComponent("Calibre Library"))

        let books = try CalibreLibrary(root: root.appendingPathComponent("Calibre Library")).books()
        #expect(books.map(\.title) == ["Дюна"], "книга только в PDF пропускается")
        let dune = try #require(books.first)
        #expect(dune.authors == ["Фрэнк Герберт"])
        #expect(dune.series == "Хроники Дюны" && dune.seriesIndex == 1)
        #expect(dune.comment == "Пустынная планета.\nПряность & черви.")
        #expect(dune.language == "ru")
        #expect(Set(dune.tags) == ["Фантастика", "Классика"])

        let store = LibraryStore(root: root.appendingPathComponent("lib"))
        let report = await store.importCalibre(books, tagsAsCollections: true)
        #expect(report.imported == 1)
        #expect(report.failures.isEmpty)
        let record = try #require(await store.books().first)
        #expect(record.title == "Дюна")
        #expect(record.series == "Хроники Дюны")
        #expect(record.hasCover)
        #expect(Set(await store.collections().map(\.name)) == ["Фантастика", "Классика"])

        // Повторный импорт — не дубли.
        let again = await store.importCalibre(books, tagsAsCollections: true)
        #expect(again.duplicates == 1)
        #expect(await store.collections().count == 2)
    }

    @Test("Не библиотека Calibre — понятная ошибка")
    func notCalibre() {
        #expect(throws: CalibreLibrary.CalibreError.self) {
            try CalibreLibrary(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)).books()
        }
    }
}
