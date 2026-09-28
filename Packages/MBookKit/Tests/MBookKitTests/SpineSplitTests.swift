import Foundation
import MBookDomain
import Testing
@testable import MBookFormatFB2
@testable import MBookLibrary
import MBookReader
@testable import MBookSync
@testable import MBookTypeset
@testable import MBookXML

/// ADR-061: толстая FB2 режется на главы по вложенным секциям, сохранённые места
/// переносятся из прежней нарезки.
@Suite("FB2: главы по вложенным секциям")
struct SpineSplitTests {
    /// Роман как в библиотеках: том → часть → глава, у главы свой id; в конце —
    /// большая секция без вложенных (комментарии) и сноски.
    static func novel(volumes: Int = 2, parts: Int = 2, chapters: Int = 6, paragraphs: Int = 40, appendix: Int = 0) -> String {
        var body = ""
        for volume in 1...volumes {
            body += "<section id=\"v\(volume)\"><title><p>Том \(volume)</p></title>"
            for part in 1...parts {
                body += "<section id=\"v\(volume)p\(part)\"><title><p>Часть \(part)</p></title>"
                body += "<epigraph><p>Эпиграф части \(part)</p></epigraph>"
                for chapter in 1...chapters {
                    body += "<section id=\"v\(volume)p\(part)c\(chapter)\"><title><p>Глава \(chapter)</p></title>"
                    for paragraph in 1...paragraphs {
                        body += "<p>Том \(volume), часть \(part), глава \(chapter), абзац \(paragraph): "
                            + String(repeating: "Наташа смотрела в окно, и было ей хорошо. ", count: 5) + "</p>"
                    }
                    if chapter == 1 { body += "<p>Со сноской<a l:href=\"#n\(volume)\" type=\"note\">\(volume)</a>.</p>" }
                    body += "</section>"
                }
                body += "</section>"
            }
            body += "</section>"
        }
        if appendix > 0 {
            body += "<section id=\"app\"><title><p>Комментарии</p></title>"
            for paragraph in 1...appendix {
                body += "<p>Комментарий \(paragraph): " + String(repeating: "к странице такой-то. ", count: 12) + "</p>"
            }
            body += "</section>"
        }
        let notes = (1...volumes).map { "<section id=\"n\($0)\"><p>Сноска \($0)</p></section>" }.joined()
        return """
        <?xml version="1.0" encoding="utf-8"?>
        <FictionBook xmlns:l="http://www.w3.org/1999/xlink">
        <description><title-info><book-title>Роман</book-title><lang>ru</lang></title-info></description>
        <body>\(body)</body>
        <body name="notes">\(notes)</body>
        </FictionBook>
        """
    }

    static func flatten(_ entries: [TOCEntry]) -> [TOCEntry] { entries.flatMap { [$0] + flatten($0.children) } }

    @Test("Том больше порога режется на части и главы; шапки — свои главы; оглавление вложенное")
    func split() throws {
        let document = try FB2Document(data: Data(Self.novel().utf8))
        let legacy = try FB2Document(data: Data(Self.novel().utf8), legacySpine: true)
        #expect(legacy.spine.count == 2)
        #expect(legacy.spineVersion == 1)
        // На том: шапка тома, на часть: шапка (заголовок и эпиграф) и 6 глав.
        #expect(document.spine.count == 2 * (1 + 2 * (1 + 6)))
        #expect(document.spineVersion == 2)
        #expect(document.legacyChapters == [0..<15, 15..<30])
        #expect(document.spine.allSatisfy { $0.characterCount < FB2Document.splitThreshold })

        let toc = Self.flatten(document.toc)
        #expect(toc.count == document.spine.count, "шапка — это пункт тома или части")
        #expect(document.toc.map(\.title) == ["Том 1", "Том 2"])
        #expect(document.toc[0].children.map(\.title) == ["Часть 1", "Часть 2"])
        #expect(document.toc[0].children[0].children.map(\.level) == [2, 2, 2, 2, 2, 2])
        #expect(toc.map(\.spineIndex) == toc.map(\.spineIndex).sorted())

        // Ссылки: на том — его шапка, на главу — её кусок, на абзац внутри — с якорем.
        #expect(document.resolveLink("#v1")?.spineIndex == 0)
        #expect(document.resolveLink("#v1p1c2")?.spineIndex == 3)
        #expect(document.resolveLink("#v1p1c2")?.anchor == nil)
        #expect(document.resolveLink("#v2p2c6")?.spineIndex == 29)
        #expect(document.footnotes["n2"] != nil)
    }

    @Test("Заголовок главы — того же уровня, что внутри тома целиком")
    func headingLevels() async throws {
        let document = try FB2Document(data: Data(Self.novel().utf8))
        let legacy = try FB2Document(data: Data(Self.novel().utf8), legacySpine: true)
        func headings(_ node: DocumentNode) -> [Int] {
            switch node {
            case .block(.heading(let level), _, _): return [level]
            case .block(_, _, let children), .inline(_, let children): return children.flatMap(headings)
            default: return []
            }
        }
        var pieces: [Int] = []
        for index in document.legacyChapters[0] { pieces += headings(try await document.content(of: document.spine[index])) }
        #expect(pieces == headings(try await legacy.content(of: legacy.spine[0])))
        #expect(pieces.prefix(3) == [1, 2, 3])
    }

