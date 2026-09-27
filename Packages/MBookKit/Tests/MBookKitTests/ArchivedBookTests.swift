import Foundation
import MBookDomain
import Testing
@testable import MBookFormats
@testable import MBookLibrary

@Suite("Архив с одной книгой", .serialized)
struct ArchivedBookTests {
    static let corpus = Bundle.module.resourceURL!.appendingPathComponent("Fixtures/Corpus")
    static var fb2: Data { try! Data(contentsOf: corpus.appendingPathComponent("fb2-utf8.fb2")) }
    static var epub: Data { try! Data(contentsOf: corpus.appendingPathComponent("epub-basic.epub")) }
    static let story = Data("Глава 1\n\nЖил-был кот.\n\nГлава 2\n\nИ всё.".utf8)

    func library() -> LibraryStore {
        LibraryStore(root: FormatsTests.root.appendingPathComponent("archived-\(UUID().uuidString)"))
    }

    func file(_ data: Data, _ name: String) throws -> URL {
        let folder = FormatsTests.root.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(name)
        try data.write(to: url)
        return url
    }

    @Test("TXT.ZIP: формат книги внутри, на полке — распакованной, та же книга без архива — дубликат")
    func txtZip() async throws {
        let zip = try FormatsTests.zip(["Кот.txt": Self.story], name: "kot.txt.zip")
        let (format, document) = try await FormatsTests.open(zip, name: "Кот.txt.zip")
        #expect(format == .txt)
        #expect(document.spine.count == 2)

        let store = library()
        guard case .imported(let record) = try await store.importBook(from: try file(zip, "Кот.txt.zip")) else {
            Issue.record("не импортировался")
            return
        }
        #expect(record.format == .txt)
        #expect(record.title == "Кот")
        #expect(record.fileName == "original.txt")
        #expect(try Data(contentsOf: await store.fileURL(for: record)) == Self.story)
        #expect(record.contentHash == LibraryStore.contentHash(of: Self.story))
        #expect(try await store.open(record).spine.count == 2)

        guard case .duplicate = try await store.importBook(from: try file(Self.story, "Кот.txt")) else {
            Issue.record("та же книга без архива — не дубликат")
            return
        }
        guard case .duplicate = try await store.importBook(from: try file(zip, "Кот.txt.zip")) else {
            Issue.record("тот же архив второй раз — не дубликат")
            return
        }
    }

    @Test("EPUB.ZIP и FB2.ZIP открываются и хранятся распакованными")
    func epubAndFB2() async throws {
        let epubZip = try FormatsTests.zip(["book.epub": Self.epub], name: "b.epub.zip")
        let (format, document) = try await FormatsTests.open(epubZip, name: "b.epub.zip")
        #expect(format == .epub)
        #expect(document.spine.count == 3)

        let fb2Zip = try FormatsTests.zip(["book.fb2": Self.fb2], name: "b.fb2.zip")
        let store = library()
        guard case .imported(let record) = try await store.importBook(from: try file(fb2Zip, "b.fb2.zip")) else {
            Issue.record("FB2.ZIP не импортировался")
            return
        }
        #expect(record.format == .fb2)
        #expect(record.title == "Тестовая книга")
        #expect(try Data(contentsOf: await store.fileURL(for: record)) == Self.fb2)
    }

    @Test("Мусор архиваторов и readme рядом с книгой не мешают")
    func junk() async throws {
        let zip = try FormatsTests.zip([
            "Книга/book.fb2": Self.fb2,
            "Книга/readme.txt": Data("Скачано с сайта".utf8),
            "Книга/cover.jpg": Data([0xFF, 0xD8, 0xFF]),
            "__MACOSX/Книга/._book.fb2": Data([0, 5, 22, 7]),
            ".DS_Store": Data([0, 0, 0, 1]),
        ], name: "junk.zip")
        let (format, document) = try await FormatsTests.open(zip, name: "junk.zip")
        #expect(format == .fb2)
        #expect(document.metadata.title == "Тестовая книга")
    }

