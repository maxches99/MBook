import Foundation
import Testing
@testable import MBookLibrary
@testable import MBookOPDS
@testable import MBookSharedUI
@testable import MBookUpdates

/// Подменённый AO3: ответы по пути и запросу, счёт запросов, 429 по заказу.
final class AO3Stub: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var routes: [String: Data] = [:]
    nonisolated(unsafe) static var requested: [String] = []
    nonisolated(unsafe) static var agents: [String] = []
    /// Сколько раз подряд ответить 429 на этот путь (с Retry-After: 0).
    nonisolated(unsafe) static var throttle: [String: Int] = [:]

    static func key(_ url: URL) -> String {
        url.query.map { "\(url.path)?\($0)" } ?? url.path
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        let key = Self.key(url)
        Self.requested.append(key)
        Self.agents.append(request.value(forHTTPHeaderField: "User-Agent") ?? "")
        if let left = Self.throttle[url.path], left > 0 {
            Self.throttle[url.path] = left - 1
            let response = HTTPURLResponse(url: url, statusCode: 429, httpVersion: nil, headerFields: ["Retry-After": "0"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        let body = Self.routes[key] ?? Self.routes[url.path]
        let response = HTTPURLResponse(url: url, statusCode: body == nil ? 404 : 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body ?? Data())
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}

    static var session: URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [AO3Stub.self]
        return URLSession(configuration: configuration)
    }
}

@Suite("AO3", .serialized)
struct AO3Tests {
    /// Страница работы в разметке AO3 (сокращённо, но с настоящими классами).
    static func workPage(id: String, title: String, chapters: String, series: String = "") -> String {
        """
        <!DOCTYPE html><html><head><title>\(title) - Archive of Our Own</title>
        <script>var x = "<div class='fake'>"; if (a < b) {}</script></head>
        <body><div id="outer"><div id="main" class="works-show region">
        <div class="work navigation actions"><ul class="work navigation actions">
          <li class="download" aria-haspopup="true"><a href="#">Download</a>
            <ul class="expandable secondary">
              <li><a href="/downloads/\(id)/Title.azw3?updated_at=1700000000">AZW3</a></li>
              <li><a href="/downloads/\(id)/Title.epub?updated_at=1700000000">EPUB</a></li>
              <li><a href="/downloads/\(id)/Title.mobi?updated_at=1700000000">MOBI</a></li>
              <li><a href="/downloads/\(id)/Title.pdf?updated_at=1700000000">PDF</a></li>
              <li><a href="/downloads/\(id)/Title.html?updated_at=1700000000">HTML</a></li>
            </ul></li></ul></div>
        <div class="wrapper"><dl class="work meta group">
          <dt class="rating tags">Rating:</dt><dd class="rating tags"><ul class="commas"><li><a class="tag">Explicit</a></li></ul></dd>
          \(series)
          <dd class="stats"><dl class="stats">
            <dt class="published">Published:</dt><dd class="published">2024-01-02</dd>
            <dt class="words">Words:</dt><dd class="words">12,345</dd>
            <dt class="chapters">Chapters:</dt><dd class="chapters">\(chapters)</dd>
          </dl></dd></dl></div>
        <div id="workskin"><div class="preface group">
          <h2 class="title heading">
            \(title)
          </h2>
          <h3 class="byline heading"><a rel="author" href="/users/writer/pseuds/writer">writer</a>, <a rel="author" href="/users/co/pseuds/co">co</a></h3>
        </div></div></div></div></body></html>
        """
    }

    static let seriesMeta = """
    <dt class="series">Series:</dt><dd class="series"><span class="series">
      <span class="position">Part 2 of <a href="/series/777">The Long Road</a></span></span></dd>
    """

    static func seriesPage(ids: [String], next: String? = nil) -> String {
        let blurbs = ids.map { id in
            """
            <li id="work_\(id)" class="work blurb group work-\(id) user-1" role="article">
              <div class="header module"><h4 class="heading"><a href="/works/\(id)">Work \(id)</a> by
                <a rel="author" href="/users/writer/pseuds/writer">writer</a></h4></div>
              <dl class="stats"><dt class="chapters">Chapters:</dt><dd class="chapters">1/1</dd></dl>
            </li>
            """
        }.joined()
        let pagination = next.map { #"<ol class="pagination actions"><li class="next"><a rel="next" href="\#($0)">Next →</a></li></ol>"# } ?? ""
        return """
        <html><body><div id="main" class="series-show region">
        <h2 class="heading">The Long Road</h2>
        <dl class="series meta group"><dt>Creator:</dt><dd><a rel="author" href="/users/writer/pseuds/writer">writer</a></dd></dl>
        <ul class="series work index group">\(blurbs)</ul>\(pagination)
        </div></body></html>
        """
    }

    @Test("Ссылки: работа, глава, взрослое содержание, коллекция, серия; скачивание — не работа")
    func links() {
        func link(_ text: String) -> AO3.Link? { AO3.link(URL(string: text)!) }
        #expect(link("https://archiveofourown.org/works/123") == .work("123"))
        #expect(link("https://archiveofourown.org/works/123/chapters/456") == .work("123"))
        #expect(link("https://archiveofourown.org/works/123?view_adult=true") == .work("123"))
        #expect(link("https://archiveofourown.org/collections/fest2024/works/55") == .work("55"))
        #expect(link("https://www.archiveofourown.org/series/9876") == .series("9876"))
        #expect(link("https://archiveofourown.org/downloads/123/Title.epub?updated_at=1") == nil)
        #expect(link("https://archiveofourown.org/users/writer") == nil)
        #expect(link("https://example.org/works/123") == nil)
        #expect(AO3.workPage("5").absoluteString == "https://archiveofourown.org/works/5?view_adult=true")
    }

    @Test("Страница работы: ссылка на EPUB, счётчик глав, название, авторы, серия")
    func work() {
        let url = URL(string: "https://archiveofourown.org/works/123?view_adult=true")!
        let work = AO3.parseWork(Self.workPage(id: "123", title: "Stars &amp; Sea", chapters: "5/?", series: Self.seriesMeta), url: url)
        #expect(work.epub?.absoluteString == "https://archiveofourown.org/downloads/123/Title.epub?updated_at=1700000000")
        #expect(work.chapters == AO3.Chapters(published: 5, total: nil))
        #expect(work.title == "Stars & Sea")
        #expect(work.authors == ["writer", "co"])
        #expect(work.series == [AO3.SeriesRef(id: "777", title: "The Long Road", position: 2)])
        #expect(!work.isRestricted && !work.isAdultGate)

        #expect(AO3.Chapters("12/12")?.isComplete == true)
        #expect(AO3.Chapters("1,024/?")?.published == 1024)
        #expect(AO3.Chapters(" 3 / 10 ") == AO3.Chapters(published: 3, total: 10))
        #expect(AO3.Chapters("—") == nil)
        // Новая разметка: опубликованные главы — ссылкой на последнюю.
        let linked = Self.workPage(id: "1", title: "T", chapters: #"<a href="/works/1/chapters/9">7</a>/20"#)
        #expect(AO3.parseWork(linked, url: url).chapters == AO3.Chapters(published: 7, total: 20))
    }

    @Test("Вопрос о взрослом содержании и закрытая работа")
    func gates() {
        let gate = """
        <html><body><div id="main"><p class="caution">This work could have adult content. If you continue, you have agreed
        that you are willing to see such content.</p>
        <ul class="actions"><li><a href="/works/123?view_adult=true">Yes, Continue</a></li></ul></div></body></html>
        """
        let adult = AO3.parseWork(gate, url: URL(string: "https://archiveofourown.org/works/123")!)
        #expect(adult.isAdultGate && adult.epub == nil)

        let login = """
        <html><body><div class="flash notice">Sorry, you don't have permission to access the page you were trying to reach. Please log in.</div>
        <form id="new_user" action="/users/login" method="post"><input name="user[login]"></form></body></html>
        """
        let closed = AO3.parseWork(login, url: URL(string: "https://archiveofourown.org/users/login?restricted=true")!)
        #expect(closed.isRestricted && !closed.isAdultGate)
    }

    @Test("Серия: работы по порядку, следующая страница")
    func series() {
        let url = URL(string: "https://archiveofourown.org/series/777")!
        let page = AO3.parseSeries(Self.seriesPage(ids: ["30", "10", "20", "10"], next: "/series/777?page=2"), url: url)
        #expect(page.id == "777")
        #expect(page.title == "The Long Road")
        #expect(page.authors == ["writer"])
        #expect(page.works.map(\.id) == ["30", "10", "20"])
        #expect(page.works.first?.title == "Work 30")
        #expect(page.next?.absoluteString == "https://archiveofourown.org/series/777?page=2")
    }

    @Test("Retry-After: секунды и дата")
    func retryAfter() {
        #expect(AO3.retryAfter("120") == 120)
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        #expect(AO3.retryAfter("Tue, 14 Nov 2023 22:13:20 GMT", now: now) == 0)
        #expect(AO3.retryAfter("Tue, 14 Nov 2023 22:13:50 GMT", now: now) == 30)
        #expect(AO3.retryAfter("") == nil)
    }

    static func epub() throws -> Data {
        try Data(contentsOf: CorpusTests.directory.appendingPathComponent("epub-basic.epub"))
    }

    @Test("Серия на полку: по порядку, с серией и номером; 429 — подождать; уже добавленные — без запросов")
    @MainActor
    func importSeries() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ao3-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LibraryStore(root: root)
        let epub = try Self.epub()
        // Разные файлы, чтобы не склеились в дубликат: хвост после конца ZIP читателю не мешает.
        AO3Stub.routes = [
            "/series/777": Data(Self.seriesPage(ids: ["1"], next: "/series/777?page=2").utf8),
            "/series/777?page=2": Data(Self.seriesPage(ids: ["2"]).utf8),
            "/works/1?view_adult=true": Data(Self.workPage(id: "1", title: "One", chapters: "3/3").utf8),
            "/works/2?view_adult=true": Data(Self.workPage(id: "2", title: "Two", chapters: "2/?").utf8),
            "/downloads/1/Title.epub": epub,
            "/downloads/2/Title.epub": epub + Data("x".utf8),
        ]
        AO3Stub.requested = []
        AO3Stub.agents = []
        AO3Stub.throttle = ["/works/2": 1]
        let importer = AO3Importer(store: store, client: AO3Client(session: AO3Stub.session, pagePause: 0), pause: 0)
        var seen: [Int] = []
        let (title, report) = try await importer.importSeries("777") { done, _, _ in seen.append(done) }
        #expect(title == "The Long Road")
        #expect(report.added.count == 2, "\(report.failures)")
        #expect(seen == [0, 1, 2])
        let books = await store.books().sorted { ($0.seriesIndex ?? 0) < ($1.seriesIndex ?? 0) }
        #expect(books.map(\.series) == ["The Long Road", "The Long Road"])
        #expect(books.map(\.seriesIndex) == [1, 2])
        #expect(books.map(\.sourceURL) == [AO3.workURL("1"), AO3.workURL("2")])
        #expect(books.map(\.sourceChapters) == [3, 2])
        #expect(AO3Stub.requested.filter { $0 == "/works/2?view_adult=true" }.count == 2, "после 429 — повтор")
        #expect(AO3Stub.agents.allSatisfy { $0 == AO3Client.userAgent })

        AO3Stub.requested = []
        let again = try await importer.importSeries("777") { _, _, _ in }
        #expect(again.report.skipped == 2)
        #expect(!AO3Stub.requested.contains { $0.hasPrefix("/works/") || $0.hasPrefix("/downloads/") })
    }

    @Test("Закрытая работа: сайт отправил на вход — понятная ошибка")
    @MainActor
    func restricted() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ao3-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        // Редирект на /users/login подменить проще ответом с таким адресом — разбор смотрит на итоговый адрес
        // и на текст страницы.
        AO3Stub.routes = ["/works/5?view_adult=true": Data("<p>This work is only available to registered users of the Archive.</p>".utf8)]
        AO3Stub.throttle = [:]
        let importer = AO3Importer(store: LibraryStore(root: root), client: AO3Client(session: AO3Stub.session), pause: 0)
        await #expect(throws: AO3Client.Failure.restricted) { try await importer.importWork("5") }
    }

    @Test("Обновление: главы по счётчику на странице, файл — только когда прибавились")
    func update() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ao3-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LibraryStore(root: root)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("ao3-\(UUID().uuidString).epub")
        try Self.epub().write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        guard case .imported(let record) = try await store.importBook(from: file) else { Issue.record("не импортировалась"); return }
        await store.setSource(bookID: record.id, url: AO3.workURL("9"))
        await store.setSourceChapters(bookID: record.id, count: 3)

        AO3Stub.throttle = [:]
        AO3Stub.requested = []
        AO3Stub.routes = [
            "/works/9?view_adult=true": Data(Self.workPage(id: "9", title: "Nine", chapters: "3/?").utf8),
            "/downloads/9/Title.epub": try Self.epub() + Data("new".utf8),
        ]
        let updater = BookUpdater(store: store, ao3: AO3Client(session: AO3Stub.session))
        let same = try #require(await store.books().first)
        #expect(try await updater.check(same) == nil)
        #expect(!AO3Stub.requested.contains { $0.hasPrefix("/downloads/") }, "глав столько же — файл не качаем")

        AO3Stub.routes["/works/9?view_adult=true"] = Data(Self.workPage(id: "9", title: "Nine", chapters: "5/?").utf8)
        let update = try #require(try await updater.check(same))
        #expect(update.addedChapters == 2)
        #expect(update.sourceChapters == 5)
        #expect(update.summary(russian: true) == "+2 главы")
        try? FileManager.default.removeItem(at: update.file.deletingLastPathComponent())
    }
}
