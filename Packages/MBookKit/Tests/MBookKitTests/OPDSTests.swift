import Foundation
import Testing
@testable import MBookOPDS

@Suite("OPDS")
struct OPDSTests {
    static let base = URL(string: "https://books.example.org/opds/catalog")!

    static let atom = """
    <?xml version="1.0" encoding="UTF-8"?>
    <feed xmlns="http://www.w3.org/2005/Atom" xmlns:dc="http://purl.org/dc/terms/" xmlns:opds="http://opds-spec.org/2010/catalog">
      <id>urn:calibre:main</id>
      <title>Моя библиотека</title>
      <icon>/favicon.png</icon>
      <link rel="self" href="/opds/catalog" type="application/atom+xml;profile=opds-catalog;kind=navigation"/>
      <link rel="search" href="/opds/search/{searchTerms}" type="application/atom+xml"/>
      <link rel="next" href="catalog?offset=25" type="application/atom+xml;profile=opds-catalog"/>
      <entry>
        <title>Авторы</title>
        <id>urn:calibre:authors</id>
        <link rel="subsection" href="/opds/navcatalog/authors" type="application/atom+xml;profile=opds-catalog;kind=navigation"/>
        <content type="text">Книги по авторам</content>
      </entry>
      <entry>
        <title>Мёртвые души</title>
        <id>urn:uuid:1</id>
        <author><name>Николай Гоголь</name></author>
        <dc:language>ru</dc:language>
        <summary type="html">&lt;p&gt;Поэма в прозе. &lt;b&gt;Том первый&lt;/b&gt;.&lt;/p&gt;</summary>
        <link rel="http://opds-spec.org/image" href="/get/cover/1.jpg" type="image/jpeg"/>
        <link rel="http://opds-spec.org/image/thumbnail" href="/get/thumb/1.jpg" type="image/jpeg"/>
        <link rel="http://opds-spec.org/acquisition" href="/get/pdf/1" type="application/pdf"/>
        <link rel="http://opds-spec.org/acquisition" href="/get/fb2/1" type="application/x-fictionbook+xml"/>
        <link rel="http://opds-spec.org/acquisition" href="/get/epub/1" type="application/epub+zip"/>
        <link rel="http://opds-spec.org/acquisition/buy" href="/shop/1" type="application/epub+zip"/>
      </entry>
      <entry>
        <title>Только PDF</title>
        <id>urn:uuid:2</id>
        <link rel="http://opds-spec.org/acquisition" href="/get/pdf/2" type="application/pdf"/>
      </entry>
    </feed>
    """

    @Test("Atom: разделы, книги, пагинация, поиск, относительные ссылки")
    func atomFeed() throws {
        let feed = try OPDSParser.parse(Data(Self.atom.utf8), url: Self.base)
        #expect(feed.title == "Моя библиотека")
        #expect(feed.iconURL?.absoluteString == "https://books.example.org/favicon.png")
        #expect(feed.nextURL?.absoluteString == "https://books.example.org/opds/catalog?offset=25")
        #expect(feed.search == .template("https://books.example.org/opds/search/{searchTerms}"))
        #expect(feed.entries.count == 3)

        let authors = feed.entries[0]
        #expect(!authors.isBook)
        #expect(authors.navigationURL?.absoluteString == "https://books.example.org/opds/navcatalog/authors")

        let book = feed.entries[1]
        #expect(book.isBook)
        #expect(book.authors == ["Николай Гоголь"])
        #expect(book.language == "ru")
        #expect(book.summary == "Поэма в прозе. Том первый.")
        #expect(book.thumbnailURL?.path == "/get/thumb/1.jpg")
        #expect(book.imageURL?.path == "/get/cover/1.jpg")
        // EPUB лучше FB2, PDF не открываем, покупку не предлагаем.
        #expect(book.preferredAcquisition?.url.path == "/get/epub/1")
        #expect(book.preferredAcquisition?.format == .epub)

        #expect(feed.entries[2].preferredAcquisition == nil)
    }