    @Test("Небольшая книга с вложенными секциями не меняется")
    func smallBookUntouched() throws {
        let text = Self.novel(volumes: 2, parts: 1, chapters: 2, paragraphs: 3)
        let document = try FB2Document(data: Data(text.utf8))
        #expect(document.spine.count == 2)
        #expect(document.spineVersion == 1)
        #expect(document.toc.map(\.title) == ["Том 1", "Том 2"])
        #expect(document.toc[0].children.first?.anchor == "v1p1", "вложенные секции с id — в оглавлении с якорем")
    }

    @Test("Огромная секция без вложенных режется по абзацам; первый кусок — с её id")
    func chunks() throws {
        let document = try FB2Document(data: Data(Self.novel(volumes: 1, parts: 1, chapters: 1, paragraphs: 2, appendix: 600).utf8))
        let appendix = try #require(document.legacyChapters.last)
        #expect(appendix.count >= 3)
        #expect(document.spine[appendix].allSatisfy { $0.characterCount < FB2Document.chunkThreshold })
        #expect(document.resolveLink("#app")?.spineIndex == appendix.lowerBound)
        #expect(Self.flatten(document.toc).last?.title == "Комментарии")
    }

    @Test("Текст старой главы — ровно тексты её кусков подряд")
    func concatenation() async throws {
        let text = Self.novel(appendix: 600)
        let document = try FB2Document(data: Data(text.utf8))
        let legacy = try FB2Document(data: Data(text.utf8), legacySpine: true)
        let old = BookSearchService(document: legacy, settings: ReaderSettings())
        let new = BookSearchService(document: document, settings: ReaderSettings())
        for (chapter, pieces) in document.legacyChapters.enumerated() {
            let whole = await old.chapterText(at: chapter)
            var joined = ""
            for piece in pieces { joined += await new.chapterText(at: piece) }
            #expect(whole == joined, "глава \(chapter)")
        }
    }

    // MARK: - Перенос мест

    static func writeBook(_ root: URL) throws -> URL {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = root.appendingPathComponent("roman.fb2")
        try Data(novel().utf8).write(to: url)
        return url
    }

    /// Библиотека «до обновления»: запись без нарезки, места — в старых главах.
    static func downgrade(_ root: URL, bookID: UUID, locator: ReadingLocator, annotations: BookAnnotations) throws {
        let index = root.appendingPathComponent("library.json")
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var records = try decoder.decode([BookRecord].self, from: Data(contentsOf: index))
        let position = try #require(records.firstIndex { $0.id == bookID })
        records[position].spineVersion = nil
        records[position].locator = locator
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(records).write(to: index)
        try encoder.encode(annotations).write(to: root.appendingPathComponent("Books/\(bookID.uuidString)/annotations.json"))
    }

    /// Текст главы старой нарезки на смещении.
    static func text(in document: FB2Document, spine: Int, offset: Int, length: Int) async -> String {
        let text: String = await BookSearchService(document: document, settings: ReaderSettings()).chapterText(at: spine)
        return (text as NSString).substring(with: NSRange(location: offset, length: length))
    }

