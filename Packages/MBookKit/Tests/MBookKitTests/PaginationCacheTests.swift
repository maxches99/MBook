import CoreGraphics
import Foundation
import MBookDomain
import Testing
@testable import MBookFormatFB2
@testable import MBookTypeset

@Suite("Кэш пагинации")
struct PaginationCacheTests {
    static func temporaryCache() -> PaginationCache {
        PaginationCache(root: FileManager.default.temporaryDirectory.appendingPathComponent("pc-\(UUID().uuidString)"))
    }

    static func book(chapters: Int = 6) throws -> FB2Document {
        let sections = (0..<chapters).map { index in
            let paragraphs = (0..<30).map { "<p>Глава \(index), абзац \($0). Текст достаточно длинный, чтобы занять несколько строк на странице читалки.</p>" }
            return "<section id=\"s\(index)\"><title><p>Глава \(index)</p></title>\(paragraphs.joined())</section>"
        }.joined()
        let fb2 = """
        <?xml version="1.0" encoding="utf-8"?>
        <FictionBook><description><title-info><book-title>Кэш</book-title><lang>ru</lang></title-info></description>
        <body>\(sections)</body></FictionBook>
        """
        return try FB2Document(data: Data(fb2.utf8))
    }

    static let column = CGSize(width: 320, height: 520)

    @Test("Формат: запись и чтение, мусор и чужая длина главы — промах")
    func roundTrip() {
        let pages = [
            PageBox(spineIndex: 3, range: NSRange(location: 0, length: 100), pageInChapter: 0, contentHeight: 500),
            PageBox(spineIndex: 3, range: NSRange(location: 100, length: 42), pageInChapter: 1, contentHeight: 120.5),
        ]
        let data = PaginationCache.encode(pages, chapterLength: 142)
        #expect(PaginationCache.decode(data, spineIndex: 3, chapterLength: 142) == pages)
        #expect(PaginationCache.decode(data, spineIndex: 3, chapterLength: 143) == nil)
        #expect(PaginationCache.decode(data.dropLast(3), spineIndex: 3, chapterLength: 142) == nil)
        #expect(PaginationCache.decode(Data("мусор".utf8), spineIndex: 3, chapterLength: 142) == nil)
    }

    @Test("Второй сервис берёт страницы с диска, и они те же самые")
    func servicesShareDiskCache() async throws {
        let cache = Self.temporaryCache()
        defer { try? FileManager.default.removeItem(at: cache.root) }
        let document = try Self.book()

        let first = TypesetService(document: document, settings: ReaderSettings(), columnSize: Self.column,
                                   bookKey: "book", diskCache: cache)
        let computed = try await first.chapter(at: 2)
        #expect(!computed.pagesFromCache)

        let second = TypesetService(document: document, settings: ReaderSettings(), columnSize: Self.column,
                                    bookKey: "book", diskCache: cache)
        let restored = try await second.chapter(at: 2)
        #expect(restored.pagesFromCache)
        #expect(restored.pages == computed.pages)
    }

    @Test("Другой кегль — другой макет, старый кэш не подходит")
    func signatureSeparatesLayouts() async throws {
        let cache = Self.temporaryCache()
        defer { try? FileManager.default.removeItem(at: cache.root) }
        let document = try Self.book()
        let service = TypesetService(document: document, settings: ReaderSettings(), columnSize: Self.column,
                                     bookKey: "book", diskCache: cache)
        _ = try await service.chapter(at: 0)
        await service.update(settings: ReaderSettings(fontSize: 26), columnSize: Self.column)
        let larger = try await service.chapter(at: 0)
        #expect(!larger.pagesFromCache)
    }

    @Test("Тема и листание не пересобирают главу")
    func appearanceDoesNotRelayout() async throws {
        let service = TypesetService(document: try Self.book(), settings: ReaderSettings(), columnSize: Self.column)
        var appearance = ReaderSettings()
        appearance.theme = .dark
        appearance.transition = .curl
        appearance.tapZones = .bothForward
        #expect(await service.update(settings: appearance, columnSize: Self.column) == false)
        var typography = appearance
        typography.lineHeightMultiple = 1.6
        #expect(await service.update(settings: typography, columnSize: Self.column) == true)
    }

    @Test("Индексация считает страницы всех глав и оставляет их на диске")
    func indexing() async throws {
        let cache = Self.temporaryCache()
        defer { try? FileManager.default.removeItem(at: cache.root) }
        let document = try Self.book(chapters: 5)
        let service = TypesetService(document: document, settings: ReaderSettings(), columnSize: Self.column,
                                     bookKey: "book", diskCache: cache)
        await service.indexBook { _ in }
        let progress = await service.knownPageCounts()
        #expect(progress.isComplete)
        #expect(progress.pageCounts.values.allSatisfy { $0 > 0 })

        // Новый сервис знает все счётчики сразу, ничего не верстая.
        let fresh = TypesetService(document: document, settings: ReaderSettings(), columnSize: Self.column,
                                   bookKey: "book", diskCache: cache)
        var reported: [TypesetService.IndexProgress] = []
        let collector = ProgressCollector()
        await fresh.indexBook { await collector.add($0) }
        reported = await collector.items
        #expect(reported.first?.isComplete == true)
        #expect(reported.first?.pageCounts == progress.pageCounts)
    }

    @Test("Сохранённые настройки без новых полей читаются, а не сбрасываются")
    func settingsMigration() throws {
        let old = #"{"fontFamily":"Palatino","fontSize":23,"lineHeightMultiple":1.5,"horizontalMargin":30,"verticalMargin":20,"justified":false,"hyphenation":true,"respectBookStyles":true,"theme":"sepia","transition":"slide"}"#
        let settings = try JSONDecoder().decode(ReaderSettings.self, from: Data(old.utf8))
        #expect(settings.fontFamily == "Palatino")
        #expect(settings.fontSize == 23)
        #expect(settings.theme == .sepia)
        #expect(settings.tapZones == .leftBackRightForward)
        #expect(settings.swipeToTurn)
    }
}

actor ProgressCollector {
    var items: [TypesetService.IndexProgress] = []
    func add(_ item: TypesetService.IndexProgress) { items.append(item) }
}
