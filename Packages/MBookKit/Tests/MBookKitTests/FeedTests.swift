import Foundation
import Testing
@testable import MBookFormats
@testable import MBookLibrary
@testable import MBookSharedUI
@testable import MBookUpdates

/// Подменённая сеть для лент: путь → ответ; запоминает заголовки запросов и их число.
final class FeedStub: URLProtocol, @unchecked Sendable {
    struct Route {
        var status = 200
        var headers: [String: String] = [:]
        var body = Data()
    }

    nonisolated(unsafe) static var routes: [String: Route] = [:]
    nonisolated(unsafe) static var requests: [(path: String, headers: [String: String])] = []
    private static let lock = NSLock()

    static func reset(_ routes: [String: Route] = [:]) {
        lock.lock(); defer { lock.unlock() }
        self.routes = routes
        requests = []
    }

    static func hits(_ path: String) -> Int {
        lock.lock(); defer { lock.unlock() }
        return requests.filter { $0.path == path }.count
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        Self.lock.lock()
        Self.requests.append((url.path, request.allHTTPHeaderFields ?? [:]))
        let route = Self.routes[url.path]
        Self.lock.unlock()
        let found = route ?? Route(status: 404)
        var headers = found.headers
        if headers["Content-Type"] == nil { headers["Content-Type"] = "text/html; charset=utf-8" }
        let response = HTTPURLResponse(url: url, statusCode: found.status, httpVersion: nil, headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: found.body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}

    static var session: URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FeedStub.self]
        return URLSession(configuration: configuration)
    }
}

@Suite("Ленты: разбор", .serialized)
struct FeedParserTests {
    static let rss = """
    <?xml version="1.0" encoding="UTF-8"?>
    <rss version="2.0" xmlns:content="http://purl.org/rss/1.0/modules/content/" xmlns:dc="http://purl.org/dc/elements/1.1/"
         xmlns:atom="http://www.w3.org/2005/Atom">
      <channel>
        <title>Блог Маши</title>
        <link>https://masha.example/</link>
        <atom:link href="https://masha.example/feed" rel="self" type="application/rss+xml"/>
        <language>ru-RU</language>
        <image><title>Логотип</title><url>https://masha.example/logo.png</url></image>
        <item>
          <title>Как я пёк хлеб</title>
          <link>https://masha.example/bread</link>
          <guid isPermaLink="false">post-1</guid>
          <pubDate>Tue, 15 Sep 2026 10:30:00 +0300</pubDate>
          <dc:creator>Маша Иванова</dc:creator>
          <description>Про закваску</description>
          <content:encoded><![CDATA[<p>Полный текст &amp; закваска.</p><p>Второй абзац.</p>]]></content:encoded>
        </item>
        <item>
          <title>Без гуида</title>
          <link>https://masha.example/no-guid</link>
          <pubDate>Wed, 16 Sep 2026 08:00 MSK</pubDate>
          <author>masha@masha.example (Маша)</author>
          <description>&lt;p&gt;Экранированный &lt;b&gt;HTML&lt;/b&gt;&lt;/p&gt;</description>
        </item>
      </channel>
    </rss>
    """

    @Test("RSS 2.0: канал, записи, guid, автор, даты, полный текст и описание")
    func rss2() throws {
        let feed = try FeedParser.parse(Data(Self.rss.utf8))
        #expect(feed.kind == .rss)
        #expect(feed.title == "Блог Маши")
        #expect(feed.siteURL == URL(string: "https://masha.example/"), "atom:link rel=self сайтом не считается")
        #expect(feed.language == "ru")
        #expect(feed.items.count == 2)
        let first = feed.items[0]
        #expect(first.id == "post-1" && first.title == "Как я пёк хлеб")
        #expect(first.link == URL(string: "https://masha.example/bread"))
        #expect(first.author == "Маша Иванова")
        #expect(first.html == "<p>Полный текст &amp; закваска.</p><p>Второй абзац.</p>")
        #expect(first.summary == "Про закваску")
        let date = try #require(first.published)
        #expect(date == Date(timeIntervalSince1970: 1_789_457_400), "10:30 +03:00 = 07:30 UTC")
        let second = feed.items[1]
        #expect(second.id == "https://masha.example/no-guid", "нет guid — адрес статьи")
        #expect(second.author == "Маша")
        #expect(second.html == nil && second.summary == "<p>Экранированный <b>HTML</b></p>")
        #expect(second.published != nil, "дата с MSK и без секунд")
        #expect(second.body == second.summary)
    }

