import Foundation
import MBookDomain
import Testing
@testable import MBookLibrary
@testable import MBookOPDS
@testable import MBookUpdates

/// Сеть в тестах — подменённая: любой запрос получает то, что положили в `body`.
final class StubProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var body = Data()

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
                                       headerFields: ["Content-Type": "application/octet-stream"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Self.body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@Suite("Обновления", .serialized)
struct UpdateTests {
    static func fb2(chapters: Int) -> Data {
        let sections = (1...chapters).map { "<section><title><p>Глава \($0)</p></title><p>Текст главы \($0).</p></section>" }.joined()
        return Data("""
        <?xml version="1.0" encoding="utf-8"?>
        <FictionBook xmlns="http://www.gribuser.ru/xml/fictionbook/2.0"><description><title-info>
        <book-title>Фанфик в процессе</book-title><author><first-name>Автор</first-name></author><lang>ru</lang>
        </title-info></description><body>\(sections)</body></FictionBook>
        """.utf8)
    }

    @Test("Подписка: новое — то, чего не было; открыли — стало виденным")
    func subscription() {
        let entries = (1...3).map { OPDSEntry(id: "e\($0)", title: "Книга \($0)", authors: [], acquisitions: []) }
        var subscription = FeedSubscription(catalogID: UUID(), url: URL(string: "https://x/new")!, title: "Новинки",
                                            knownIDs: entries.map(\.id))
        let more = entries + [OPDSEntry(id: "e4", title: "Книга 4", authors: [], acquisitions: [])]
        #expect(subscription.absorb(more).map(\.id) == ["e4"])
        #expect(subscription.absorb(more).isEmpty, "то же новое второй раз не считается")
        #expect(subscription.newEntries.count == 1)
        subscription.markSeen()
        #expect(subscription.newEntries.isEmpty)
        #expect(subscription.absorb(more).isEmpty)
    }

    @Test("Проверять пора: только книги с источником и не чаще раза в интервал")
    func due() {
        let now = Date()
        var fresh = ShelfTests.book("А", "а", added: 1)
        fresh.sourceURL = URL(string: "https://x/a.fb2")
        fresh.sourceCheckedAt = now.addingTimeInterval(-600)
        var stale = fresh
        stale.id = UUID()
        stale.sourceCheckedAt = now.addingTimeInterval(-7 * 3600)
        let local = ShelfTests.book("Б", "б", added: 2)
        #expect(BookUpdater.due([fresh, stale, local], now: now).map(\.id) == [stale.id])
        #expect(BookUpdate(bookID: UUID(), title: "", file: URL(fileURLWithPath: "/"), addedChapters: 2).summary(russian: true) == "+2 главы")
        #expect(BookUpdate(bookID: UUID(), title: "", file: URL(fileURLWithPath: "/"), addedChapters: 5).summary(russian: true) == "+5 глав")
        #expect(BookUpdate(bookID: UUID(), title: "", file: URL(fileURLWithPath: "/"), addedChapters: 21).summary(russian: true) == "+21 глава")
        #expect(BookUpdate(bookID: UUID(), title: "", file: URL(fileURLWithPath: "/"), addedChapters: 2).summary(russian: false) == "+2 chapters")
    }

    @Test("Фанфик дописали: новая версия находится, замена сохраняет id, место и цитаты")
    func bookUpdate() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("upd-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LibraryStore(root: root.appendingPathComponent("lib"))
        let first = root.appendingPathComponent("fic.fb2")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Self.fb2(chapters: 2).write(to: first)
        guard case .imported(let record) = try await store.importBook(from: first) else {
            Issue.record("не импортировалась")
            return
        }
        await store.setSource(bookID: record.id, url: URL(string: "https://fic.example/work/1.fb2"))
        await store.updateProgress(bookID: record.id, locator: ReadingLocator(spineIndex: 1, characterOffset: 5, progression: 0.99))
        let quote = Highlight(spineIndex: 1, startOffset: 0, endOffset: 5, text: "Текст")
        try await store.save(BookAnnotations(highlights: [quote]), for: record.id)

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubProtocol.self]
        let updater = BookUpdater(store: store, importer: LinkImporter(session: URLSession(configuration: configuration)))

        // Та же версия — обновления нет.
        StubProtocol.body = Self.fb2(chapters: 2)
        let current = try #require(await store.book(id: record.id))
        #expect(try await updater.check(current) == nil)

        // Дописали главу.
        StubProtocol.body = Self.fb2(chapters: 3)
        let update = try #require(try await updater.check(current))
        #expect(update.addedChapters == 1)

        let replaced = try #require(try await store.replaceFile(bookID: record.id, with: update.file))
        #expect(replaced.id == record.id)
        #expect(replaced.contentHash != record.contentHash)
        #expect(replaced.locator?.characterOffset == 5)
        #expect(!replaced.isFinished, "дописанная книга — снова в «Читаю»")
        #expect(await store.annotations(for: record.id).highlights.map(\.id) == [quote.id])
        #expect(try await store.open(replaced).spine.count >= 3)
    }
}
