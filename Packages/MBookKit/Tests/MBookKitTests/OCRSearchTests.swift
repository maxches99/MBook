import Foundation
import MBookDomain
import Testing
@testable import MBookDjVu
@testable import MBookFormats
@testable import MBookLibrary
@testable import MBookOCR
@testable import MBookSearch

@Suite("Распознанный текст в поиске по библиотеке", .serialized)
struct OCRSearchTests {
    static func record(_ format: BookFormat, hash: String) -> BookRecord {
        BookRecord(title: "Скан", authors: [], format: format, fileName: "scan.\(format.rawValue)", fileSize: 1, contentHash: hash, hasCover: false)
    }

    @Test("PDF-скан: без распознавания текста нет, с ним — находится, а смещение — место в распознанном тексте")
    func pdfScan() async throws {
        let store = OCRTextTests.makeStore()
        defer { try? FileManager.default.removeItem(at: store.root) }
        let index = LibraryTextIndexTests.makeIndex()
        let document = try PDFBookDocument(data: OCRRunnerTests.pdf(image: OCRRunnerTests.textImage("scan")), name: "scan.pdf")
        let record = Self.record(.pdf, hash: "pdf-scan")
        let indexer = LibraryIndexer(index: index, ocr: store)

        #expect(try await indexer.index(record, document: document) == .noText)
        #expect(await index.search(LibraryQuery("наташа")).isEmpty)
        #expect(LibraryIndexer.needsWork(record, state: await index.state(of: record.id), ocrStamp: LibraryIndexer.ocrStamp(for: record, in: store)) == false)

        // Распознали страницу — отпечаток другой, книга переиндексируется.
        let text = "Вошла Наташа.\nПотом Наташу увидели все."
        try store.write(OCRPage(text: text), hash: record.contentHash, index: 0)
        let stamp = LibraryIndexer.ocrStamp(for: record, in: store)
        #expect(stamp == "+ocr1")
        #expect(LibraryIndexer.needsWork(record, state: await index.state(of: record.id), ocrStamp: stamp))
        guard case .indexed = try await indexer.index(record, document: document) else { Issue.record("не проиндексировалось"); return }

        let results = await index.search(LibraryQuery("наташу"))
        #expect(results.map(\.bookID) == [record.id])
        #expect(results[0].hits.map(\.matchedText) == ["Наташа"])  // короткие абзацы — один кусок индекса
        for hit in results[0].hits {
            #expect(hit.spineIndex == 0)
            #expect((text as NSString).substring(with: NSRange(location: hit.characterOffset, length: hit.length)) == hit.matchedText)
        }
        // Индекс в порядке: повторно ничего не делаем.
        #expect(try await indexer.index(record, document: document) == .upToDate)
        // Ещё одна страница — снова пересборка.
        try store.write(OCRPage(text: "Дальше Пьер."), hash: record.contentHash, index: 0 + 1)
        #expect(LibraryIndexer.needsWork(record, state: await index.state(of: record.id), ocrStamp: LibraryIndexer.ocrStamp(for: record, in: store)))
    }

    @Test("PDF с текстовым слоем: свой текст важнее распознанного")
    func nativePDFWins() async throws {
        let store = OCRTextTests.makeStore()
        defer { try? FileManager.default.removeItem(at: store.root) }
        let index = LibraryTextIndexTests.makeIndex()
        let document = try PDFBookDocument(data: OCRRunnerTests.pdf(text: "Hello native world"), name: "text.pdf")
        let record = Self.record(.pdf, hash: "pdf-text")
        try store.write(OCRPage(text: "Чужое распознанное"), hash: record.contentHash, index: 0)
        _ = try await LibraryIndexer(index: index, ocr: store).index(record, document: document)
        #expect(await index.search(LibraryQuery("native")).first?.count == 1)
        #expect(await index.search(LibraryQuery("распознанное")).isEmpty)
    }

