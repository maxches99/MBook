import Foundation
import Testing
@testable import MBookLibrary
@testable import MBookOPDS
@testable import MBookSharedUI

/// Сайт для теста: страница скачивания со ссылками на файлы и сами файлы.
final class RoutingStub: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var routes: [String: Data] = [:]
    nonisolated(unsafe) static var requested: [String] = []

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let path = request.url?.path ?? ""
        Self.requested.append(path)
        let body = Self.routes[path]
        let response = HTTPURLResponse(url: request.url!, statusCode: body == nil ? 404 : 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body ?? Data())
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@Suite("Книга фанфиков", .serialized)
struct FicbookTests {
    @Test("id работы из адреса, работы со страницы без дублей")
    func workIDs() {
        #expect(Ficbook.workID(URL(string: "https://ficbook.net/readfic/12345")!) == "12345")
        #expect(Ficbook.workID(URL(string: "https://ficbook.net/readfic/018f2a-bc/34567890#part_content")!) == "018f2a-bc")
        #expect(Ficbook.workID(URL(string: "https://example.org/readfic/1")!) == nil)
        #expect(Ficbook.downloadPage("777").absoluteString == "https://ficbook.net/readfic/777/download")
        let links = ["https://ficbook.net/readfic/1", "https://ficbook.net/readfic/2/5555", "https://ficbook.net/readfic/1#comments",
                     "https://ficbook.net/authors/9"]
        #expect(Ficbook.works(in: links) == ["1", "2"])
    }

    @Test("Ссылки скачивания без расширения: по подписи и по адресу")
    func downloadLinks() {
        let html = """
        <a href="/fanfic_download/txt/777">TXT</a>
        <a href="/fanfic_download/epub/777">EPUB</a>
        <a href="/download?id=777&format=fb2"><span>Скачать</span> FB2</a>
        <a href="/readfic/777">Читать</a>
        """
        let found = LinkImporter.candidates(inHTML: html, base: URL(string: "https://ficbook.net/readfic/777/download")!)
        #expect(found.map(\.format) == [.epub, .fb2])
    }

    @Test("Очередь: скачивает по странице скачивания, запоминает источник, без ссылки — предлагает кнопку сайта")
    @MainActor
    func importer() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("fic-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LibraryStore(root: root)
        URLProtocol.registerClass(RoutingStub.self)
        defer { URLProtocol.unregisterClass(RoutingStub.self) }
        RoutingStub.requested = []
        RoutingStub.routes = [
            "/readfic/1/download": Data(#"<a href="/fanfic_download/epub/1">EPUB</a> <a href="/fanfic_download/fb2/1">FB2</a>"#.utf8),
            "/fanfic_download/epub/1": try Data(contentsOf: CorpusTests.directory.appendingPathComponent("epub-basic.epub")),
            // Страница скачивания без ссылок: вход не выполнен или сайт устроен иначе.
            "/readfic/2/download": Data("<p>Войдите, чтобы скачать</p>".utf8),
        ]
        // В тесте вместо браузера — те же правила поиска ссылки через подменённую сеть.
        let importer = FicbookImporter(store: store, pause: 0) { work in
            let page = Ficbook.downloadPage(work)
            do {
                if case .file(let file, _) = try await LinkImporter().resolve(page, prefer: .epub) { return file }
            } catch LinkImporter.LinkError.notABook {}
            throw FicbookWebFetcher.FetchError.noLink(page.absoluteString)
        }
        importer.enqueue(["1", "2"])
        for _ in 0..<200 where importer.isRunning { try await Task.sleep(for: .milliseconds(20)) }
        #expect(importer.added.count == 1)
        #expect(importer.needsManualDownload == "2")
        let book = try #require(await store.books().first)
        #expect(book.sourceURL == Ficbook.downloadPage("1"), "обновления будут проверяться по странице скачивания")
        #expect(!RoutingStub.requested.contains("/fanfic_download/fb2/1"), "EPUB предпочтительнее")

        // Повторно та же работа — пропускается без запросов к сайту.
        RoutingStub.requested = []
        importer.enqueue(["1"])
        for _ in 0..<200 where importer.isRunning { try await Task.sleep(for: .milliseconds(20)) }
        #expect(importer.skipped == 1)
        #expect(RoutingStub.requested.isEmpty)
    }
}

@Suite("Книга фанфиков: ограничение сайта")
struct FicbookRestrictionTests {
    @Test("Заглушка «скачивание недоступно на сайте» распознаётся")
    @MainActor
    func restricted() {
        #expect(FicbookWebFetcher.isRestricted("скачивание работ недоступно на сайте перейдите в мобильное приложение или улучшите аккаунт"))
        #expect(!FicbookWebFetcher.isRestricted("скачать fb2 скачать epub"))
    }
}