    @Test("Из нескольких TXT — не описание и не readme; или тот, что намного больше")
    func weakCompanions() throws {
        let sizes = ["book.txt": 400_000, "info.txt": 300, "ReadMe.txt": 200, "notes.txt": 100]
        #expect(try ArchivedBook.classify(Array(sizes.keys), size: { sizes[$0] }) == .book("book.txt"))
        let two = ["part1.txt": 1000, "part2.txt": 1200]
        #expect(throws: BookError.self) { try ArchivedBook.classify(Array(two.keys), size: { two[$0] }) }
    }

    @Test("Разбор содержимого: комикс с readme, книга с обложкой, одна книга в двух форматах")
    func classify() throws {
        func content(_ names: [String]) throws -> ArchivedBook.Content { try ArchivedBook.classify(names, size: { _ in 1 }) }
        #expect(try content(["01.jpg", "02.jpg", "03.jpg", "readme.txt"]) == .comic)
        #expect(try content(["book.epub", "cover.jpg"]) == .book("book.epub"))
        #expect(try content(["Война и мир.fb2", "Война и мир.epub", "Война и мир.txt"]) == .book("Война и мир.epub"))
        #expect(try content(["a/story.fb2.zip"]) == .book("a/story.fb2.zip"))
        #expect(try content(["photo.jpg"]) == .comic)
        #expect(try content(["data.bin", "prog.exe"]) == .nothing)
        #expect(throws: BookError.self) { try content(["один.epub", "другой.fb2"]) }
    }

    @Test("Несколько разных книг — понятная ошибка")
    func severalBooks() async throws {
        let zip = try FormatsTests.zip(["a.fb2": Self.fb2, "b.epub": Self.epub], name: "two.zip")
        do {
            _ = try await FormatsTests.open(zip, name: "two.zip")
            Issue.record("открылось")
        } catch {
            #expect(error.localizedDescription.contains("несколько книг"))
        }
    }

    @Test("RAR, 7z и tar с книгой внутри — тоже упаковка; архив в архиве")
    func packed() async throws {
        let rtf = Data("{\\rtf1\\ansi {\\b Заголовок}\\par Текст.\\par}".utf8)
        let sevenZip = try ArchiveSamples.sevenZip([("story.rtf", rtf), (".DS_Store", Data([0]))])
        #expect(try await FormatsTests.open(sevenZip, name: "story.rtf.7z").0 == .rtf)

        let rar = ArchiveSamples.rar4([("kot.txt", Self.story), ("info.txt", Data("i".utf8))])
        let (format, document) = try await FormatsTests.open(rar, name: "kot.txt.rar")
        #expect(format == .txt)
        #expect(document.spine.count == 2)

        let fb2Zip = try FormatsTests.zip(["book.fb2": Self.fb2], name: "nested.fb2.zip")
        let tar = ArchiveSamples.tar([("book.fb2.zip", fb2Zip)])
        let unwrapped = try ArchivedBook.unwrap(tar)
        #expect(unwrapped?.name == "book.fb2")
        #expect(unwrapped?.data == Self.fb2)
    }

    @Test("Файлы с других устройств — как есть: хеш тот же, архив открывается")
    func syncKeepsFile() async throws {
        let fb2Zip = try FormatsTests.zip(["book.fb2": Self.fb2], name: "sync.fb2.zip")
        let store = library()
        guard case .imported(let record) = try await store.importBook(from: try file(fb2Zip, "book.fb2"), unpack: false) else {
            Issue.record("не импортировался")
            return
        }
        #expect(record.contentHash == LibraryStore.contentHash(of: fb2Zip))
        #expect(try await store.open(record).metadata.title == "Тестовая книга")
    }

    @Test("Архив с книгой узнаётся по имени при добавлении папки")
    func bookFileNames() {
        #expect(BookFormat.isBookFile(URL(fileURLWithPath: "/a/Кот.txt.zip")))
        #expect(BookFormat.isBookFile(URL(fileURLWithPath: "/a/b.fb2.zip")))
        #expect(BookFormat.isBookFile(URL(fileURLWithPath: "/a/b.epub.rar")))
        #expect(BookFormat.isBookFile(URL(fileURLWithPath: "/a/c.cbr")))
        #expect(!BookFormat.isBookFile(URL(fileURLWithPath: "/a/photos.zip")))
    }
}