    /// DjVu без картинок: только INFO и, у первой страницы, скрытый текст.
    static func djvu() -> Data {
        let text = "Привет мир"
        let zones: [UInt8] = [1] + DjVuBuilder.be16(0x8000) + DjVuBuilder.be16(0x8000) + DjVuBuilder.be16(0x8000 + 200) + DjVuBuilder.be16(0x8000 + 100)
            + DjVuBuilder.be16(0x8000) + DjVuBuilder.be24(Array(text.utf8).count) + DjVuBuilder.be24(0)
        let txt = DjVuBuilder.be24(Array(text.utf8).count) + Array(text.utf8) + [1] + zones
        let first = DjVuBuilder.form("DJVU", [DjVuBuilder.info(width: 200, height: 100), DjVuBuilder.chunk("TXTz", BZZEncoder.encode(txt))])
        let second = DjVuBuilder.form("DJVU", [DjVuBuilder.info(width: 200, height: 100)])
        return DjVuBuilder.bundle([("p1.djvu", first, true), ("p2.djvu", second, true)])
    }

    @Test("DjVu: страница со скрытым текстом — свой, без него — распознанный; вся книга без текста получает его после распознавания")
    func djvuMixed() async throws {
        let store = OCRTextTests.makeStore()
        defer { try? FileManager.default.removeItem(at: store.root) }
        let index = LibraryTextIndexTests.makeIndex()
        let document = try DjVuBookDocument(data: Self.djvu(), name: "book.djvu")
        let record = Self.record(.djvu, hash: "djvu-mixed")
        let indexer = LibraryIndexer(index: index, ocr: store)

        // Пока распознанного нет — находится только скрытый текст.
        #expect(try await indexer.index(record, document: document) != .noText)
        #expect(await index.search(LibraryQuery("привет")).first?.count == 1)
        #expect(await index.search(LibraryQuery("наташа")).isEmpty)

        try store.write(OCRPage(text: "Наташа смеялась."), hash: record.contentHash, index: 1)
        // Страница, у которой есть свой текст, распознанным не подменяется.
        try store.write(OCRPage(text: "Подмена"), hash: record.contentHash, index: 0)
        _ = try await indexer.index(record, document: document)
        let found = await index.search(LibraryQuery("наташа"))
        #expect(found.first?.hits.first?.spineIndex == 1)
        #expect(await index.search(LibraryQuery("привет")).first?.count == 1)
        #expect(await index.search(LibraryQuery("подмена")).isEmpty)
    }

    @Test("DjVu целиком без текста: «нет текста», а после распознавания — индекс")
    func djvuBareScan() async throws {
        let store = OCRTextTests.makeStore()
        defer { try? FileManager.default.removeItem(at: store.root) }
        let index = LibraryTextIndexTests.makeIndex()
        let bare = DjVuBuilder.file(DjVuBuilder.form("DJVU", [DjVuBuilder.info(width: 200, height: 100)]))
        let document = try DjVuBookDocument(data: bare, name: "bare.djvu")
        let record = Self.record(.djvu, hash: "djvu-bare")
        let indexer = LibraryIndexer(index: index, ocr: store)
        #expect(try await indexer.index(record, document: document) == .noText)
        try store.write(OCRPage(text: "Война и мир"), hash: record.contentHash, index: 0)
        guard case .indexed = try await indexer.index(record, document: document) else { Issue.record("не проиндексировалось"); return }
        #expect(await index.search(LibraryQuery("\"война и мир\"")).first?.count == 1)
    }

    @Test("Книги не PDF и не DjVu кэш распознавания не касается")
    func otherFormatsUntouched() {
        let store = OCRTextTests.makeStore()
        defer { try? FileManager.default.removeItem(at: store.root) }
        let record = Self.record(.fb2, hash: "fb2")
        try? store.write(OCRPage(text: "x"), hash: "fb2", index: 0)
        #expect(LibraryIndexer.ocrStamp(for: record, in: store) == "")
    }
}