    @Test("Не каталог — понятная ошибка с тем, что ответил сервер")
    func notAFeed() {
        #expect(throws: OPDSParser.ParseError.self) {
            try OPDSParser.parse(Data("<html><body>Войдите в систему</body></html>".utf8), url: Self.base)
        }
    }

    @Test("OPDS 2.0: навигация, публикации, авторы в любом виде, картинки")
    func opds2Feed() throws {
        let json = """
        {
          "metadata": {"title": "Каталог 2.0"},
          "links": [
            {"rel": "next", "href": "page2.json", "type": "application/opds+json"},
            {"rel": "search", "href": "/search{?query}", "type": "application/opds+json", "templated": true}
          ],
          "navigation": [{"title": "Новинки", "href": "/new", "type": "application/opds+json"}],
          "publications": [{
            "metadata": {"title": "Шинель", "identifier": "urn:isbn:1",
                         "author": [{"name": "Николай Гоголь"}, "Соавтор"], "language": "ru"},
            "links": [{"rel": "http://opds-spec.org/acquisition/open-access", "href": "/b/1.epub", "type": "application/epub+zip"}],
            "images": [{"href": "/c/big.jpg", "width": 800}, {"href": "/c/small.jpg", "width": 120}]
          }]
        }
        """
        let feed = try OPDSParser.parse(Data(json.utf8), url: Self.base)
        #expect(feed.title == "Каталог 2.0")
        #expect(feed.nextURL?.absoluteString == "https://books.example.org/opds/page2.json")
        #expect(feed.search == .template("https://books.example.org/search?query={searchTerms}"))
        #expect(feed.entries.map(\.title) == ["Новинки", "Шинель"])
        let book = feed.entries[1]
        #expect(book.authors == ["Николай Гоголь", "Соавтор"])
        #expect(book.preferredAcquisition?.url.path == "/b/1.epub")
        #expect(book.thumbnailURL?.path == "/c/small.jpg")
        #expect(book.imageURL?.path == "/c/big.jpg")
    }

    @Test("OpenSearch: шаблон из описания, запрос по-русски, лишние параметры убраны")
    func openSearch() throws {
        let description = """
        <OpenSearchDescription xmlns="http://a9.com/-/spec/opensearch/1.1/">
          <Url type="text/html" template="https://example.org/html?q={searchTerms}"/>
          <Url type="application/atom+xml;profile=opds-catalog" template="/opds/search?q={searchTerms}&amp;page={startPage?}"/>
        </OpenSearchDescription>
        """
        let template = try #require(OpenSearch.template(fromDescription: Data(description.utf8), base: Self.base))
        #expect(template == "https://books.example.org/opds/search?q={searchTerms}&page={startPage?}")
        let url = try #require(OpenSearch.url(from: template, query: "Мёртвые души & Ко"))
        #expect(url.absoluteString == "https://books.example.org/opds/search?q=%D0%9C%D1%91%D1%80%D1%82%D0%B2%D1%8B%D0%B5%20%D0%B4%D1%83%D1%88%D0%B8%20%26%20%D0%9A%D0%BE&page=")
    }

    @Test("Что скачалось: EPUB, FB2, ZIP, страница входа")
    func sniffing() throws {
        let epub = try EPUBTests.makeEPUB()
        // `zip -r` кладёт mimetype не первым: по заголовку это просто ZIP,
        // EPUB видно только по оглавлению архива.
        let head = BookSniffer.format(of: epub.prefix(4096))
        #expect(head == .zip || head == .epub)
        #expect(BookSniffer.zipContents(epub) == .epub)
        #expect(BookSniffer.zipContents(Data("PK..book.fb2..".utf8)) == .zip)
        #expect(BookSniffer.zipContents(Data("PK..photo.jpg..".utf8)) == .unknown)
        #expect(BookSniffer.format(of: Data("<?xml version=\"1.0\"?><FictionBook>".utf8)) == .fb2)
        #expect(BookSniffer.format(of: Data([0x50, 0x4B, 0x03, 0x04, 0, 0])) == .zip)
        if case .html(let preview) = BookSniffer.format(of: Data("<!DOCTYPE html><html><title>Вход</title><body>Войдите</body></html>".utf8)) {
            #expect(preview.contains("вход"))
        } else {
            Issue.record("HTML не распознан")
        }
        #expect(BookSniffer.format(of: Data("%PDF-1.7".utf8)) == .unknown)
    }

    @Test("Поиск каталога по https не опускается на http")
    func searchSchemeUpgrade() {
        let search = URL(string: "http://m.gutenberg.org/ebooks/search.opds/?query=Gogol")!
        let https = URL(string: "https://www.gutenberg.org/ebooks.opds/")!
        #expect(OPDSClient.upgradingScheme(search, like: https).absoluteString
            == "https://m.gutenberg.org/ebooks/search.opds/?query=Gogol")
        let local = URL(string: "http://192.168.1.10:8080/opds")!
        #expect(OPDSClient.upgradingScheme(search, like: local) == search)
    }

    @Test("Перенаправления: не больше пяти и никогда с https на http")
    func redirects() {
        let https = URL(string: "https://a.org/x")!
        let http = URL(string: "http://a.org/x")!
        #expect(RequestPolicy.allowsRedirect(from: https, to: https, count: 1))
        #expect(RequestPolicy.allowsRedirect(from: http, to: https, count: 1))
        #expect(!RequestPolicy.allowsRedirect(from: https, to: http, count: 1))
        #expect(!RequestPolicy.allowsRedirect(from: https, to: https, count: 6))
    }

    @Test("Клиент: фид и загрузка книги с правильным расширением")
    func clientWithFiles() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("opds-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let feedURL = directory.appendingPathComponent("feed.xml")
        try Data(Self.atom.utf8).write(to: feedURL)
        let bookURL = directory.appendingPathComponent("download")
        try EPUBTests.makeEPUB().write(to: bookURL)

        let client = OPDSClient()
        let feed = try await client.feed(at: feedURL)
        #expect(feed.entries.count == 3)

        let file = try await client.download(bookURL) { _ in }
        #expect(file.pathExtension == "epub")
        #expect(FileManager.default.fileExists(atPath: file.path))
    }

    @Test("Фоновая загрузка: пароль только своему хосту и не по http после https")
    func backgroundChallenge() {
        let original = URL(string: "https://books.example.org/get/1.epub")!
        #expect(BackgroundDownloader.mayAnswerChallenge(host: "books.example.org", securely: true, original: original))
        #expect(BackgroundDownloader.mayAnswerChallenge(host: "BOOKS.example.org", securely: true, original: original))
        // Перенаправили на чужой хост — пароль не его.
        #expect(!BackgroundDownloader.mayAnswerChallenge(host: "cdn.example.net", securely: true, original: original))
        // Тот же хост, но уже без TLS.
        #expect(!BackgroundDownloader.mayAnswerChallenge(host: "books.example.org", securely: false, original: original))
        // Домашний Calibre по http — так и задумано.
        let local = URL(string: "http://192.168.1.10:8080/get/1.epub")!
        #expect(BackgroundDownloader.mayAnswerChallenge(host: "192.168.1.10", securely: false, original: local))
        #expect(!BackgroundDownloader.mayAnswerChallenge(host: "192.168.1.10", securely: false, original: nil))
    }

    @Test("Фоновая загрузка: ответ сервера и перенаправление на http")
    func backgroundResponse() {
        let https = URL(string: "https://a.org/book")!
        func response(_ url: URL, _ code: Int) -> HTTPURLResponse {
            HTTPURLResponse(url: url, statusCode: code, httpVersion: nil, headerFields: nil)!
        }
        #expect(BackgroundDownloader.check(response: response(https, 200), original: https) == nil)
        #expect(BackgroundDownloader.check(response: response(https, 401), original: https) == .unauthorized)
        #expect(BackgroundDownloader.check(response: response(https, 404), original: https) == .http(404))
        let downgraded = URL(string: "http://a.org/book")!
        #expect(BackgroundDownloader.check(response: response(downgraded, 200), original: https) == .insecureRedirect)
        #expect(BackgroundDownloader.check(response: response(downgraded, 200), original: downgraded) == nil)
        // Вместо книги — проверка «не робот»: её проходят и повторяют, а не просто
        // сообщают об отказе. Обычная страница 403 остаётся отказом.
        let challenge = Data("<!DOCTYPE html><html><title>Just a moment...</title><script src=/cdn-cgi/challenge-platform/x.js></script></html>".utf8)
        #expect(BackgroundDownloader.check(response: response(https, 403), original: https, body: challenge) == .browserCheck(https))
        let plain = Data("<html><body>Forbidden</body></html>".utf8)
        #expect(BackgroundDownloader.check(response: response(https, 403), original: https, body: plain) == .unauthorized)
    }

    @Test("Фоновая загрузка: задача переживает перезапуск в своём описании")
    func backgroundJob() {
        let job = BackgroundDownloader.Job(url: URL(string: "https://a.org/1.epub")!, catalogID: UUID(), title: "Шинель")
        #expect(BackgroundDownloader.Job(encoded: job.encoded) == job)
        #expect(BackgroundDownloader.Job(encoded: "не JSON") == nil)
        #expect(BackgroundDownloader.Job(encoded: nil) == nil)
    }

    @Test("Входящие: книга с расширением по содержимому, страница входа удаляется")
    func staging() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("in-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let book = root.appendingPathComponent("CFNetworkDownload_1.tmp")
        try EPUBTests.makeEPUB().write(to: book)
        let staged = try BookFile.stage(book, suggestedName: "shinel.bin", into: root)
        #expect(staged.lastPathComponent == "shinel.epub")
        #expect(!FileManager.default.fileExists(atPath: book.path))

        let login = root.appendingPathComponent("CFNetworkDownload_2.tmp")
        try Data("<!DOCTYPE html><html><body>Войдите</body></html>".utf8).write(to: login)
        #expect(throws: OPDSError.self) { try BookFile.stage(login, suggestedName: nil, into: root) }
        #expect(!FileManager.default.fileExists(atPath: login.path))
    }

    @Test("Список каталогов сохраняется, http отмечен как небезопасный")
    func catalogStore() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cat-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = CatalogStore(root: root)
        let calibre = OPDSCatalog(title: "Calibre", url: URL(string: "http://192.168.1.10:8080/opds")!)
        try await store.save(calibre, password: nil)
        #expect(await CatalogStore(root: root).catalogs().map(\.title) == ["Calibre"])
        #expect(calibre.isInsecure)
        try await store.delete(calibre)
        #expect(await store.catalogs().isEmpty)
    }
}
