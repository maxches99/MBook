import Foundation
import Testing
@testable import MBookOPDS
@testable import MBookXML
import MBookFormatEPUB

/// Подменный сайт комиксов: ответы по пути, запоминает заголовки и тела запросов.
final class ComicSiteStub: URLProtocol, @unchecked Sendable {
    struct Seen: Sendable {
        let path: String
        let method: String
        let referer: String?
        let cookie: String?
        let body: String?
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var routes: [String: (Data, String)] = [:]
    nonisolated(unsafe) private static var seen: [Seen] = []

    static func reset(_ newRoutes: [String: (Data, String)]) {
        lock.lock(); routes = newRoutes; seen = []; lock.unlock()
    }

    static var requests: [Seen] {
        lock.lock(); defer { lock.unlock() }
        return seen
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        let key = url.query.map { "\(url.path())?\($0)" } ?? url.path()
        var body = request.httpBody
        if body == nil, let stream = request.httpBodyStream {
            stream.open()
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                data.append(buffer, count: count)
            }
            stream.close()
            body = data
        }
        Self.lock.lock()
        Self.seen.append(Seen(
            path: key, method: request.httpMethod ?? "GET",
            referer: request.value(forHTTPHeaderField: "Referer"),
            cookie: request.value(forHTTPHeaderField: "Cookie"),
            body: body.map { String(decoding: $0, as: UTF8.self) }
        ))
        let route = Self.routes[key] ?? Self.routes[url.path()]
        Self.lock.unlock()
        let response = HTTPURLResponse(
            url: url, statusCode: route == nil ? 404 : 200, httpVersion: nil,
            headerFields: ["Content-Type": route?.1 ?? "text/html"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: route?.0 ?? Data())
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}

    static var configuration: URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ComicSiteStub.self]
        return configuration
    }
}

@Suite("CSS-селекторы")
struct CSSSelectorTests {
    static let page = WebPage.parse("""
    <html><body>
      <div id="main" class="content wide">
        <ul class="list">
          <li class="item first"><a href="/a" data-id="1">Первый</a></li>
          <li class="item"><a href="/b" rel="next chapter">Второй</a></li>
          <li class="item hidden"><a href="/c">Третий</a></li>
        </ul>
        <p lang="ru-RU">Текст</p><span>после</span>
      </div>
      <div class="other"><a href="/x">Чужая</a></div>
    </body></html>
    """)

    func texts(_ selector: String) -> [String] {
        Self.page.select(selector).map(\.collapsedText)
    }

    @Test func tagsClassesAndIDs() {
        #expect(texts("li.item a") == ["Первый", "Второй", "Третий"])
        #expect(texts("#main a") == ["Первый", "Второй", "Третий"])
        #expect(texts("div.content.wide > ul > li.first") == ["Первый"])
        #expect(texts("div > a") == ["Чужая"])
        #expect(texts("li:not(.hidden) a") == ["Первый", "Второй"])
    }

    @Test func attributes() {
        #expect(texts("a[data-id]") == ["Первый"])
        #expect(texts("a[href=\"/b\"]") == ["Второй"])
        #expect(texts("a[rel~=next]") == ["Второй"])
        #expect(texts("a[href^='/']").count == 4)
        #expect(texts("a[href$=c]") == ["Третий"])
        #expect(texts("p[lang|=ru]") == ["Текст"])
    }

    @Test func positionsSiblingsAndText() {
        #expect(texts("li:first-child") == ["Первый"])
        #expect(texts("li:last-child") == ["Третий"])
        #expect(texts("li:nth-child(2)") == ["Второй"])
        #expect(texts("p + span") == ["после"])
        #expect(texts("ul ~ span") == ["после"])
        #expect(texts("li:contains(втор) a") == ["Второй"])
    }

    @Test func alternativesInDocumentOrderWithoutDuplicates() {
        #expect(texts("p, li.first, .item.first") == ["Первый", "Текст"])
    }