    static let atom = """
    <?xml version="1.0" encoding="utf-8"?>
    <feed xmlns="http://www.w3.org/2005/Atom" xml:lang="en">
      <title type="text">Example Journal</title>
      <link rel="self" href="https://j.example/atom.xml"/>
      <link rel="alternate" type="text/html" href="https://j.example/"/>
      <updated>2026-09-20T12:00:00Z</updated>
      <entry>
        <title type="html">Tom &amp;amp; Jerry &lt;em&gt;again&lt;/em&gt;</title>
        <link rel="replies" href="https://j.example/p1#comments"/>
        <link rel="alternate" href="https://j.example/p1"/>
        <id>tag:j.example,2026:p1</id>
        <published>2026-09-19T08:15:30.250Z</published>
        <updated>2026-09-20T09:00:00Z</updated>
        <author><name>Ann Lee</name><email>ann@j.example</email></author>
        <summary>Short</summary>
        <content type="html">&lt;p&gt;Escaped &lt;b&gt;html&lt;/b&gt; body&lt;/p&gt;</content>
      </entry>
      <entry>
        <title>XHTML entry</title>
        <link href="https://j.example/p2"/>
        <id>tag:j.example,2026:p2</id>
        <updated>2026-09-18T18:00:00+02:00</updated>
        <content type="xhtml"><div xmlns="http://www.w3.org/1999/xhtml"><p>Inline <a href="/x?a=1&amp;b=2">link</a> text</p><ul><li>one</li></ul></div></content>
      </entry>
    </feed>
    """

    @Test("Atom: rel=alternate, тип содержимого html и xhtml, автор во вложенном name")
    func atom() throws {
        let feed = try FeedParser.parse(Data(Self.atom.utf8))
        #expect(feed.kind == .atom && feed.title == "Example Journal" && feed.language == "en")
        #expect(feed.siteURL == URL(string: "https://j.example/"))
        #expect(feed.items.count == 2)
        let first = feed.items[0]
        #expect(first.id == "tag:j.example,2026:p1")
        #expect(first.link == URL(string: "https://j.example/p1"), "replies — не адрес статьи")
        #expect(first.title == "Tom & Jerry again", "type=html: сущности раскрыты, теги сняты")
        #expect(first.author == "Ann Lee")
        #expect(first.html == "<p>Escaped <b>html</b> body</p>")
        #expect(first.summary == "Short")
        let published = try #require(first.published)
        #expect(abs(published.timeIntervalSince1970 - 1_789_805_730.25) < 0.01, "published, а не updated; доли секунды")
        let second = feed.items[1]
        #expect(second.link == URL(string: "https://j.example/p2"), "link без rel — alternate")
        #expect(second.html == #"<p>Inline <a href="/x?a=1&amp;b=2">link</a> text</p><ul><li>one</li></ul>"#)
        #expect(second.published != nil, "нет published — updated со смещением")
    }

    @Test("RSS 1.0 (RDF): записи рядом с каналом")
    func rdf() throws {
        let xml = """
        <?xml version="1.0"?>
        <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#" xmlns="http://purl.org/rss/1.0/" xmlns:dc="http://purl.org/dc/elements/1.1/">
          <channel rdf:about="https://old.example/"><title>Старый сайт</title><link>https://old.example/</link></channel>
          <item rdf:about="https://old.example/1"><title>Первая</title><link>https://old.example/1</link><dc:date>2026-01-02T03:04:05Z</dc:date><dc:creator>Автор</dc:creator></item>
        </rdf:RDF>
        """
        let feed = try FeedParser.parse(Data(xml.utf8))
        #expect(feed.kind == .rdf && feed.title == "Старый сайт" && feed.items.count == 1)
        #expect(feed.items[0].author == "Автор" && feed.items[0].published != nil)
    }

    @Test("Кривой XML: &nbsp; и голый &, управляющие символы, мусор перед корнем — разбирается")
    func sloppyXML() throws {
        let xml = "\u{FEFF}\n\n<?xml version=\"1.0\"?>\n<rss version=\"2.0\"><channel><title>AT&T &amp; друзья&nbsp;— новости</title>"
            + "<item><title>Цена: 5 &euro; &mdash; дёшево\u{0008}</title><link>https://x.example/a?x=1&y=2</link><description>a &copy; b &unknown; c</description></item>"
            + "</channel></rss>"
        let feed = try FeedParser.parse(Data(xml.utf8))
        #expect(feed.title == "AT&T & друзья — новости", "&nbsp; схлопывается в пробел")
        #expect(feed.items.count == 1)
        #expect(feed.items[0].title == "Цена: 5 € — дёшево")
        #expect(feed.items[0].link == URL(string: "https://x.example/a?x=1&y=2"))
        #expect(feed.items[0].summary == "a © b &unknown; c", "известная сущность раскрыта, неизвестная — как написана")
    }

    @Test("Оборванная лента: записи до обрыва сохраняются, флаг «частично»")
    func truncated() throws {
        let xml = "<rss><channel><title>Обрыв</title><item><title>Целая</title><link>https://x.example/1</link></item>"
            + "<item><title>Начатая</title><link>https://x.example/2</link><description>текст без"
        let feed = try FeedParser.parse(Data(xml.utf8))
        #expect(feed.isPartial)
        #expect(feed.items.map(\.title) == ["Целая", "Начатая"])
    }

    @Test("Несовпадение тегов посреди ленты не роняет разбор")
    func mismatchedTags() throws {
        let xml = "<rss><channel><title>T</title><item><title>Один</title><link>https://x.example/1</link></item>"
            + "<item><title>Два</b></title><link>https://x.example/2</link></item></channel></rss>"
        let feed = try FeedParser.parse(Data(xml.utf8))
        #expect(feed.items.first?.title == "Один")
        #expect(feed.isPartial)
    }

