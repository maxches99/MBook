import Foundation
import Testing
@testable import MBookOPDS

/// Подменная сеть поиска по каталогам: ответы по полному адресу.
final class CatalogSearchStub: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var routes: [String: String] = [:]
    static let lock = NSLock()

    static func set(_ url: String, _ body: String) {
        lock.lock()
        routes[url] = body
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        Self.lock.lock()
        let body = Self.routes[url.absoluteString]
        Self.lock.unlock()
        let response = HTTPURLResponse(url: url, statusCode: body == nil ? 404 : 200, httpVersion: nil,
                                       headerFields: ["Content-Type": "application/atom+xml"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data((body ?? "").utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@Suite("Поиск по всем каталогам и сведения о книге со страницы")
struct CatalogSearchTests {
    static func feed(_ entries: String, search: String? = nil) -> String {
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <feed xmlns="http://www.w3.org/2005/Atom">
          <id>root</id><title>Каталог</title>
          \(search.map { "<link rel=\"search\" href=\"\($0)\" type=\"application/atom+xml\"/>" } ?? "")
          \(entries)
        </feed>
        """
    }

    static func book(_ id: String, _ title: String, _ author: String) -> String {
        """
        <entry><id>\(id)</id><title>\(title)</title><author><name>\(author)</name></author>
          <link rel="http://opds-spec.org/acquisition" href="/get/\(id).epub" type="application/epub+zip"/></entry>
        """
    }

    @Test("Все каталоги сразу: книги, разделы «Книги» в выдаче, каталог без поиска, запасной запрос по названию")
    func searchAll() async {
        let a = "https://a.search.test"
        let b = "https://b.search.test"
        let c = "https://c.search.test"
        CatalogSearchStub.set("\(a)/opds", Self.feed("", search: "\(a)/search?q={searchTerms}"))
        CatalogSearchStub.set("\(a)/search?q=%D0%A1%D0%BE%D0%BB%D1%8F%D1%80%D0%B8%D1%81%20%D0%9B%D0%B5%D0%BC",
                              Self.feed(Self.book("s1", "Солярис", "Станислав Лем")))
        // Флибуста: выдача — разделы, книги — внутри; по «название фамилия» пусто, по названию — есть.
        CatalogSearchStub.set("\(b)/opds", Self.feed("", search: "\(b)/find/{searchTerms}"))
        CatalogSearchStub.set("\(b)/find/%D0%A1%D0%BE%D0%BB%D1%8F%D1%80%D0%B8%D1%81%20%D0%9B%D0%B5%D0%BC", Self.feed(""))
        CatalogSearchStub.set("\(b)/find/%D0%A1%D0%BE%D0%BB%D1%8F%D1%80%D0%B8%D1%81", Self.feed("""
          <entry><id>books</id><title>Поиск книг</title>
            <link rel="subsection" href="\(b)/find/books" type="application/atom+xml;profile=opds-catalog"/></entry>
          <entry><id>authors</id><title>Поиск авторов</title>
            <link rel="subsection" href="\(b)/find/authors" type="application/atom+xml;profile=opds-catalog"/></entry>
        """))
        CatalogSearchStub.set("\(b)/find/books", Self.feed(Self.book("b1", "Солярис", "Лем Станислав")))
        CatalogSearchStub.set("\(c)/opds", Self.feed(""))

        let client = OPDSClient(protocolClasses: [CatalogSearchStub.self])
        let sources = [a, b, c].map { url in
            CatalogSearch.Source(catalog: OPDSCatalog(title: url, url: URL(string: "\(url)/opds")!), client: client)
        }
        let outcome = await CatalogSearch.search(sources, query: "Солярис Лем", fallback: "Солярис")
        #expect(Set(outcome.results.map(\.entry.id)) == ["s1", "b1"])
        #expect(outcome.unsearchable == [c])
        #expect(outcome.failures.isEmpty)
    }

    @Test("Сведения со страницы: schema.org, потом Open Graph")
    func pageInfo() {
        let base = URL(string: "https://www.livelib.ru/book/1")!
        let jsonLD = """
        <html><head><title>Солярис — Станислав Лем | LiveLib</title>
        <script type="application/ld+json">{"@context":"https://schema.org","@graph":[{"@type":"WebPage"},
          {"@type":"Book","name":"Солярис","author":[{"@type":"Person","name":"Станислав Лем"}],
           "isbn":"978-5-17-000000-1","image":"/covers/1.jpg"}]}</script></head><body></body></html>
        """
        let info = BookPageInfo.parse(html: jsonLD, base: base)
        #expect(info.title == "Солярис")
        #expect(info.authors == ["Станислав Лем"])
        #expect(info.isbn == "978-5-17-000000-1")
        #expect(info.imageURL?.absoluteString == "https://www.livelib.ru/covers/1.jpg")

        let og = """
        <html><head><meta property="og:title" content="Dune &amp; Messiah"/>
        <meta property="books:isbn" content="9780441013593"><meta name="author" content="Frank Herbert">
        <meta property="og:image" content="https://img.test/dune.jpg"></head></html>
        """
        let other = BookPageInfo.parse(html: og, base: base)
        #expect(other.title == "Dune & Messiah")
        #expect(other.authors == ["Frank Herbert"])
        #expect(other.isbn == "9780441013593")
        #expect(other.imageURL?.host() == "img.test")
    }
}
