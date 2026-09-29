import CoreGraphics
import Foundation
import ImageIO
import MBookDomain
import Testing
@testable import MBookFormatFB2
@testable import MBookLibrary
@testable import MBookReader
@testable import MBookTypeset

@Suite("Память: утечки и потолки кэшей (ADR-068)")
struct MemoryTests {
    static func book() throws -> FB2Document {
        let sections = (0..<4).map { index in
            let paragraphs = (0..<60).map {
                "<p>Chapter \(index), paragraph \($0). The rain had not stopped for a week. Nobody knew where the fishing boats had gone.</p>"
            }
            return "<section id=\"s\(index)\"><title><p>Chapter \(index)</p></title>\(paragraphs.joined())</section>"
        }.joined()
        let fb2 = """
        <?xml version="1.0" encoding="utf-8"?>
        <FictionBook><description><title-info><book-title>Leaks</book-title><lang>en</lang></title-info></description>
        <body>\(sections)</body></FictionBook>
        """
        return try FB2Document(data: Data(fb2.utf8))
    }

    @Test("Модель читалки освобождается после закрытия книги: ни цикла, ни задачи, которая её держит")
    @MainActor
    func readerModelDeallocates() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("leaks-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let hash = "leaks-\(UUID().uuidString)"
        defer { PaginationCache().removeAll(book: hash) }
        weak var weakModel: ReaderViewModel?
        do {
            let record = BookRecord(title: "Leaks", authors: [], language: "en", format: .fb2, fileName: "leaks.fb2",
                                    fileSize: 0, contentHash: hash, hasCover: false,
                                    locator: ReadingLocator(spineIndex: 0, characterOffset: 0))
            let model = ReaderViewModel(record: record, document: try Self.book(), store: LibraryStore(root: root), settings: ReaderSettings())
            weakModel = model
            await model.prepare(columnSize: CGSize(width: 320, height: 520))
            await model.goToNextPage()
            await model.goToNextPage()
            _ = model.addHighlight(range: NSRange(location: 5, length: 20), color: .green)
            await model.saveNow()
            model.close()
        }
        // Отложенная запись места ждёт секунду, потом отпускает модель.
        for _ in 0..<200 where weakModel != nil { try await Task.sleep(for: .milliseconds(20)) }
        #expect(weakModel == nil)
    }

    @Test("Нехватка памяти: сверстанные главы, кроме экранной, сбрасываются и верстаются заново по запросу")
    func typesetTrimsOnPressure() async throws {
        let service = TypesetService(document: try Self.book(), settings: ReaderSettings(), columnSize: CGSize(width: 320, height: 520))
        for index in 0..<3 { _ = try await service.chapter(at: index) }
        #expect(await service.cachedChapters == [0, 1, 2])

        MemoryPressure.shared.post(.warning)
        for _ in 0..<100 where await service.cachedChapters.count > 1 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await service.cachedChapters == [2])
        // Сброшенная глава возвращается без ошибок.
        let again = try await service.chapter(at: 0)
        #expect(!again.pages.isEmpty)
    }

    @Test("Обложка полки: уменьшается до размера ячейки, кэшируется и уходит при предупреждении о памяти")
    func coverCache() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("covers-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LibraryStore(root: root)
        let record = BookRecord(title: "Обложка", authors: [], format: .txt, fileName: "x.txt", fileSize: 0,
                                contentHash: "cover", hasCover: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Books/\(record.id.uuidString)"), withIntermediateDirectories: true)
        try Self.jpeg(width: 1600, height: 2400).write(to: store.coverURL(for: record))

        let cache = CoverCache()
        #expect(cache.cached(record.id) == nil)
        let image = try #require(await cache.image(for: record, store: store))
        #expect(max(image.width, image.height) == CoverCache.shelfPixels, "1600×2400 → длинная сторона по размеру ячейки")
        #expect(image.height > image.width, "пропорции сохранены")
        #expect(cache.cached(record.id) != nil)

        // Книга без обложки — ничего не читается.
        var bare = record
        bare.hasCover = false
        #expect(await cache.image(for: bare, store: store) == nil)

        MemoryPressure.shared.post(.background)
        #expect(cache.cached(record.id) == nil)
    }

    static func jpeg(width: Int, height: Int) throws -> Data {
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.7, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let output = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(output, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try #require(context.makeImage()), nil)
        #expect(CGImageDestinationFinalize(destination))
        return output as Data
    }
}