    @Test("Открытие книги переносит место чтения, цитату и закладку в новую нарезку")
    func upgrade() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("spine-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let url = try Self.writeBook(root)
        let store = LibraryStore(root: root.appendingPathComponent("library"))
        guard case .imported(let record) = try await store.importBook(from: url) else { throw BookError.corrupted("импорт") }
        #expect(record.spineVersion == 2)

        let data = try Data(contentsOf: url)
        let legacy = try FB2Document(data: data, legacySpine: true)
        let oldText: String = await BookSearchService(document: legacy, settings: ReaderSettings()).chapterText(at: 1)
        let oldChapter = oldText as NSString
        let needle = "Том 2, часть 2, глава 3, абзац 7:"
        let target = oldChapter.range(of: needle).location
        #expect(target != NSNotFound)
        let quoted = oldChapter.range(of: "Том 2, часть 1, глава 1, абзац 2").location
        let highlight = Highlight(spineIndex: 1, startOffset: quoted, endOffset: quoted + 20,
                                  text: oldChapter.substring(with: NSRange(location: quoted, length: 20)))
        let bookmark = Bookmark(spineIndex: 0, characterOffset: 0, preview: "Том 1")
        try Self.downgrade(root.appendingPathComponent("library"), bookID: record.id,
                           locator: ReadingLocator(spineIndex: 1, characterOffset: target, progression: 0.8),
                           annotations: BookAnnotations(bookmarks: [bookmark], highlights: [highlight]))

        // Новый процесс — та же библиотека с диска.
        let reopened = LibraryStore(root: root.appendingPathComponent("library"))
        let stale = try #require(await reopened.book(id: record.id))
        let document = try #require(try await reopened.open(stale) as? FB2Document)
        let upgraded = try #require(await reopened.book(id: record.id))
        #expect(upgraded.spineVersion == 2)
        let locator = try #require(upgraded.locator)
        #expect(locator.progression == 0.8)
        #expect(document.legacyChapters[1].contains(locator.spineIndex))
        #expect(await Self.text(in: document, spine: locator.spineIndex, offset: locator.characterOffset,
                                length: needle.utf16.count) == needle)

        let annotations = await reopened.annotations(for: record.id)
        let moved = try #require(annotations.highlights.first)
        #expect(moved.id == highlight.id)
        #expect(await Self.text(in: document, spine: moved.spineIndex, offset: moved.startOffset,
                                length: moved.endOffset - moved.startOffset) == highlight.text)
        #expect(annotations.bookmarks.first?.spineIndex == 0)

        // Второй раз не переносится: место то же.
        _ = try await reopened.open(upgraded)
        #expect(await reopened.book(id: record.id)?.locator == locator)
    }

    @MainActor
    @Test("Читалка, открытая с записью до переноса, встаёт на перенесённое место")
    func readerUsesUpgradedPlace() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("spine-reader-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let url = try Self.writeBook(root)
        let library = root.appendingPathComponent("library")
        guard case .imported(let record) = try await LibraryStore(root: library).importBook(from: url) else {
            throw BookError.corrupted("импорт")
        }
        defer { PaginationCache().removeAll(book: record.contentHash) }
        try Self.downgrade(library, bookID: record.id, locator: ReadingLocator(spineIndex: 1, characterOffset: 30_000),
                           annotations: BookAnnotations())
        let store = LibraryStore(root: library)
        // Как экран библиотеки: запись взята до открытия, в ней ещё старое место.
        let stale = try #require(await store.book(id: record.id))
        let document = try await store.open(stale)
        let model = ReaderViewModel(record: stale, document: document, store: store, settings: ReaderSettings())
        await model.prepare(columnSize: CGSize(width: 358, height: 760))
        let moved = try #require(await store.book(id: record.id)?.locator)
        #expect(moved.spineIndex > 15)
        #expect(model.position.spineIndex == moved.spineIndex)
        #expect(model.record.locator == moved)
    }

    @Test("Синхронизация: копии в разных нарезках местами не обмениваются, после переноса — снова")
    func syncAcrossVersions() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("spine-sync-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let url = try Self.writeBook(root)
        let phone = LibraryStore(root: root.appendingPathComponent("phone"))
        guard case .imported(let phoneBook) = try await phone.importBook(from: url),
              case .imported(let macBook) = try await LibraryStore(root: root.appendingPathComponent("mac")).importBook(from: url)
        else { throw BookError.corrupted("импорт") }
        // Mac — «до обновления»: его места в старой нарезке.
        try Self.downgrade(root.appendingPathComponent("mac"), bookID: macBook.id,
                           locator: ReadingLocator(spineIndex: 1, characterOffset: 100), annotations: BookAnnotations())
        let mac = LibraryStore(root: root.appendingPathComponent("mac"))

        let quote = Highlight(spineIndex: 5, startOffset: 10, endOffset: 30, text: "цитата в новой нарезке")
        try await phone.save(BookAnnotations(highlights: [quote]), for: phoneBook.id)
        let drive = FolderSyncTransport(root: root.appendingPathComponent("drive"))
        let phoneEngine = SyncEngine(store: phone, transport: drive, device: SyncDevice(id: "phone", name: "iPhone"))
        let macEngine = SyncEngine(store: mac, transport: drive, device: SyncDevice(id: "mac", name: "Mac"))
        _ = await phoneEngine.syncAll()
        _ = await macEngine.syncAll()
        #expect(await mac.annotations(for: macBook.id).highlights.isEmpty, "цитата из другой нарезки пришла бы не туда")

        // Mac открыл книгу — места перенесены, обмен идёт.
        _ = try await mac.open(#require(await mac.book(id: macBook.id)))
        _ = await macEngine.syncAll()
        #expect(await mac.annotations(for: macBook.id).highlights.map(\.id) == [quote.id])
    }

    // MARK: - Разбор

    @Test("Длина в UTF-16 по байтам — как utf16.count")
    func utf16Count() {
        for text in ["", "abc", "Война и мир", "é👩‍👩‍👧‍👦 𝄞 ё", String(repeating: "Ж", count: 1000)] {
            #expect(MarkupElement.utf16Count(text) == text.utf16.count)
        }
    }

    @Test("Разбор режет текст по байтам: многобайтные символы у тегов и сущности — на месте")
    func xmlSlices() {
        let root = XMLReader.parse("<p a=«ё»>ё<b>Ж&amp;ж</b>𝄞<![CDATA[a&b]]><ё/>я</p>")
        let paragraph = root.elements.first
        #expect(paragraph?["a"] == "«ё»")
        #expect(paragraph?.text == "ёЖ&ж𝄞a&bя")
        #expect(paragraph?.elements.map(\.name) == ["b", "ё"])
    }
}