    @Test func syntaxErrorsAreReported() {
        #expect(throws: CSSSelector.ParseError.self) { try CSSSelector("div[") }
        #expect(throws: CSSSelector.ParseError.self) { try CSSSelector("a:hover") }
        #expect(throws: CSSSelector.ParseError.self) { try CSSSelector("a,,b") }
    }
}

@Suite("Источник по правилам", .serialized)
struct RuleSourceTests {
    static let base = URL(string: "https://comics.example/")!

    /// Правила в том виде, в каком их пишет пользователь: короткие строки и объекты.
    static let rulesJSON = #"""
    {
      "id": "example",
      "title": "Пример",
      "baseURL": "https://comics.example/",
      "encoding": "windows-1251",
      "cookies": {"adult": "1"},
      "latest": {
        "url": "/page/{page}/",
        "item": "div.card",
        "title": "h3 a",
        "link": "h3 a@href",
        "cover": {"css": "img", "attr": "data-src|src"},
        "next": "a.next@href"
      },
      "search": {
        "url": "/index.php?do=search",
        "method": "POST",
        "body": "subaction=search&story={query}&page={page}",
        "item": "div.card",
        "title": "h3",
        "link": "h3 a@href"
      },
      "series": {
        "title": "h1.title",
        "cover": "div.poster img@src",
        "description": "div.about p",
        "authors": "span.author a",
        "chaptersPage": "a.all-chapters@href",
        "chapters": {
          "item": "ul.chapters li",
          "title": "a",
          "link": "a@href",
          "reverse": true,
          "next": "a.more@href"
        }
      },
      "chapter": {
        "pages": {
          "regex": "window\\.__DATA__\\s*=\\s*(\\{.*?\\});",
          "json": "images[*]",
          "prefix": "//img.comics.example/pages/"
        }
      }
    }
    """#

    static var rules: RuleSource { try! RuleSource.decode(Data(rulesJSON.utf8)) }

    static let listPage = """
    <html><head><meta charset="windows-1251"></head><body>
    <div class="card"><h3><a href="/series/1-alpha.html">Альфа</a></h3><img data-src="/covers/1.jpg" src="/blank.gif"></div>
    <div class="card"><h3><a href="https://comics.example/series/2-beta.html">Бета</a></h3><img src="//cdn.comics.example/2.jpg"></div>
    <div class="card"><h3><a href="/series/1-alpha.html">Альфа (дубль)</a></h3></div>
    <div class="nav"><a class="next" href="/page/2/">Дальше</a></div>
    </body></html>
    """

    static let seriesPage = """
    <html><head><title>Альфа — читать</title></head><body>
    <h1 class="title">Альфа</h1>
    <div class="poster"><img src="/covers/1-big.jpg"></div>
    <div class="about"><p>Первый абзац.</p><p>Второй &amp; последний.</p></div>
    <span class="author"><a>Автор А</a>, <a>Автор Б</a>, <a>Автор А</a></span>
    <a class="all-chapters" href="/series/1-alpha/chapters/">Все главы</a>
    </body></html>
    """

    static let chaptersPage1 = """
    <ul class="chapters">
      <li><a href="/read/1/4/">Глава 4</a></li>
      <li><a href="/read/1/3/">Глава 3</a></li>
    </ul>
    <a class="more" href="/series/1-alpha/chapters/?p=2">Ещё</a>
    """

    static let chaptersPage2 = """
    <ul class="chapters">
      <li><a href="/read/1/2/">Глава 2</a></li>
      <li><a href="/read/1/1/">Глава 1</a></li>
    </ul>
    """

    static let chapterPage = """
    <html><body><div id="reader"></div>
    <script>
      var x = "<div class='fake'>";
      window.__DATA__ = {"id":1,"images":["1\\/001.jpg","1\\/002.jpg","1\\/003.jpg"],"next":null};
    </script>
    </body></html>
    """

    static func cp1251(_ text: String) -> Data { text.data(using: .windowsCP1251)! }

    // MARK: - Разбор без сети

    @Test func rulesDecodeAndValidate() throws {
        let rules = Self.rules
        #expect(rules.latest?.link == Extract(css: "h3 a", attr: "href"))
        #expect(rules.latest?.title == Extract(css: "h3 a"))
        #expect(rules.stringEncoding == .windowsCP1251)
        try rules.validate()

        var broken = rules
        broken.series.title = Extract(css: "h1[")
        #expect(throws: (any Error).self) { try broken.validate() }
    }

    @Test func listPage() throws {
        let rules = try #require(Self.rules.latest)
        let (entries, next) = RuleSourceParser.list(rules, html: Self.listPage, url: Self.base.appending(path: "page/1/"))
        #expect(entries.map(\.title) == ["Альфа", "Бета"])
        #expect(entries.map(\.url.absoluteString) == [
            "https://comics.example/series/1-alpha.html", "https://comics.example/series/2-beta.html",
        ])
        // data-src важнее заглушки в src; адрес без схемы получает схему страницы.
        #expect(entries.map { $0.cover?.absoluteString } == [
            "https://comics.example/covers/1.jpg", "https://cdn.comics.example/2.jpg",
        ])
        #expect(next?.absoluteString == "https://comics.example/page/2/")
    }

    @Test func seriesCard() {
        let url = Self.base.appending(path: "series/1-alpha.html")
        let series = RuleSourceParser.series(Self.rules.series, html: Self.seriesPage, url: url)
        #expect(series.title == "Альфа")
        #expect(series.cover?.absoluteString == "https://comics.example/covers/1-big.jpg")
        #expect(series.description == "Первый абзац.\nВторой & последний.")
        #expect(series.authors == ["Автор А", "Автор Б"])
        #expect(series.chapters.isEmpty)
        #expect(RuleSourceParser.chaptersPage(Self.rules.series, html: Self.seriesPage, url: url)?.path() == "/series/1-alpha/chapters/")
    }

    @Test func seriesWithoutChapterRulesIsOneChapter() {
        let url = Self.base.appending(path: "series/one-shot.html")
        let series = RuleSourceParser.series(SeriesRules(title: Extract(css: "h1")), html: "<h1>Ваншот</h1>", url: url)
        #expect(series.chapters == [RuleSourceChapter(title: "Ваншот", url: url)])
    }

    @Test func pagesFromScriptJSON() {
        let url = Self.base.appending(path: "read/1/1/")
        let (images, next) = RuleSourceParser.pages(Self.rules.chapter, html: Self.chapterPage, url: url)
        #expect(images.map(\.absoluteString) == [
            "https://img.comics.example/pages/1/001.jpg",
            "https://img.comics.example/pages/1/002.jpg",
            "https://img.comics.example/pages/1/003.jpg",
        ])
        #expect(next == nil)
    }

    @Test func pagesFromImagesWithReplacement() {
        let rules = ChapterRules(pages: Extract(
            css: "div.reader img", attr: "data-src|src",
            replace: [.init(pattern: "/thumbs/", with: "/full/")]
        ))
        let html = """
        <div class="reader"><img data-src="/thumbs/1.jpg"><img src=" /thumbs/2.jpg "><img src="data:image/gif;base64,R0"></div>
        """
        let (images, _) = RuleSourceParser.pages(rules, html: html, url: Self.base)
        #expect(images.map(\.path) == ["/full/1.jpg", "/full/2.jpg"])
    }

    @Test func regexInsideItemSeesMarkup() {
        let extract = Extract(css: "div.card", attr: "html", regex: #"data-id="(\d+)""#)
        let html = #"<div class="card" data-id="17"><b>x</b></div><div class="card" data-id="18"></div>"#
        #expect(extract.values(in: WebPage.parse(html), raw: html) == ["17", "18"])
    }

    @Test func jsonPaths() throws {
        let json = #"{"data":{"pages":[{"url":"a.jpg"},{"url":"b.jpg"}],"map":{"10":"j","2":"b","1":"a"}},"n":[1,2]}"#
        #expect(try JSONPath("data.pages[*].url").strings(in: json) == ["a.jpg", "b.jpg"])
        #expect(try JSONPath("data.pages[-1].url").strings(in: json) == ["b.jpg"])
        #expect(try JSONPath("data.map.*").strings(in: json) == ["a", "b", "j"])
        #expect(try JSONPath("n").strings(in: json) == ["1", "2"])
        #expect(try JSONPath("missing.path").strings(in: json).isEmpty)
    }

    @Test func encodings() {
        #expect(RuleSourceParser.percentEncode("Бэтмен 1", encoding: .windowsCP1251) == "%C1%FD%F2%EC%E5%ED%201")
        #expect(RuleSourceParser.percentEncode("Бэтмен", encoding: .utf8) == "%D0%91%D1%8D%D1%82%D0%BC%D0%B5%D0%BD")
        let data = Self.cp1251("<meta charset=\"windows-1251\"><p>Привет</p>")
        #expect(RuleSourceParser.decode(data, declared: nil, contentType: "text/html").contains("Привет"))
        #expect(RuleSourceParser.decode(data, declared: nil, contentType: "text/html; charset=cp1251").contains("Привет"))
    }

    @Test func resolveOddValues() {
        #expect(RuleSourceParser.resolve("javascript:void(0)", base: Self.base) == nil)
        #expect(RuleSourceParser.resolve("#top", base: Self.base) == nil)
        #expect(RuleSourceParser.resolve("/поиск/тест 1.jpg", base: Self.base)?.absoluteString
            == "https://comics.example/%D0%BF%D0%BE%D0%B8%D1%81%D0%BA/%D1%82%D0%B5%D1%81%D1%82%201.jpg")
        #expect(RuleSourceParser.resolve("\"https:\\/\\/x.example\\/1.png\"", base: Self.base)?.absoluteString == "https://x.example/1.png")
    }

    // MARK: - Клиент

    static let image = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1, 2, 3])

    func stubSite() {
        ComicSiteStub.reset([
            "/page/1/": (Self.cp1251(Self.listPage), "text/html"),
            "/index.php?do=search": (Self.cp1251(Self.listPage), "text/html; charset=windows-1251"),
            "/series/1-alpha.html": (Self.cp1251(Self.seriesPage), "text/html"),
            "/series/1-alpha/chapters/": (Self.cp1251(Self.chaptersPage1), "text/html"),
            "/series/1-alpha/chapters/?p=2": (Self.cp1251(Self.chaptersPage2), "text/html"),
            "/read/1/1/": (Data(Self.chapterPage.utf8), "text/html; charset=utf-8"),
            "/pages/1/001.jpg": (Self.image, "image/jpeg"),
            "/pages/1/002.jpg": (Data("<!DOCTYPE html><html>403</html>".utf8), "text/html"),
        ])
    }

    @Test func latestAndSearch() async throws {
        stubSite()
        let client = RuleSourceClient(rules: Self.rules, configuration: ComicSiteStub.configuration)
        let latest = try await client.latest()
        #expect(latest.entries.map(\.title) == ["Альфа", "Бета"])

        let found = try await client.search("Бэтмен", page: 2)
        #expect(found.entries.count == 2)
        let request = try #require(ComicSiteStub.requests.last)
        #expect(request.method == "POST")
        #expect(request.body == "subaction=search&story=%C1%FD%F2%EC%E5%ED&page=2")
        #expect(request.cookie?.contains("adult=1") == true)
    }

    @Test("Раздел: свой адрес, разметка поиска, GET даже при POST-поиске; без списков — ошибка")
    func sections() async throws {
        var rules = Self.rules
        rules.sections = [
            SectionRules(title: "Манга", url: "/catalog/manga/page/{page}/", group: "Типы"),
            SectionRules(title: "Свежее", url: "/fresh/{page}/", layout: "latest"),
        ]
        try rules.validate()
        // Разметка поиска — его блоки и поля, но не его метод и тело.
        let manga = try #require(rules.listRules(for: rules.sections![0]))
        #expect(manga.url == "/catalog/manga/page/{page}/")
        #expect(manga.title == rules.search?.title)
        #expect(manga.method == nil && manga.body == nil)
        #expect(rules.listRules(for: rules.sections![1])?.next == rules.latest?.next)

        ComicSiteStub.reset(["/catalog/manga/page/2/": (Self.cp1251(Self.listPage), "text/html")])
        let client = RuleSourceClient(rules: rules, configuration: ComicSiteStub.configuration)
        let page = try await client.section(rules.sections![0], page: 2)
        #expect(page.entries.count == 2)
        let request = try #require(ComicSiteStub.requests.last)
        #expect(request.method == "GET")

        // Раздел из JSON; без search и latest читать его нечем.
        let json = Self.rulesJSON.replacingOccurrences(
            of: #""series": {"#,
            with: #""sections": [{"title": "Манга", "url": "/m/{page}/"}], "series": {"#)
        var decoded = try RuleSource.decode(Data(json.utf8))
        #expect(decoded.sections?.first?.title == "Манга")
        decoded.latest = nil
        decoded.search = nil
        #expect(throws: RuleSourceError.self) { try decoded.validate() }
    }

    @Test("Подразделы: значения из JSON скрипта, место {filter} в адресе, сужение по группам")
    func filters() async throws {
        let filterRules = #"""
          "sections": [{"title": "Marvel", "url": "/list/p.cat=2/{filter}page/{page}/"}],
          "filters": {
            "url": "/catalog/",
            "json": {"regex": "__XFILTER__\\s*=\\s*(\\{.*?\\})\\s*;?\\s*</script>"},
            "groups": [
              {"title": "Жанр", "item": "filter_items.g.values[*]", "name": {"json": "value"}, "value": {"template": "g={id}/"}},
              {"title": "Статус", "item": "filter_items.st.values[*]", "name": {"json": "value"}, "value": {"template": "st={id}/"}},
              {"title": "Порядок", "values": [{"title": "Новые", "value": "sort=date/"}]}
            ]
          },
          "series": {
        """#
        let rulesJSON = Self.rulesJSON.replacingOccurrences(of: #""series": {"#, with: filterRules)
        let rules = try RuleSource.decode(Data(rulesJSON.utf8))
        try rules.validate()
        let html = #"""
        <html><body><script>window.__XFILTER__ = {"home_url":"\/list","filter_items":{
        "g":{"values":[{"id":17,"value":"боевик"},{"id":29,"value":"драма"},{"id":17,"value":"боевик"}]},
        "st":{"values":[{"id":42,"value":""},{"id":2,"value":"Завершён"}]}}}</script>
        <script>var other = {"a": 1};</script></body></html>
        """#.replacingOccurrences(of: "\n", with: "")
        let groups = RuleSourceParser.filters(try #require(rules.filters), html: html)
        #expect(groups.map(\.title) == ["Жанр", "Статус", "Порядок"])
        #expect(groups[0].values == [FilterValue(title: "боевик", value: "g=17/"), FilterValue(title: "драма", value: "g=29/")])
        // Пустая подпись — не значение.
        #expect(groups[1].values.map(\.value) == ["st=2/"])

        let marvel = try #require(rules.sections?.first)
        #expect(marvel.acceptsFilter)
        // Без подраздела место пустое.
        #expect(rules.listRules(for: marvel)?.url == "/list/p.cat=2/page/{page}/")
        let action = marvel.filtered(by: groups[0].values[0], group: "Жанр")
        #expect(action.title == "Marvel · боевик")
        let finished = action.filtered(by: groups[1].values[0], group: "Статус")
        #expect(rules.listRules(for: finished)?.url == "/list/p.cat=2/g=17/st=2/page/{page}/")
        #expect(finished.appliedFilters == ["Жанр", "Статус"])

        // Списки берутся с `filters.url` один раз и запоминаются.
        ComicSiteStub.reset(["/catalog/": (Data(html.utf8), "text/html; charset=utf-8")])
        let client = RuleSourceClient(rules: rules, configuration: ComicSiteStub.configuration)
        #expect(try await client.filters(for: marvel).count == 3)
        #expect(try await client.filters(for: action).count == 3)
        #expect(ComicSiteStub.requests.count == 1)
        // Раздел без места для подраздела — подразделов нет.
        #expect(try await client.filters(for: SectionRules(title: "Все", url: "/all/{page}/")).isEmpty)
    }

    @Test func seriesFollowsChapterPagesAndReverses() async throws {
        stubSite()
        let client = RuleSourceClient(rules: Self.rules, configuration: ComicSiteStub.configuration)
        let series = try await client.series(Self.base.appending(path: "series/1-alpha.html"))
        #expect(series.title == "Альфа")
        #expect(series.chapters.map(\.title) == ["Глава 1", "Глава 2", "Глава 3", "Глава 4"])
        #expect(ComicSiteStub.requests.map(\.path) == [
            "/series/1-alpha.html", "/series/1-alpha/chapters/", "/series/1-alpha/chapters/?p=2",
        ])
    }

    @Test func chapterStreamsThroughPageCache() async throws {
        stubSite()
        let client = RuleSourceClient(rules: Self.rules, configuration: ComicSiteStub.configuration)
        let chapter = Self.base.appending(path: "read/1/1/")
        let images = try await client.pages(of: chapter)
        #expect(images.count == 3)

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rules-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = client.pageCache(chapter: chapter, images: images, root: root)
        #expect(cache.stream.count == 3)
        await cache.prepare()

        let first = try await cache.page(0)
        #expect(first == Self.image)
        #expect(cache.isCached(0))
        let imageRequest = try #require(ComicSiteStub.requests.last { $0.path == "/pages/1/001.jpg" })
        #expect(imageRequest.referer == chapter.absoluteString)

        // HTML вместо картинки — ошибка, и в кэш не попадает.
        await #expect(throws: (any Error).self) { try await cache.page(1) }
        #expect(!cache.isCached(1))
        await #expect(throws: (any Error).self) { try await cache.page(2) }
    }

    @Test func chapterWithoutImagesIsAnError() async throws {
        ComicSiteStub.reset(["/read/empty/": (Data("<html></html>".utf8), "text/html")])
        let client = RuleSourceClient(rules: Self.rules, configuration: ComicSiteStub.configuration)
        await #expect(throws: RuleSourceClient.Failure.noPages) {
            try await client.pages(of: Self.base.appending(path: "read/empty/"))
        }
    }

    @Test func pagePerPageChapter() async throws {
        var rules = Self.rules
        rules.chapter = ChapterRules(pages: Extract(css: "img.page", attr: "src"), next: Extract(css: "a.next", attr: "href"))
        ComicSiteStub.reset([
            "/r/1": (Data(#"<img class="page" src="/i/1.png"><a class="next" href="/r/2">›</a>"#.utf8), "text/html"),
            "/r/2": (Data(#"<img class="page" src="/i/2.png"><a class="next" href="/r/3">›</a>"#.utf8), "text/html"),
            // Последняя страница ссылается на первую — круг не должен зацикливать.
            "/r/3": (Data(#"<img class="page" src="/i/3.png"><a class="next" href="/r/1">›</a>"#.utf8), "text/html"),
        ])
        let client = RuleSourceClient(rules: rules, configuration: ComicSiteStub.configuration)
        let images = try await client.pages(of: Self.base.appending(path: "r/1"))
        #expect(images.map(\.path) == ["/i/1.png", "/i/2.png", "/i/3.png"])
        #expect(ComicSiteStub.requests.count == 3)
    }

    // MARK: - Главы из JSON

    @Test func chaptersFromPageJSON() throws {
        let rules = SeriesRules(chapters: ChapterListRules(
            item: "chapters[*]",
            json: Extract(regex: #"window\.__DATA__\s*=\s*(\{.*?\});"#),
            title: Extract(json: "title"),
            link: Extract(template: "/reader/{$root.news_id}/{id}")
        ))
        let html = #"""
        <html><body><div class="page__btns"><a href="/reader/3353/1" class="page__btn-read btn">Начать</a></div>
        <script>window.__DATA__ = {"news_id":3353,"chapters":[{"id":21791,"posi":2,"title":"Выпуск #2"},{"id":21771,"posi":1,"title":"Выпуск #1"}],"limit":30};</script>
        </body></html>
        """#
        let parsed = RuleSourceParser.chapters(rules, html: html, url: URL(string: "https://com-x.life/3353-pauchiy-mir-read.html")!)
        #expect(parsed.chapters.map(\.title) == ["Выпуск #2", "Выпуск #1"])
        #expect(parsed.chapters.map(\.url.absoluteString) == [
            "https://com-x.life/reader/3353/21791", "https://com-x.life/reader/3353/21771",
        ])
        try RuleSource(id: "x", title: "x", baseURL: URL(string: "https://com-x.life/")!, series: rules,
                       chapter: ChapterRules(pages: Extract(css: "img"))).validate()
    }

    // MARK: - На полку

    @Test func chapterPacksIntoCBZWithComicInfo() async throws {
        var rules = Self.rules
        rules.chapter = ChapterRules(pages: Extract(css: "img.page", attr: "src"))
        let jpeg = Data([0xFF, 0xD8, 0xFF, 0xE0, 1, 2, 3])
        ComicSiteStub.reset([
            "/cbz/1": (Data(#"<img class="page" src="/cbz/a.png"><img class="page" src="/cbz/b"> "#.utf8), "text/html"),
            "/cbz/a.png": (Self.image, "image/png"),
            "/cbz/b": (jpeg, "image/jpeg"),
        ])
        let client = RuleSourceClient(rules: rules, configuration: ComicSiteStub.configuration)
        let chapter = RuleSourceChapter(title: "Выпуск <1> & всё", url: Self.base.appending(path: "cbz/1"))
        let series = RuleSourceSeries(
            url: Self.base.appending(path: "series/1"), title: "Паучий мир", cover: nil, description: "Про пауков",
            authors: ["Дэн Слотт"], chapters: [chapter]
        )
        let file = try await client.downloadChapter(chapter, series: series, number: 7)
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        #expect(file.pathExtension == "cbz")
        #expect(file.lastPathComponent.hasPrefix("Паучий мир — Выпуск  1  & всё"))

        let archive = try ZIPArchive(data: Data(contentsOf: file))
        #expect(try archive.data(for: "001.png") == Self.image)
        #expect(try archive.data(for: "002.jpg") == jpeg)
        let info = try #require(String(data: try archive.data(for: "ComicInfo.xml"), encoding: .utf8))
        #expect(info.contains("<Series>Паучий мир</Series>"))
        #expect(info.contains("<Number>7</Number>"))
        #expect(info.contains("<Title>Выпуск &lt;1&gt; &amp; всё</Title>"))
        #expect(info.contains("<Writer>Дэн Слотт</Writer>"))
    }

    // MARK: - Проверка «не робот»

    /// Страница-проверка Com-X: 404 после переадресации, скрипт и просьба
    /// включить JavaScript.
    static let comXCheck = """
    <!DOCTYPE html><html><head><title></title></head><body><script>
    var p = {token: "abc"}; crypto.subtle.digest("SHA-256", x);
    </script><noscript><p>Для доступа к сайту необходимо включить JavaScript.</p></noscript></body></html>
    """

    @Test func recognizesBrowserChecks() {
        #expect(RuleSourceParser.isBrowserCheck(status: 404, html: Self.comXCheck, redirected: true))
        #expect(RuleSourceParser.isBrowserCheck(
            status: 403, html: "<!DOCTYPE html><html><head><title>Just a moment...</title></head></html>", redirected: false
        ))
        #expect(RuleSourceParser.isBrowserCheck(
            status: 503, html: "<html><script src=\"/cdn-cgi/challenge-platform/h/b/orchestrate\"></script></html>", redirected: false
        ))
        // Обычная «не найдено» и успешная страница со словами из проверки — нет.
        #expect(!RuleSourceParser.isBrowserCheck(
            status: 404, html: "<!DOCTYPE html><html><body><h1>Не найдено</h1><script>ga()</script></body></html>", redirected: false
        ))
        #expect(!RuleSourceParser.isBrowserCheck(status: 200, html: Self.comXCheck, redirected: true))
        #expect(!RuleSourceParser.isBrowserCheck(status: 404, html: "", redirected: true))
        // Флаг правил: любая страница-ошибка — проверка.
        #expect(RuleSourceParser.isBrowserCheck(
            status: 404, html: "<!DOCTYPE html><html><body>404</body></html>", redirected: false, forced: true
        ))
    }

    @Test func browserSessionCookiesAndAgentGoToRequests() async throws {
        stubSite()
        let client = RuleSourceClient(rules: Self.rules, configuration: ComicSiteStub.configuration)
        let cookie = try #require(HTTPCookie(properties: [
            .domain: "comics.example", .path: "/", .name: "passed", .value: "yes",
        ]))
        await client.adoptBrowserSession(cookies: [cookie], userAgent: "BrowserAgent/1")
        #expect(await client.userAgent == "BrowserAgent/1")
        _ = try await client.latest()
        let request = try #require(ComicSiteStub.requests.last)
        #expect(request.cookie?.contains("passed=yes") == true)
        #expect(request.cookie?.contains("adult=1") == true)
    }

    @Test func checkPageIsBrowserCheckFailure() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CheckSiteStub.self]
        let client = RuleSourceClient(rules: Self.rules, configuration: configuration)
        let page = Self.base.appending(path: "page/2/")
        await #expect(throws: RuleSourceClient.Failure.browserCheck(page)) { try await client.latest(page: 2) }
        #expect(await !client.passesBrowserCheck(page))
    }

    @Test func httpRedirectOnSameSiteStaysHTTPS() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CheckSiteStub.self]
        let client = RuleSourceClient(rules: Self.rules, configuration: configuration)
        _ = try await client.latest()
        let hits = CheckSiteStub.hits
        #expect(hits.contains("https://comics.example/"))
        #expect(!hits.contains("http://comics.example/"))
    }
}

/// Сайт за проверкой: `/page/1/` переадресует на http-главную (как Com-X),
/// главная отвечает пустым списком, остальное — страницей проверки с 404.
final class CheckSiteStub: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var seen: [String] = []
    static var hits: [String] { lock.withLock { seen } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        Self.lock.withLock { Self.seen.append(url.absoluteString) }
        if url.path() == "/page/1/" {
            let target = URL(string: "http://comics.example/")!
            let response = HTTPURLResponse(url: url, statusCode: 301, httpVersion: nil, headerFields: ["Location": target.absoluteString])!
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: target), redirectResponse: response)
            return
        }
        let isHome = url.path() == "/" || url.path().isEmpty
        let response = HTTPURLResponse(
            url: url, statusCode: isHome ? 200 : 404, httpVersion: nil, headerFields: ["Content-Type": "text/html"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data((isHome ? "<html></html>" : RuleSourceTests.comXCheck).utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