    @Test("Не лента: HTML, пустое, JSON — notAFeed")
    func notFeed() {
        for text in ["<!DOCTYPE html><html><body><p>Привет</p></body></html>", "", "{\"items\": []}", "просто текст"] {
            #expect(throws: FeedParseError.notAFeed) { try FeedParser.parse(Data(text.utf8)) }
        }
        #expect(!FeedParser.looksLikeFeed(Data("<html><head><link rel=alternate></head></html>".utf8)))
        #expect(FeedParser.looksLikeFeed(Data(Self.rss.utf8)) && FeedParser.looksLikeFeed(Data(Self.atom.utf8)))
    }

    // MARK: - Кодировки

    static func windows1251(_ xml: String) -> Data {
        xml.data(using: .windowsCP1251)!
    }

    @Test("windows-1251 по объявлению XML")
    func cp1251Declared() throws {
        let xml = "<?xml version=\"1.0\" encoding=\"windows-1251\"?><rss><channel><title>Заметки о хлебе</title>"
            + "<item><title>Ёжик в тумане</title><link>https://x.example/1</link></item></channel></rss>"
        let feed = try FeedParser.parse(Self.windows1251(xml))
        #expect(feed.title == "Заметки о хлебе" && feed.items[0].title == "Ёжик в тумане")
    }

    @Test("Кодировка из заголовка ответа, когда в XML её нет; и по догадке — без всего")
    func cp1251Header() throws {
        let xml = "<rss><channel><title>Привет, мир</title><item><title>Статья</title><link>https://x.example/1</link></item></channel></rss>"
        #expect(try FeedParser.parse(Self.windows1251(xml), charset: "windows-1251").title == "Привет, мир")
        #expect(try FeedParser.parse(Self.windows1251(xml)).title == "Привет, мир", "не UTF-8 и много кириллицы — 1251")
    }

    @Test("Объявлена одна кодировка, байты другие: побеждает то, что читается")
    func lyingDeclaration() throws {
        let xml = "<?xml version=\"1.0\" encoding=\"utf-8\"?><rss><channel><title>Обман</title></channel></rss>"
        #expect(try FeedParser.parse(Self.windows1251(xml)).title == "Обман")
    }

    @Test("UTF-16 с BOM и без, UTF-8 с BOM, ISO-8859-1")
    func otherEncodings() throws {
        let xml = "<?xml version=\"1.0\" encoding=\"UTF-16\"?><rss><channel><title>Sixteen ü</title></channel></rss>"
        #expect(try FeedParser.parse(xml.data(using: .utf16)!).title == "Sixteen ü")
        #expect(try FeedParser.parse(xml.data(using: .utf16LittleEndian)!).title == "Sixteen ü")
        var bom = Data([0xEF, 0xBB, 0xBF])
        bom.append(Data("<rss><channel><title>С BOM</title></channel></rss>".utf8))
        #expect(try FeedParser.parse(bom).title == "С BOM")
        let latin = "<?xml version=\"1.0\" encoding=\"ISO-8859-1\"?><rss><channel><title>Café münchen</title></channel></rss>"
        #expect(try FeedParser.parse(latin.data(using: .isoLatin1)!).title == "Café münchen")
    }

    // MARK: - Даты

    @Test("Даты: RFC 822 в разных видах и ISO 8601")
    func dates() {
        let parser = FeedDateParser()
        let expected = Date(timeIntervalSince1970: 1_789_457_400)  // 2026-09-15 07:30:00 UTC
        for text in [
            "Tue, 15 Sep 2026 07:30:00 GMT", "Tue, 15 Sep 2026 10:30:00 +0300", "15 Sep 2026 10:30:00 MSK", "Tue, 15 Sep 2026 10:30 +0300",
            "Tue, 15 Sep 2026 03:30:00 EDT", "2026-09-15T07:30:00Z", "2026-09-15T10:30:00+03:00", "2026-09-15T07:30:00.000Z", "2026-09-15 07:30:00",
        ] {
            #expect(parser.parse(text) == expected, "\(text)")
        }
        #expect(parser.parse("2026-09-15") == Date(timeIntervalSince1970: 1_789_430_400))
        #expect(parser.parse("вчера") == nil && parser.parse("") == nil)
    }
}

@Suite("Ленты: автообнаружение, OPML, расписание, чистка", .serialized)
struct FeedSupportTests {
    @Test("Ссылки на ленты в <head>: относительные адреса, base, одинарные кавычки, чужие rel и type")
    func discoveryLinks() {
        let html = """
        <html><head><base href="https://site.example/blog/">
        <link rel="stylesheet" href="s.css">
        <link rel="alternate" type="application/rss+xml" title="Все записи" href="/feed.xml">
        <link href='atom' rel='alternate' type='application/atom+xml; charset=utf-8'>
        <link rel="alternate" hreflang="en" href="/en">
        <link rel="alternate" type="application/json" href="/feed.json">
        <!-- <link rel="alternate" type="application/rss+xml" href="/commented"> -->
        <link rel="alternate" type="application/rss+xml" href="/feed.xml">
        </head><body><a href="/feed">RSS</a></body></html>
        """
        let links = FeedDiscovery.links(in: html, base: URL(string: "https://site.example/blog/post")!)
        #expect(links.map(\.url.absoluteString) == ["https://site.example/feed.xml", "https://site.example/blog/atom"])
        #expect(links.first?.title == "Все записи")
    }

