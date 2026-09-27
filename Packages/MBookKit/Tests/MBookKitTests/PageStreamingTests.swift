import Foundation
import Testing
@testable import MBookOPDS

/// Подменный сервер страниц: `/pages/N` отдаёт байты «картинки», `/login/…` —
/// HTML-страницу входа с кодом 200. Считает, сколько раз просили каждый адрес.
final class PageServerStub: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var hits: [String: Int] = [:]

    static func reset() {
        lock.lock(); hits = [:]; lock.unlock()
    }

    static func count(_ path: String) -> Int {
        lock.lock(); defer { lock.unlock() }
        return hits[path, default: 0]
    }

    static func total() -> Int {
        lock.lock(); defer { lock.unlock() }
        return hits.values.reduce(0, +)
    }

    static func image(_ path: String) -> Data {
        // Заголовок PNG и номер: для кэша содержимое не важно, лишь бы не HTML.
        Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) + Data(path.utf8)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        Self.lock.lock()
        Self.hits[url.path, default: 0] += 1
        Self.lock.unlock()
        let isLogin = url.path.hasPrefix("/login")
        let body = isLogin ? Data("<!DOCTYPE html><html><body>Войдите</body></html>".utf8) : Self.image(url.path)
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                       headerFields: ["Content-Type": isLogin ? "text/html" : "image/png"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@Suite("OPDS-PSE", .serialized)
struct PageStreamingTests {
    static let base = URL(string: "https://komga.example.org/opds/v1.2/series/0A1")!

    /// Выдача Komga: CBZ как `application/zip` по адресу без расширения, JPEG-поток
    /// страниц с номерами с нуля и прогрессом чтения.
    static let komga = """
    <?xml version="1.0" encoding="UTF-8"?>
    <feed xmlns="http://www.w3.org/2005/Atom" xmlns:pse="http://vaemendis.net/opds-pse/ns" xmlns:opds="http://opds-spec.org/2010/catalog">
      <id>0A1</id>
      <title>Saga</title>
      <entry>
        <title>Saga #001</title>
        <id>0B7</id>
        <updated>2026-09-01T10:00:00Z</updated>
        <author><name>Brian K. Vaughan</name></author>
        <content type="text">Первый выпуск.</content>
        <link type="image/jpeg" rel="http://opds-spec.org/image" href="/opds/v1.2/books/0B7/thumbnail"/>
        <link type="image/jpeg" rel="http://opds-spec.org/image/thumbnail" href="/opds/v1.2/books/0B7/thumbnail/small"/>
        <link type="application/zip" rel="http://opds-spec.org/acquisition" href="/opds/v1.2/books/0B7/file/Saga%20001.cbz"/>
        <link type="image/jpeg" rel="http://vaemendis.net/opds-pse/stream"
              href="/api/v1/books/0B7/pages/{pageNumber}?convert=jpeg&amp;zero_based=true"
              pse:count="44" pse:lastRead="12" pse:lastReadDate="2026-09-20T18:30:15.123Z"/>
      </entry>
      <entry>
        <title>Saga #002</title>
        <id>0B8</id>
        <link type="application/x-rar-compressed" rel="http://opds-spec.org/acquisition" href="/opds/v1.2/books/0B8/file"/>
        <link type="image/jpeg" rel="http://vaemendis.net/opds-pse/stream"
              href="https://img.example.org/0B8/{pageNumber}?width={maxWidth}" pse:count="30"/>
      </entry>
      <entry>
        <title>Без страниц</title>
        <id>0B9</id>
        <link type="application/zip" rel="http://opds-spec.org/acquisition" href="/books/0B9/file"/>
        <link rel="http://vaemendis.net/opds-pse/stream" href="/pages/{pageNumber}" pse:count="0"/>
      </entry>
    </feed>
    """

    @Test("Фид Komga: ссылка-поток, число страниц, прогресс; ZIP комикса — CBZ")
    func parseKomga() throws {
        let feed = try OPDSParser.parse(Data(Self.komga.utf8), url: Self.base)
        #expect(feed.entries.count == 3)

        let first = feed.entries[0]
        let stream = try #require(first.pageStream)
        #expect(stream.template == "https://komga.example.org/api/v1/books/0B7/pages/{pageNumber}?convert=jpeg&zero_based=true")
        #expect(stream.count == 44)
        #expect(stream.lastRead == 12)
        let expected = try #require(ISO8601DateFormatter().date(from: "2026-09-20T18:30:15Z")).addingTimeInterval(0.123)
        #expect(abs((stream.lastReadDate ?? .distantPast).timeIntervalSince(expected)) < 0.001)
        #expect(first.isBook)
        #expect(first.preferredFormat == .cbz)
        #expect(first.preferredAcquisition?.url.path == "/opds/v1.2/books/0B7/file/Saga 001.cbz")
        // Поток — не обложка и не раздел.
        #expect(first.navigationURL == nil)
        #expect(first.imageURL?.path == "/opds/v1.2/books/0B7/thumbnail")

        // CBR файлом не взять, но онлайн читать можно.
        let second = feed.entries[1]
        #expect(second.preferredAcquisition == nil)
        #expect(second.pageStream?.count == 30)
        #expect(second.pageStream?.lastRead == nil)

        // Пустой счётчик — потока нет, а обычная ZIP-ссылка без потока — не наш формат.
        #expect(feed.entries[2].pageStream == nil)
        #expect(feed.entries[2].preferredAcquisition == nil)
    }

    @Test("Подстановка шаблона: номер страницы с нуля, ширина, незнакомое убирается")
    func template() {
        let stream = OPDSPageStream(template: "https://img.example.org/0B8/{pageNumber}?width={maxWidth}&t={token}", count: 30)
        #expect(stream.url(page: 0, maxWidth: 1200)?.absoluteString == "https://img.example.org/0B8/0?width=1200&t=")
        #expect(stream.url(page: 29)?.absoluteString == "https://img.example.org/0B8/29?width=2048&t=")
        let komga = OPDSPageStream(template: "https://k.org/api/v1/books/1/pages/{pageNumber}?zero_based=true", count: 5)
        #expect(komga.url(page: 3)?.absoluteString == "https://k.org/api/v1/books/1/pages/3?zero_based=true")
    }

    @Test("С какой страницы начинать: своя закладка или серверная — какая свежее")
    func startPage() {
        let now = Date()
        var stream = OPDSPageStream(template: "https://k.org/{pageNumber}", count: 40, lastRead: 12, lastReadDate: now)
        #expect(stream.startPage(local: nil) == 12)
        #expect(stream.startPage(local: (20, now.addingTimeInterval(60))) == 20)
        #expect(stream.startPage(local: (20, now.addingTimeInterval(-60))) == 12)
        stream.lastReadDate = nil
        #expect(stream.startPage(local: (20, now)) == 20, "без даты у сервера своя закладка важнее")
        stream.lastRead = nil
        #expect(stream.startPage(local: nil) == 0)
        #expect(stream.startPage(local: (99, now)) == 39, "за пределы комикса не уходим")
    }

    @Test("Кэш страниц: сеть один раз, дальше диск; соседи заранее; HTML не кэшируется")
    func cache() async throws {
        PageServerStub.reset()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pse-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let client = OPDSClient(protocolClasses: [PageServerStub.self])
        let stream = OPDSPageStream(template: "https://k.org/pages/{pageNumber}?width={maxWidth}", count: 10)
        let cache = PageStreamCache(stream: stream, client: client, maxWidth: 1000, root: root)
        await cache.prepare()

        // Две одновременные просьбы об одной странице — один запрос.
        async let a = cache.page(3)
        async let b = cache.page(3)
        let (first, second) = try await (a, b)
        #expect(first == PageServerStub.image("/pages/3"))
        #expect(second == first)
        #expect(PageServerStub.count("/pages/3") == 1)
        #expect(cache.isCached(3))

        // Новый экземпляр (как после перезапуска) берёт страницу с диска.
        let again = PageStreamCache(stream: stream, client: client, maxWidth: 1000, root: root)
        #expect(try await again.page(3) == first)
        #expect(PageServerStub.count("/pages/3") == 1)

        // Предзагрузка: одна назад, две вперёд.
        await cache.prefetch(around: 3)
        for _ in 0..<200 where !(cache.isCached(2) && cache.isCached(4) && cache.isCached(5)) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(cache.isCached(2) && cache.isCached(4) && cache.isCached(5))
        #expect(!cache.isCached(6) && !cache.isCached(1))
        #expect(PageServerStub.total() == 4)

        // Край комикса: за последнюю страницу не просим.
        await cache.prefetch(around: 9)
        try await Task.sleep(for: .milliseconds(200))
        #expect(PageServerStub.count("/pages/10") == 0)
        await #expect(throws: OPDSError.self) { try await cache.page(10) }

        // Вместо картинки — страница входа: ошибка, на диск не попадает.
        let login = PageStreamCache(stream: OPDSPageStream(template: "https://k.org/login/{pageNumber}", count: 2),
                                    client: client, root: root)
        await #expect(throws: OPDSError.self) { try await login.page(0) }
        #expect(!login.isCached(0))
    }

    @Test("Кэш сверх лимита: удаляются давние комиксы, текущий остаётся")
    func trim() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pse-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = FileManager.default
        var folders: [URL] = []
        for (index, age) in [300.0, 200.0, 100.0].enumerated() {
            let folder = root.appendingPathComponent("comic\(index)")
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(count: 10_000).write(to: folder.appendingPathComponent("0"))
            try manager.setAttributes([.modificationDate: Date().addingTimeInterval(-age)], ofItemAtPath: folder.path)
            folders.append(folder)
        }
        // Самый старый — текущий: его не трогаем, удаляется следующий по давности.
        PageStreamCache.trim(root: root, limit: 25_000, keeping: folders[0])
        #expect(manager.fileExists(atPath: folders[0].path))
        #expect(!manager.fileExists(atPath: folders[1].path))
        #expect(manager.fileExists(atPath: folders[2].path))
    }

    @Test("Скачанный ZIP с картинками — CBZ, одна картинка — ещё не комикс")
    func sniffComic() {
        #expect(BookSniffer.zipContents(Data("PK..001.jpg..002.jpg..003.png..".utf8)) == .cbz)
        #expect(BookSniffer.zipContents(Data("PK..photo.jpg..".utf8)) == .unknown)
        #expect(BookSniffer.zipContents(Data("PK..book.fb2..cover.jpg..x.jpg".utf8)) == .zip)
    }
}
