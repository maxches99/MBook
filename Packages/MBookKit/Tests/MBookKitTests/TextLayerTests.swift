import Foundation
import MBookDomain
import MBookFormats
import MBookTypeset
import Testing
@testable import MBookLibrary
@testable import MBookSync

@Suite("Слой текста: исправленный текст и PDF вашей вёрсткой в библиотеке")
struct TextLayerTests {
    /// TXT с форума: строки экрана — абзацы, прямые кавычки, «--», без «ё».
    static let text = """
    Он шел по улице и думал о том, что завтра будет новый
    день, и все начнется сначала. "Еще немного", -- сказал он
    себе и пошел дальше, не оглядываясь на темные окна ули-
    цы. На набережной пахло рыбой и смолой, ветер нес песок.
    Ночь пришла незаметно, как приходит всегда, без спроса
    и без предупреждения, и он нашел ее у самого моря.
    Здесь начиналась другая жизнь, о которой он мечтал
    долгие годы, сидя в тесной комнате над чужими книгами.
    """

    static func root() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("textlayer-\(UUID().uuidString)")
    }

    static func importFile(_ store: LibraryStore, in root: URL, name: String, data: Data) async throws -> BookRecord {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent(name)
        try data.write(to: file)
        guard case .imported(let record) = try await store.importBook(from: file) else { throw CocoaError(.fileReadUnknown) }
        return record
    }

    static func texts(_ document: any BookDocument) async -> [String] {
        let search = BookSearchService(document: document, settings: ReaderSettings())
        var texts: [String] = []
        for index in document.spine.indices { texts.append(await search.chapterText(at: index)) }
        return texts
    }

    static func place(of phrase: String, in texts: [String]) -> (spine: Int, offset: Int)? {
        for (index, text) in texts.enumerated() {
            let range = (text as NSString).range(of: phrase)
            if range.location != NSNotFound { return (index, range.location) }
        }
        return nil
    }

    @Test func cleanupMovesPlacesAndBack() async throws {
        let root = Self.root()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LibraryStore(root: root.appendingPathComponent("library"))
        let record = try await Self.importFile(store, in: root, name: "форум.txt", data: Data(Self.text.utf8))

        let before = await Self.texts(try await store.open(record))
        let quote = "На набережной пахло рыбой"
        let at = try #require(Self.place(of: quote, in: before))
        let mark = try #require(Self.place(of: "Здесь начиналась", in: before))
        try await store.save(BookAnnotations(
            bookmarks: [Bookmark(spineIndex: mark.spine, characterOffset: mark.offset, preview: "Здесь")],
            highlights: [Highlight(spineIndex: at.spine, startOffset: at.offset, endOffset: at.offset + (quote as NSString).length,
                                   text: quote, color: .yellow)]
        ), for: record.id)
        let oldKey = record.layoutKey
        await store.updateProgress(bookID: record.id, locator: ReadingLocator(spineIndex: mark.spine, characterOffset: mark.offset + 6))

        let options = TextCleanupOptions(unwrapLines: true, typography: true, yo: true)
        let tally = try await store.cleanupPreview(bookID: record.id, settings: TextLayerSettings(cleanup: options))
        #expect(tally[.yo] >= 5 && tally[.unwrap] == 4 && tally[.hyphen] == 1 && tally[.quotes] == 2)

        try await store.applyTextLayer(TextLayerSettings(cleanup: options), bookID: record.id)
        let cleaned = try #require(await store.book(id: record.id))
        #expect(cleaned.textLayer == "c\(TextCleanupOptions.rulesVersion)uty")
        #expect(cleaned.layoutKey != oldKey)
        let after = await Self.texts(try await store.open(cleaned))
        let raw = after.joined()
        // Неразрывные пробелы у коротких слов — часть типографики; для поиска фраз сводим к обычным.
        let joined = raw.replacingOccurrences(of: "\u{00A0}", with: " ")
        #expect(joined.contains("Он шёл по улице и думал о том, что завтра будет новый день"))
        #expect(raw.contains("«Ещё немного»,\u{00A0}— сказал") || raw.contains("«Ещё\u{00A0}немного»,\u{00A0}— сказал"))
        #expect(joined.contains("окна улицы."))
        #expect(joined.contains("нашёл её"))

        let notes = await store.annotations(for: record.id)
        let highlight = try #require(notes.highlights.first)
        #expect((after[highlight.spineIndex] as NSString).substring(with: NSRange(location: highlight.startOffset,
                                                                                  length: highlight.endOffset - highlight.startOffset)) == quote)
        let bookmark = try #require(notes.bookmarks.first)
        #expect((after[bookmark.spineIndex] as NSString).substring(from: bookmark.characterOffset).hasPrefix("Здесь начиналась"))
        let locator = try #require(cleaned.locator)
        #expect((after[locator.spineIndex] as NSString).substring(from: locator.characterOffset).hasPrefix("начиналась"))

        // Читалка, открытая до чистки, место в старом тексте не запишет.
        await store.updateProgress(bookID: record.id, locator: ReadingLocator(spineIndex: 0, characterOffset: 1), layoutKey: oldKey)
        #expect(await store.book(id: record.id)?.locator == locator)

        // Выключили — всё на прежних местах.
        try await store.applyTextLayer(TextLayerSettings(), bookID: record.id)
        let plain = try #require(await store.book(id: record.id))
        #expect(plain.textLayer == nil && plain.layoutKey == oldKey)
        let back = await store.annotations(for: record.id)
        #expect(back.highlights.first?.startOffset == at.offset)
        #expect(back.bookmarks.first?.characterOffset == mark.offset)
        #expect(plain.locator?.characterOffset == mark.offset + 6)
        #expect(await Self.texts(try await store.open(plain)) == before)
    }

    @Test func pdfReflowMovesPageAndBack() async throws {
        let root = Self.root()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LibraryStore(root: root.appendingPathComponent("library"))
        let record = try await Self.importFile(store, in: root, name: "колонки.pdf", data: SyntheticPDF.make())
        defer { ReflowCache.removeAll() }
        #expect(try await store.open(record) is PDFBookDocument)
        // Страница 2 (номер 1) в режиме страниц; цитата из «Текста страницы» на ней.
        await store.updateProgress(bookID: record.id, locator: ReadingLocator(spineIndex: 1, characterOffset: 0))
        let quote = "Третий абзац короткий"
        try await store.save(BookAnnotations(highlights: [
            Highlight(spineIndex: 1, startOffset: 40, endOffset: 40 + (quote as NSString).length, text: quote, color: .yellow),
        ]), for: record.id)

        try await store.prepareReflow(bookID: record.id, stamp: 0)
        try await store.applyTextLayer(TextLayerSettings(reflow: true), bookID: record.id)
        let reflowed = try #require(await store.book(id: record.id))
        #expect(reflowed.textLayer != nil)
        let document = try await store.open(reflowed)
        #expect(document is PDFReflowDocument)
        #expect(document.layout == .reflowable)
        let texts = await Self.texts(document)
        // Место — начало второй страницы: хвост второго абзаца, перешедшего со страницы.
        let locator = try #require(reflowed.locator)
        let tail = (texts[locator.spineIndex] as NSString).substring(from: locator.characterOffset)
        #expect(tail.contains("вовсе.") && !tail.hasPrefix("Второй") && !tail.hasPrefix("Первый"))
        let highlight = try #require(await store.annotations(for: record.id).highlights.first)
        #expect((texts[highlight.spineIndex] as NSString).substring(with: NSRange(location: highlight.startOffset,
                                                                                  length: highlight.endOffset - highlight.startOffset)) == quote)

        // Обратно в страницы: та же страница, цитата — в тексте страницы.
        try await store.applyTextLayer(TextLayerSettings(), bookID: record.id)
        let pages = try #require(await store.book(id: record.id))
        #expect(pages.textLayer == nil)
        #expect(pages.locator?.spineIndex == 1)
        let back = try #require(await store.annotations(for: record.id).highlights.first)
        #expect(back.spineIndex == 1)
        #expect(try await store.open(pages) is PDFBookDocument)
    }

    @Test func syncSkipsCopiesInOtherTextLayer() throws {
        let state = BookSyncState(bookHash: "h", title: "t", deviceID: "d", deviceName: "n", progress: nil,
                                  annotations: BookAnnotations(), textLayer: "c1t")
        let data = try JSONEncoder().encode(state)
        let decoded = try JSONDecoder().decode(BookSyncState.self, from: data)
        #expect(decoded.textLayer == "c1t")
        let settings = TextLayerSettings(reflow: true, reflowStamp: 3, cleanup: TextCleanupOptions(yo: true))
        #expect(settings.fingerprint == "r\(ReflowBook.version).3-c\(TextCleanupOptions.rulesVersion)y")
        #expect(TextLayerSettings().fingerprint == nil)
    }
}