    @Test("Ввод адреса: без схемы, feed://, пробелы, не адрес")
    func normalize() {
        #expect(FeedDiscovery.normalized("example.com/feed")?.absoluteString == "https://example.com/feed")
        #expect(FeedDiscovery.normalized("  https://a.example/rss ")?.absoluteString == "https://a.example/rss")
        #expect(FeedDiscovery.normalized("feed://a.example/rss")?.absoluteString == "https://a.example/rss")
        #expect(FeedDiscovery.normalized("feed:https://a.example/rss")?.absoluteString == "https://a.example/rss")
        #expect(FeedDiscovery.normalized("два слова") == nil && FeedDiscovery.normalized("") == nil)
        #expect(FeedDiscovery.normalized("ftp://a.example/x") == nil)
    }

    @Test("OPML: вложенные папки, дубликаты, кривые сущности; экспорт и обратно")
    func opml() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <opml version="1.0"><head><title>Подписки</title></head><body>
          <outline text="Блоги" title="Блоги">
            <outline type="rss" text="Маша &amp; хлеб" xmlUrl="https://masha.example/feed" htmlUrl="https://masha.example/"/>
            <outline type="rss" title="Дубль" xmlUrl="https://masha.example/feed"/>
          </outline>
          <outline type="rss" text="Без названия сайта" XMLURL="a.example/rss.xml"/>
          <outline text="Папка без ленты"/>
        </body></opml>
        """
        let entries = OPML.parse(Data(xml.utf8))
        #expect(entries.count == 2)
        #expect(entries[0].title == "Маша & хлеб" && entries[0].siteURL == URL(string: "https://masha.example/"))
        #expect(entries[1].feedURL.absoluteString == "https://a.example/rss.xml")

        let feeds = entries.map { ArticleFeed(url: $0.feedURL, title: $0.title, siteURL: $0.siteURL) }
        let exported = OPML.export(feeds)
        let again = OPML.parse(exported)
        #expect(again.map(\.feedURL) == entries.map(\.feedURL) && again.map(\.title) == entries.map(\.title))
    }

    @Test("Расписание выпуска: после выбранного дня недели — один раз")
    func digestSchedule() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "UTC"))
        func date(_ day: Int, _ hour: Int = 12) -> Date {
            calendar.date(from: DateComponents(year: 2026, month: 9, day: day, hour: hour))!
        }
        // 2026-09-19 — суббота (7), 2026-09-20 — воскресенье.
        #expect(calendar.component(.weekday, from: date(19)) == 7)
        let lastSaturday = date(12, 0)
        #expect(DigestSchedule.lastOccurrence(of: 7, before: date(19), calendar: calendar) == calendar.date(from: DateComponents(year: 2026, month: 9, day: 19)))
        // Выпускали в прошлую субботу, сегодня суббота — пора.
        #expect(DigestSchedule.isDue(lastDigestAt: lastSaturday.addingTimeInterval(3600), now: date(19), weekday: 7, calendar: calendar))
        // Уже выпустили сегодня утром — второй раз нет; и завтра нет.
        #expect(!DigestSchedule.isDue(lastDigestAt: date(19, 8), now: date(19, 20), weekday: 7, calendar: calendar))
        #expect(!DigestSchedule.isDue(lastDigestAt: date(19, 8), now: date(20), weekday: 7, calendar: calendar))
        // Приложение не открывали до вторника: выпуск за субботу всё равно положен.
        #expect(DigestSchedule.isDue(lastDigestAt: date(12, 8), now: date(22), weekday: 7, calendar: calendar))
        // Подписались в среду — до субботы выпуска нет.
        #expect(!DigestSchedule.isDue(lastDigestAt: date(16), now: date(17), weekday: 7, calendar: calendar))
        #expect(DigestSchedule.isDue(lastDigestAt: nil, now: date(17), weekday: 7, calendar: calendar))
    }

    @Test("Откат после ошибок: 1, 2, 4… часа, не больше суток; Retry-After; успех обнуляет")
    func backoff() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var feed = ArticleFeed(url: URL(string: "https://x.example/feed")!, title: "X", at: now)
        feed.failed("ошибка", at: now)
        #expect(feed.nextCheckAt == now.addingTimeInterval(3600) && feed.failures == 1)
        feed.failed("ошибка", at: now)
        #expect(feed.nextCheckAt == now.addingTimeInterval(7200))
        for _ in 0..<10 { feed.failed("ошибка", at: now) }
        #expect(feed.nextCheckAt == now.addingTimeInterval(24 * 3600) || feed.nextCheckAt == now.addingTimeInterval(32 * 3600))
        feed.failed("429", at: now, retryAfter: 48 * 3600)
        #expect(feed.nextCheckAt == now.addingTimeInterval(48 * 3600))
        #expect(!feed.isDue(at: now.addingTimeInterval(3600), force: false) && feed.isDue(at: now.addingTimeInterval(3600), force: true))
        feed.succeeded(at: now, interval: 3600, etag: "\"v1\"", lastModified: nil)
        #expect(feed.failures == 0 && feed.lastError == nil && feed.etag == "\"v1\"")
        feed.isPaused = true
        #expect(!feed.isDue(at: now.addingTimeInterval(99999), force: true), "приостановленную не трогаем и по кнопке «обновить всё»")
    }

    @Test("Retry-After: секунды и дата, потолок сутки")
    func retryAfter() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(FeedFetcher.retryAfter("120") == 120)
        #expect(FeedFetcher.retryAfter("999999") == 86_400.0)
        #expect(FeedFetcher.retryAfter("мусор") == nil && FeedFetcher.retryAfter(nil) == nil)
        let later = now.addingTimeInterval(600)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        #expect(FeedFetcher.retryAfter(formatter.string(from: later), now: now) == 600)
        #expect(FeedFetcher.charset("application/rss+xml; charset=\"windows-1251\"") == "windows-1251")
        #expect(FeedFetcher.charset("text/xml") == nil)
    }

    // MARK: - Чистка

    static func record(_ title: String, feed: UUID?, age: Int, now: Date, size: Int = 1000, progress: Double = 0) -> BookRecord {
        var record = BookRecord(title: title, authors: [], format: .epub, fileName: "o.epub", fileSize: size, contentHash: title, hasCover: false,
                                addedAt: now.addingTimeInterval(-Double(age) * 86400), progression: progress)
        record.isArticle = true
        record.feedID = feed
        return record
    }

    @Test("Чистка по числу: остаются N последних, свои не считаются и не удаляются")
    func keepLast() {
        let now = Date()
        var feed = ArticleFeed(url: URL(string: "https://x.example/f")!, title: "X")
        feed.retention = .keepLast(2)
        let books = (0..<5).map { Self.record("a\($0)", feed: feed.id, age: $0, now: now) }
        let other = Self.record("чужая", feed: nil, age: 100, now: now)
        var mine = books
        mine[4].progression = 0.5  // начата: защищена автоматически
        let protected = Set(mine.filter { FeedRetention.isProtected($0, hasNotes: false, inCollection: false) }.map(\.id))
        #expect(protected == [mine[4].id])
        let doomed = FeedRetention.plan(books: mine + [other], feeds: [feed], protected: protected, now: now)
        // Новые a0, a1 остаются; a2, a3 — вон; a4 защищена; чужая без ленты нетронута.
        #expect(Set(doomed) == [mine[2].id, mine[3].id])
    }

    @Test("Чистка по дням; цитаты, оценка и коллекция защищают")
    func keepDays() {
        let now = Date()
        var feed = ArticleFeed(url: URL(string: "https://x.example/f")!, title: "X")
        feed.retention = .keepDays(7)
        let fresh = Self.record("свежая", feed: feed.id, age: 1, now: now)
        let old = Self.record("старая", feed: feed.id, age: 30, now: now)
        var rated = Self.record("с оценкой", feed: feed.id, age: 30, now: now)
        rated.rating = 5
        let noted = Self.record("с цитатой", feed: feed.id, age: 30, now: now)
        let shelved = Self.record("в коллекции", feed: feed.id, age: 30, now: now)
        #expect(FeedRetention.isProtected(rated, hasNotes: false, inCollection: false))
        #expect(FeedRetention.isProtected(noted, hasNotes: true, inCollection: false))
        #expect(FeedRetention.isProtected(shelved, hasNotes: false, inCollection: true))
        #expect(!FeedRetention.isProtected(old, hasNotes: false, inCollection: false))
        let protected: Set<UUID> = [rated.id, noted.id, shelved.id]
        let doomed = FeedRetention.plan(books: [fresh, old, rated, noted, shelved], feeds: [feed], protected: protected, now: now)
        #expect(doomed == [old.id])
    }

    @Test("Потолок размера: сначала старые прочитанные, потом старые непрочитанные; подписки нет — не трогаем")
    func storageCap() {
        let now = Date()
        var feed = ArticleFeed(url: URL(string: "https://x.example/f")!, title: "X")
        feed.retention = .keepLast(100)
        var readOld = Self.record("прочитана-старая", feed: feed.id, age: 20, now: now, size: 400)
        readOld.finishedAt = now
        let unreadOld = Self.record("не-прочитана-старая", feed: feed.id, age: 30, now: now, size: 400)
        let unreadNew = Self.record("новая", feed: feed.id, age: 1, now: now, size: 400)
        let orphan = Self.record("без-ленты", feed: UUID(), age: 90, now: now, size: 400)
        let doomed = FeedRetention.plan(books: [readOld, unreadOld, unreadNew, orphan], feeds: [feed], protected: [], now: now, storageCap: 800)
        #expect(doomed == [readOld.id], "1200 → 800: хватает убрать прочитанную")
        let more = FeedRetention.plan(books: [readOld, unreadOld, unreadNew], feeds: [feed], protected: [], now: now, storageCap: 400)
        #expect(more == [readOld.id, unreadOld.id])
    }
}

@Suite("Ленты: обновление и выпуск", .serialized)
struct FeedServiceTests {
    static let base = "https://feed.example"

    static func body(_ title: String, paragraphs count: Int = 6) -> String {
        ArticlesTests.paragraphs(count, title)
    }

    static func rss(_ items: [(id: Int, date: String)], title: String = "Кухня Маши") -> Data {
        let entries = items.map { item in
            """
            <item><title>Статья \(item.id)</title><link>\(base)/post/\(item.id)</link><guid>g\(item.id)</guid>
            <pubDate>\(item.date)</pubDate><content:encoded><![CDATA[\(body("Текст \(item.id)"))]]></content:encoded></item>
            """
        }.joined(separator: "\n")
        return Data("""
        <?xml version="1.0" encoding="UTF-8"?><rss version="2.0" xmlns:content="http://purl.org/rss/1.0/modules/content/">
        <channel><title>\(title)</title><link>\(base)/</link><language>ru</language>\(entries)</channel></rss>
        """.utf8)
    }

    static func service(_ root: URL) -> (ArticleFeedService, LibraryStore) {
        let store = LibraryStore(root: root)
        // Своё хранилище отметок: общее с тестами «Статей» (они идут параллельно) мешало бы обоим.
        let defaults = UserDefaults(suiteName: "feed-tests-\(UUID().uuidString)")!
        return (ArticleFeedService(store: store, root: root, session: FeedStub.session, defaults: defaults), store)
    }

    static func tempRoot() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("feeds-\(UUID().uuidString)")
    }

    @Test("Автообнаружение: страница сайта → ссылка в head → лента; общие пути, если ссылки нет; ошибка, если ленты нет")
    func discover() async throws {
        let root = Self.tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (service, _) = Self.service(root)
        let feed = FeedStub.Route(headers: ["Content-Type": "application/rss+xml"], body: Self.rss([(1, "Tue, 15 Sep 2026 10:00:00 GMT")]))
        FeedStub.reset([
            "/": .init(body: Data(#"<html><head><link rel="alternate" type="application/rss+xml" title="Записи" href="/atom-feed"></head><body>Привет</body></html>"#.utf8)),
            "/atom-feed": feed,
        ])
        let found = try await service.discover("feed.example/")
        #expect(found.feedURL.path == "/atom-feed" && found.feed.title == "Кухня Маши" && found.feed.items.count == 1)

        FeedStub.reset(["/": .init(body: Data("<html><body>без ссылок</body></html>".utf8)), "/rss.xml": feed])
        #expect(try await service.discover("https://feed.example/").feedURL.path == "/rss.xml", "пробуем привычные пути")

        FeedStub.reset(["/": .init(body: Data("<html><body>ничего</body></html>".utf8))])
        await #expect(throws: ArticleFeedService.Failure.self) { try await service.discover("https://feed.example/") }

        // Сразу адрес ленты — без лишних запросов.
        FeedStub.reset(["/direct": feed])
        _ = try await service.discover("https://feed.example/direct")
        #expect(FeedStub.hits("/direct") == 1)
    }

    @Test("Подписка «каждая статья — книга»: три последних на полке, остальные виденные; условный запрос; новая запись — книга")
    func perArticle() async throws {
        let root = Self.tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (service, store) = Self.service(root)
        let dates = (1...5).map { (id: $0, date: "Mon, \(10 + $0) Sep 2026 09:00:00 GMT") }
        let etag = "\"v1\""
        FeedStub.reset(["/feed": .init(headers: ["Content-Type": "application/rss+xml", "ETag": etag], body: Self.rss(dates))])

        let found = try await service.discover("https://feed.example/feed")
        let feed = try await service.subscribe(found, mode: .perArticle)
        #expect(FeedStub.hits("/feed") == 1, "лента после автообнаружения второй раз не запрашивается")

        let books = await store.books()
        #expect(books.count == 3 && books.allSatisfy { $0.feedID == feed.id && $0.isArticle == true })
        #expect(Set(books.map(\.title)) == ["Статья 3", "Статья 4", "Статья 5"], "три последних по дате")
        #expect(books.allSatisfy { $0.sourceURL?.host() == "feed.example" && !$0.checksSource })
        let saved = try #require(await service.feeds.feed(id: feed.id))
        #expect(saved.knownIDs.count == 5 && saved.etag == etag && saved.title == "Кухня Маши")
        #expect(await store.smartCollections().contains { $0.rules == [.article] })

        // Ничего не менялось: сервер отвечает 304 на If-None-Match, статей не прибавилось.
        FeedStub.reset(["/feed": .init(status: 304)])
        let idle = await service.refresh(force: true)
        #expect(idle.articles == 0 && FeedStub.hits("/feed") == 1)
        #expect(FeedStub.requests.first?.headers["If-None-Match"] == etag, "условный запрос")
        #expect(FeedStub.requests.first?.headers["User-Agent"]?.hasPrefix("MBook") == true)
        #expect(await store.books().count == 3)

        // Вышла шестая запись.
        FeedStub.reset(["/feed": .init(headers: ["Content-Type": "application/rss+xml", "ETag": "\"v2\""],
                                       body: Self.rss(dates + [(6, "Sat, 16 Sep 2026 09:00:00 GMT")]))])
        let fresh = await service.refresh(force: true)
        #expect(fresh.articles == 1)
        let after = await store.books()
        #expect(after.count == 4 && after.contains { $0.title == "Статья 6" })
        // И не размножается на следующем обновлении.
        let same = await service.refresh(force: true)
        let total = await store.books().count
        #expect(same.articles == 0 && total == 4)
    }

    @Test("Срок проверки: без force лента, только что проверенная, не запрашивается")
    func politeInterval() async throws {
        let root = Self.tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (service, _) = Self.service(root)
        FeedStub.reset(["/feed": .init(headers: ["Content-Type": "application/rss+xml"], body: Self.rss([(1, "Tue, 15 Sep 2026 10:00:00 GMT")]))])
        let found = try await service.discover("https://feed.example/feed")
        _ = try await service.subscribe(found, mode: .perArticle)
        let before = FeedStub.hits("/feed")
        _ = await service.refresh(force: false)
        #expect(FeedStub.hits("/feed") == before, "раньше, чем через час, — не ходим")
        _ = await service.refresh(force: false, now: Date().addingTimeInterval(2 * 3600))
        #expect(FeedStub.hits("/feed") == before + 1)
    }

    @Test("Ошибка сервера откладывает следующую попытку и показывается в подписке; Retry-After слушаем")
    func failure() async throws {
        let root = Self.tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (service, _) = Self.service(root)
        FeedStub.reset(["/feed": .init(headers: ["Content-Type": "application/rss+xml"], body: Self.rss([(1, "Tue, 15 Sep 2026 10:00:00 GMT")]))])
        let found = try await service.discover("https://feed.example/feed")
        let feed = try await service.subscribe(found, mode: .perArticle)
        FeedStub.reset(["/feed": .init(status: 429, headers: ["Retry-After": "7200"])])
        let now = Date()
        _ = await service.refresh(force: true, now: now)
        let failed = try #require(await service.feeds.feed(id: feed.id))
        #expect(failed.failures == 1 && failed.lastError != nil)
        #expect((failed.nextCheckAt ?? .distantPast) >= now.addingTimeInterval(7200))
        // Дальше он молчит, пока не пройдёт срок.
        _ = await service.refresh(force: false, now: now.addingTimeInterval(3600))
        #expect(FeedStub.hits("/feed") == 1)
    }

    @Test("Короткая запись без текста: полный текст берётся со страницы по ссылке; страница не загрузилась — берём, что в ленте")
    func pageFallback() async throws {
        let root = Self.tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (service, store) = Self.service(root)
        let xml = """
        <rss version="2.0"><channel><title>Анонсы</title><link>\(Self.base)/</link>
        <item><title>Анонс со страницей</title><link>\(Self.base)/2026/bread</link><guid>a</guid><pubDate>Tue, 15 Sep 2026 10:00:00 GMT</pubDate><description>Коротко про хлеб.</description></item>
        <item><title>Анонс без страницы</title><link>\(Self.base)/gone</link><guid>b</guid><pubDate>Wed, 16 Sep 2026 10:00:00 GMT</pubDate><description>\(String(repeating: "Только анонс без продолжения. ", count: 3))</description></item>
        </channel></rss>
        """
        FeedStub.reset([
            "/feed": .init(headers: ["Content-Type": "application/rss+xml"], body: Data(xml.utf8)),
            "/2026/bread": .init(body: Data(ArticlesTests.blog.utf8)),
        ])
        let found = try await service.discover("https://feed.example/feed")
        _ = try await service.subscribe(found, mode: .perArticle)
        #expect(FeedStub.hits("/2026/bread") == 1 && FeedStub.hits("/gone") == 1)
        let books = await store.books()
        #expect(books.count == 2)
        let withPage = try #require(books.first { $0.title == "Анонс со страницей" })
        let document = try await store.open(withPage)
        let text = try await document.spine.asyncMap { try await document.content(of: $0).plainText }.joined()
        #expect(text.contains("Абзац блога"), "текст статьи — со страницы")
        #expect(text.contains("Анонс со страницей"), "заголовок — из ленты")
    }

    @Test("Режим «выпуск»: статьи копятся, выпуск — одной книгой с главами; повторный день — пусто")
    func digest() async throws {
        let root = Self.tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (service, store) = Self.service(root)
        let now = Date()
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        let items = (1...4).map { (id: $0, date: formatter.string(from: now.addingTimeInterval(-Double(5 - $0) * 86400))) }
        FeedStub.reset(["/feed": .init(headers: ["Content-Type": "application/rss+xml"], body: Self.rss(items))])

        let found = try await service.discover("https://feed.example/feed")
        let feed = try await service.subscribe(found, mode: .digest)
        #expect(await store.books().isEmpty, "пока выпуска нет, на полку ничего не ложится")
        let saved = try #require(await service.feeds.feed(id: feed.id))
        #expect(saved.pending.count == 4)
        let pendingDirectory = await service.feeds.pendingDirectory(feed.id)
        #expect((try? FileManager.default.contentsOfDirectory(atPath: pendingDirectory.path).count) == 4)

        // Не день выпуска — ничего.
        let calendar = Calendar.current
        let today = calendar.component(.weekday, from: now)
        let other = today % 7 + 1
        let idle = await service.refresh(force: true, settings: .init(digestWeekday: other), now: now, calendar: calendar)
        let none = await store.books().isEmpty
        #expect(idle.digests == 0 && none)

        // День выпуска настал (неделя прошла с подписки).
        let later = now.addingTimeInterval(8 * 86400)
        let weekday = calendar.component(.weekday, from: later)
        FeedStub.reset(["/feed": .init(status: 304)])
        let report = await service.refresh(force: true, settings: .init(digestWeekday: weekday), now: later, calendar: calendar)
        #expect(report.digests == 1)
        let books = await store.books()
        #expect(books.count == 1)
        let issue = try #require(books.first)
        #expect(issue.feedID == feed.id && issue.isArticle == true && issue.title.hasPrefix("Кухня Маши — "))
        let document = try await store.open(issue)
        #expect(document.spine.count == 4 && document.toc.count == 4, "четыре статьи — четыре главы")
        let after = try #require(await service.feeds.feed(id: feed.id))
        #expect(after.pending.isEmpty && after.lastDigestAt == later)
        #expect((try? FileManager.default.contentsOfDirectory(atPath: pendingDirectory.path).count) == 0, "файлы ожидающих убраны")

        // В тот же день второго выпуска нет.
        let again = await service.refresh(force: true, settings: .init(digestWeekday: weekday), now: later.addingTimeInterval(3600), calendar: calendar)
        let count = await store.books().count
        #expect(again.digests == 0 && count == 1)
    }

    @Test("Чистка при обновлении: лишнее по лимиту уходит, прочитанное защищено отметкой; «всё прочитано»")
    func pruneAndRead() async throws {
        let root = Self.tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (service, store) = Self.service(root)
        let items = (1...3).map { (id: $0, date: "Mon, \(10 + $0) Sep 2026 09:00:00 GMT") }
        FeedStub.reset(["/feed": .init(headers: ["Content-Type": "application/rss+xml"], body: Self.rss(items))])
        let found = try await service.discover("https://feed.example/feed")
        var feed = try await service.subscribe(found, mode: .perArticle)
        #expect(await store.books().count == 3)

        await service.markAllRead(feed.id)
        #expect(await store.books().allSatisfy(\.isFinished))

        feed.retention = .keepLast(1)
        try await service.feeds.save(feed)
        // Одной из прочитанных ставим оценку — её не трогаем.
        let rated = try #require(await store.books().first { $0.title == "Статья 3" })
        await store.setFinished(bookID: rated.id, rating: 5, review: nil)
        let removed = await service.prune()
        let left = await store.books().map(\.title)
        #expect(removed == 1)
        #expect(left.contains("Статья 3") && left.count == 2, "новейшая остаётся по лимиту, с оценкой — по защите")
    }

    @Test("OPML: подписки без сети, повторный импорт пропускает; первое обновление берёт только последние статьи")
    func importOPML() async throws {
        let root = Self.tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (service, store) = Self.service(root)
        let opml = Data("""
        <opml version="2.0"><body><outline type="rss" text="Кухня" xmlUrl="\(Self.base)/feed"/><outline type="rss" text="Пустая" xmlUrl="\(Self.base)/empty"/></body></opml>
        """.utf8)
        let dates = (1...6).map { (id: $0, date: "Mon, \(10 + $0) Sep 2026 09:00:00 GMT") }
        FeedStub.reset(["/feed": .init(headers: ["Content-Type": "application/rss+xml"], body: Self.rss(dates)), "/empty": .init(status: 500)])
        let first = await service.importOPML(opml)
        #expect(first.added == 2 && first.skipped == 0 && FeedStub.requests.isEmpty)
        let second = await service.importOPML(opml)
        #expect(second.added == 0 && second.skipped == 2)

        let report = await service.refresh(force: false)
        #expect(report.articles == 3 && report.failedFeeds == 1, "шесть записей — берём три последние, а не вал из шести")
        #expect(await store.books().count == 3)
        let exported = OPML.parse(await service.exportOPML())
        #expect(exported.count == 2)
    }

    @Test("Отбор новых записей: первая подписка и потолок за одно обновление")
    func selection() {
        let now = Date()
        let items = (0..<15).map { index in
            SyndicationItem(id: "i\(index)", title: "t\(index)", link: nil, published: now.addingTimeInterval(-Double(15 - index) * 86400 * 0.5), author: nil, html: nil, summary: nil)
        }
        let first = ArticleFeedService.select(items, first: true, mode: .perArticle, now: now)
        #expect(first.chosen.map(\.id) == ["i12", "i13", "i14"] && first.skipped.count == 12)
        let regular = ArticleFeedService.select(items, first: false, mode: .perArticle, now: now)
        #expect(regular.chosen.count == 10 && regular.chosen.last?.id == "i14" && regular.skipped.count == 5)
        let digestFirst = ArticleFeedService.select(items, first: true, mode: .digest, now: now)
        #expect(digestFirst.chosen.count == 14 || digestFirst.chosen.count == 15, "выпуск: записи последней недели")
        #expect(digestFirst.chosen.allSatisfy { ($0.published ?? now) >= now.addingTimeInterval(-7 * 86400) })
    }
}

extension Sequence {
    fileprivate func asyncMap<T>(_ transform: (Element) async throws -> T) async rethrows -> [T] {
        var result: [T] = []
        for element in self { result.append(try await transform(element)) }
        return result
    }
}
