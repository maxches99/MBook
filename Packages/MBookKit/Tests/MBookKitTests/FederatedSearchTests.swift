import Foundation
import MBookDomain
import Testing
@testable import MBookLibrary
@testable import MBookOPDS

/// Подставной каталог без сети: фиды по адресу, задержка, ошибка; считает запросы
/// и сколько их шло одновременно — всего и на хост.
final class StubTransport: CatalogTransport, @unchecked Sendable {
    enum Reply {
        case feed(OPDSFeed)
        case error(any Error)
    }

    private let lock = NSLock()
    private var replies: [String: Reply] = [:]
    let delay: Duration
    private(set) var requested: [String] = []
    private static let counters = NSLock()
    nonisolated(unsafe) private static var running: [String: Int] = [:]
    nonisolated(unsafe) private static var total = 0
    nonisolated(unsafe) static var maxPerHost: [String: Int] = [:]
    nonisolated(unsafe) static var maxTotal = 0

    init(delay: Duration = .zero) {
        self.delay = delay
    }

    static func resetCounters() {
        counters.lock()
        running = [:]
        total = 0
        maxPerHost = [:]
        maxTotal = 0
        counters.unlock()
    }

    func set(_ url: String, _ reply: Reply) {
        lock.withLock { replies[url] = reply }
    }

    var requestCount: Int {
        lock.withLock { requested.count }
    }

    func feed(at url: URL) async throws -> OPDSFeed {
        let host = url.host() ?? ""
        Self.counters.withLock {
            Self.running[host, default: 0] += 1
            Self.total += 1
            Self.maxPerHost[host] = max(Self.maxPerHost[host] ?? 0, Self.running[host]!)
            Self.maxTotal = max(Self.maxTotal, Self.total)
        }
        defer {
            Self.counters.withLock {
                Self.running[host, default: 1] -= 1
                Self.total -= 1
            }
        }
        let reply = lock.withLock {
            requested.append(url.absoluteString)
            return replies[url.absoluteString]
        }
        if delay > .zero { try await Task.sleep(for: delay) }
        switch reply {
        case .feed(let feed)?: return feed
        case .error(let error)?: throw error
        case nil: throw OPDSError.http(404)
        }
    }

    func searchURL(for search: OPDSSearch, query: String, feedURL: URL?) async throws -> URL? {
        guard case .template(let template) = search else { return nil }
        return OpenSearch.url(from: template, query: query)
    }
}

@Suite("Поиск по всем каталогам сразу (ADR-114)", .serialized)
struct FederatedSearchTests {
    static func catalog(_ name: String, host: String? = nil, user: String? = nil) -> OPDSCatalog {
        OPDSCatalog(id: UUID(), title: name, url: URL(string: "https://\(host ?? name).test/opds")!, username: user)
    }

    static func book(_ id: String, _ title: String, _ authors: [String], formats: [String] = ["epub"], host: String = "x") -> OPDSEntry {
        let types = ["epub": "application/epub+zip", "fb2": "application/x-fictionbook+xml", "fb2.zip": "application/fb2+zip"]
        return OPDSEntry(id: id, title: title, authors: authors, acquisitions: formats.map {
            OPDSAcquisition(url: URL(string: "https://\(host).test/get/\(id).\($0)")!, type: types[$0] ?? "", rel: "http://opds-spec.org/acquisition")
        })
    }

    /// Каталог с поиском: корень с шаблоном и выдача по запросу.
    static func searchable(_ catalog: OPDSCatalog, _ transport: StubTransport, query: String, books: [OPDSEntry]) {
        let base = "https://\(catalog.url.host()!)"
        transport.set(catalog.url.absoluteString, .feed(OPDSFeed(title: catalog.title, url: catalog.url,
                                                                  search: .template("\(base)/search?q={searchTerms}"))))
        let url = OpenSearch.url(from: "\(base)/search?q={searchTerms}", query: query)!
        transport.set(url.absoluteString, .feed(OPDSFeed(title: "Выдача", url: url, entries: books)))
    }

    static func collect(_ stream: AsyncStream<FederatedSearch.Update>, into board: inout FederatedSearch.Board) async -> [FederatedSearch.Update] {
        var updates: [FederatedSearch.Update] = []
        for await update in stream {
            updates.append(update)
            board.apply(update)
        }
        return updates
    }

    @Test("Каталоги с поиском, без поиска, с 401, без пароля и с ошибкой: у каждого свой статус")
    func statuses() async {
        let flibusta = Self.catalog("flibusta")
        let gutenberg = Self.catalog("gutenberg")
        let plain = Self.catalog("plain")
        let closed = Self.catalog("closed", user: "max")
        let remote = Self.catalog("remote", user: "max")
        let broken = Self.catalog("broken")
        let transport = StubTransport()
        Self.searchable(flibusta, transport, query: "Солярис", books: [
            Self.book("1", "Солярис", ["Станислав Лем"]),
            OPDSEntry(id: "authors", title: "Авторы", navigationURL: URL(string: "https://flibusta.test/a")),
        ])
        Self.searchable(gutenberg, transport, query: "Солярис", books: [])
        transport.set(plain.url.absoluteString, .feed(OPDSFeed(title: "Без поиска", url: plain.url)))
        transport.set(closed.url.absoluteString, .error(OPDSError.unauthorized))
        transport.set(broken.url.absoluteString, .error(OPDSError.http(500)))

        let targets = [flibusta, gutenberg, plain, closed, remote, broken].map {
            FederatedSearch.Target(catalog: $0, transport: transport, lacksPassword: $0.id == remote.id)
        }
        var board = FederatedSearch.Board(catalogs: targets.map(\.catalog))
        let updates = await Self.collect(FederatedSearch.run(targets, query: "Солярис"), into: &board)

        let status = Dictionary(uniqueKeysWithValues: board.groups.map { ($0.catalog.id, $0.status) })
        #expect(status[flibusta.id] == .found(1))
        #expect(status[gutenberg.id] == .found(0))
        #expect(status[plain.id] == .unsupported)
        #expect(status[closed.id] == .needsLogin)
        #expect(status[remote.id] == .needsLogin)
        if case .failed? = status[broken.id] {} else { Issue.record("ошибка сервера — не «failed»: \(String(describing: status[broken.id]))") }
        #expect(!board.isRunning)
        // Каталог без пароля на устройстве не запрашивался вовсе.
        #expect(!transport.requested.contains(remote.url.absoluteString))
        // Сначала «ищу», потом итог — у каждого опрошенного каталога.
        let flibustaSteps = updates.filter { $0.catalogID == flibusta.id }.map(\.status)
        #expect(flibustaSteps == [.waiting, .searching, .found(1)])
        // Разделы выдачи («Авторы») — не книги.
        #expect(board.hits.map(\.entry.title) == ["Солярис"])
        let skipped = Set(board.skipped.map(\.catalog.id))
        #expect(skipped == [plain.id, closed.id, remote.id])
    }

    @Test("Каталог без поиска запоминается: второй запрос его не трогает, корень с поиском не грузится заново")
    func capabilitiesRemembered() async {
        let plain = Self.catalog("plain")
        let good = Self.catalog("good")
        let transport = StubTransport()
        transport.set(plain.url.absoluteString, .feed(OPDSFeed(title: "Без поиска", url: plain.url)))
        Self.searchable(good, transport, query: "Дюна", books: [Self.book("d", "Дюна", ["Фрэнк Герберт"])])
        let capabilities = FederatedSearch.Capabilities()
        let targets = [plain, good].map { FederatedSearch.Target(catalog: $0, transport: transport) }
        for await _ in FederatedSearch.run(targets, query: "Дюна", capabilities: capabilities) {}
        #expect(transport.requestCount == 3)

        var board = FederatedSearch.Board(catalogs: [plain, good])
        _ = await Self.collect(FederatedSearch.run(targets, query: "Дюна", capabilities: capabilities), into: &board)
        // Только выдача хорошего каталога: ни корней, ни каталога без поиска.
        #expect(transport.requestCount == 4)
        #expect(board.groups[0].status == .unsupported)
        #expect(board.groups[1].status == .found(1))

        // Адрес каталога поменялся — узнаём заново.
        var moved = plain
        moved.url = URL(string: "https://plain.test/new")!
        #expect(await capabilities.search(for: moved) == nil)
    }

    @Test("Срок на каталог: медленный — «не ответил вовремя», быстрые не ждут его")
    func timeout() async {
        let slow = Self.catalog("slow")
        let fast = Self.catalog("fast")
        let slowTransport = StubTransport(delay: .seconds(5))
        let fastTransport = StubTransport()
        Self.searchable(slow, slowTransport, query: "x", books: [])
        Self.searchable(fast, fastTransport, query: "x", books: [Self.book("1", "Икс", [])])
        let targets = [
            FederatedSearch.Target(catalog: slow, transport: slowTransport),
            FederatedSearch.Target(catalog: fast, transport: fastTransport),
        ]
        var board = FederatedSearch.Board(catalogs: [slow, fast])
        let started = ContinuousClock.now
        let updates = await Self.collect(
            FederatedSearch.run(targets, query: "x", options: .init(timeout: .milliseconds(200))), into: &board)
        #expect(ContinuousClock.now - started < .seconds(3))
        #expect(board.groups[0].status == .timedOut)
        #expect(board.groups[1].status == .found(1))
        // Быстрый ответил раньше медленного.
        let finals = updates.filter(\.status.isFinished).map(\.catalogID)
        #expect(finals == [fast.id, slow.id])
    }

    @Test("Параллельность: не больше двух на хост и не больше заданного всего")
    func concurrency() async {
        StubTransport.resetCounters()
        let transport = StubTransport(delay: .milliseconds(40))
        // Пять каталогов на одном хосте (разные пути одного сервера) и три на других.
        var catalogs: [OPDSCatalog] = []
        for n in 0..<5 {
            let catalog = OPDSCatalog(title: "shared \(n)", url: URL(string: "https://shared.test/opds/\(n)")!)
            transport.set(catalog.url.absoluteString, .feed(OPDSFeed(title: "", url: catalog.url,
                                                                      search: .template("https://shared.test/s\(n)?q={searchTerms}"))))
            transport.set("https://shared.test/s\(n)?q=q", .feed(OPDSFeed(title: "", url: catalog.url)))
            catalogs.append(catalog)
        }
        for name in ["a", "b", "c"] {
            let catalog = Self.catalog(name)
            Self.searchable(catalog, transport, query: "q", books: [])
            catalogs.append(catalog)
        }
        let targets = catalogs.map { FederatedSearch.Target(catalog: $0, transport: transport) }
        var board = FederatedSearch.Board(catalogs: catalogs)
        _ = await Self.collect(FederatedSearch.run(targets, query: "q", options: .init(maxConcurrent: 3, perHost: 2)), into: &board)
        #expect(board.groups.allSatisfy { $0.status == .found(0) })
        #expect((StubTransport.maxPerHost["shared.test"] ?? 0) <= 2)
        #expect(StubTransport.maxTotal <= 3)
        #expect(StubTransport.maxTotal >= 2)
    }

    @Test("Отмена: читатель потока ушёл — запросы к каталогам отменены, поток закрыт")
    func cancellation() async {
        let slow = Self.catalog("slow")
        let transport = StubTransport(delay: .seconds(10))
        Self.searchable(slow, transport, query: "x", books: [])
        let started = ContinuousClock.now
        let reader = Task {
            var last: FederatedSearch.Status?
            for await update in FederatedSearch.run([.init(catalog: slow, transport: transport)], query: "x") {
                last = update.status
            }
            return last
        }
        try? await Task.sleep(for: .milliseconds(100))
        reader.cancel()
        let last = await reader.value
        #expect(ContinuousClock.now - started < .seconds(3))
        // Итога нет: отменённый поиск не пишет «ошибку» в доску нового.
        #expect(last == .searching)
    }

    @Test("Выдача из ссылок на карточки (как у Gutenberg): карточки открываются, разделы и «Book 01» в названии — не раздел книг")
    func resolvedLinks() async {
        let gutenberg = Self.catalog("gutenberg")
        let transport = StubTransport()
        let base = "https://gutenberg.test"
        transport.set(gutenberg.url.absoluteString, .feed(OPDSFeed(title: "PG", url: gutenberg.url,
                                                                    search: .template("\(base)/search?q={searchTerms}"))))
        let link = { (path: String, title: String) in
            OPDSEntry(id: path, title: title, navigationURL: URL(string: "\(base)/\(path)"))
        }
        let results = URL(string: "\(base)/search?q=tolstoy")!
        transport.set(results.absoluteString, .feed(OPDSFeed(title: "Books: tolstoy", url: results, entries: [
            link("authors", "Authors"), link("2600", "War and Peace"), link("2600b1", "War and Peace, Book 01: 1805"),
            link("1399", "Anna Karenina"),
        ])))
        transport.set("\(base)/authors", .feed(OPDSFeed(title: "Authors", url: results, entries: [link("a/1", "Tolstoy")])))
        for (path, title) in [("2600", "War and Peace"), ("2600b1", "War and Peace, Book 01: 1805"), ("1399", "Anna Karenina")] {
            transport.set("\(base)/\(path)", .feed(OPDSFeed(title: title, url: results, entries: [
                Self.book(path, title, ["Tolstoy, Leo"], host: "gutenberg"), link("similar/\(path)", "Readers also downloaded…"),
            ])))
        }
        var board = FederatedSearch.Board(catalogs: [gutenberg])
        let target = FederatedSearch.Target(catalog: gutenberg, transport: transport)
        _ = await Self.collect(FederatedSearch.run([target], query: "tolstoy"), into: &board)
        #expect(board.groups[0].status == .found(3))
        #expect(board.hits.map(\.entry.title) == ["War and Peace", "War and Peace, Book 01: 1805", "Anna Karenina"])

        // Без разрешения открывать карточки — как раньше: пусто.
        var plain = FederatedSearch.Board(catalogs: [gutenberg])
        _ = await Self.collect(FederatedSearch.run([target], query: "tolstoy", options: .init(resolveLinks: 0)), into: &plain)
        #expect(plain.groups[0].status == .found(0))
    }

    @Test("Доска: итог не откатывается запоздалым «ищу», чужие обновления игнорируются")
    func board() {
        let a = Self.catalog("a")
        var board = FederatedSearch.Board(catalogs: [a])
        board.apply(.init(catalogID: a.id, status: .found(2), entries: [Self.book("1", "Один", []), Self.book("2", "Два", [])]))
        board.apply(.init(catalogID: a.id, status: .searching))
        board.apply(.init(catalogID: UUID(), status: .failed("чужой")))
        #expect(board.groups[0].status == .found(2))
        #expect(board.hitCount == 2)
        #expect(!board.isRunning)
    }

    // MARK: - Одним списком

    @Test("Одна книга из разных каталогов схлопнута по названию и фамилии; форматы — лучший первым")
    func merged() {
        let flibusta = Self.catalog("flibusta")
        let gutenberg = Self.catalog("gutenberg")
        let calibre = Self.catalog("calibre")
        var board = FederatedSearch.Board(catalogs: [flibusta, gutenberg, calibre])
        board.apply(.init(catalogID: flibusta.id, status: .found(2), entries: [
            Self.book("f1", "Война и мир. Том 1", ["Толстой Лев Николаевич"], formats: ["fb2.zip", "fb2"], host: "flibusta"),
            Self.book("f2", "Анна Каренина", ["Лев Толстой"], formats: ["fb2"], host: "flibusta"),
        ]))
        board.apply(.init(catalogID: gutenberg.id, status: .found(2), entries: [
            Self.book("g1", "«Война и мир» (Том 1)", ["Leo Tolstoy", "Лев Толстой"], formats: ["epub"], host: "gutenberg"),
            Self.book("g2", "Война и мир. Том 2", ["Лев Толстой"], formats: ["epub"], host: "gutenberg"),
        ]))
        board.apply(.init(catalogID: calibre.id, status: .found(1), entries: [
            // Та же «Война и мир», но другого автора — другая книга.
            Self.book("c1", "Война и мир", ["Пётр Иванов"], formats: ["epub"], host: "calibre"),
        ]))
        let merged = board.merged { hits in
            Duplicates.clusters(hits) { Duplicates.MatchKey(title: $0.entry.title, authors: $0.entry.authors) }
        }
        #expect(merged.map(\.title) == ["Война и мир. Том 1", "Анна Каренина", "Война и мир. Том 2", "Война и мир"])
        let first = merged[0]
        #expect(first.catalogs.map(\.id) == [flibusta.id, gutenberg.id])
        #expect(first.offers.map(\.format) == [.epub, .fb2zip, .fb2])
        #expect(first.offers[0].catalog.id == gutenberg.id)
    }

    @Test("Пометки: «уже на полке» по тому же ключу, что дубликаты; «уже качается» по любой ссылке")
    func marks() {
        let shelfBook = BookRecord(title: "Солярис (fb2)", authors: ["Лем, Станислав"], format: .fb2,
                                   fileName: "s.fb2", fileSize: 1, contentHash: "s", hasCover: false)
        let audio = BookRecord(title: "Дюна", authors: ["Фрэнк Герберт"], format: .audio,
                               fileName: "d.m4b", fileSize: 1, contentHash: "d", hasCover: false)
        let shelf = Duplicates.ShelfIndex([shelfBook, audio])
        let a = Self.catalog("a")
        let hits = [
            FederatedSearch.Hit(catalog: a, entry: Self.book("1", "Солярис", ["Станислав Лем"])),
            FederatedSearch.Hit(catalog: a, entry: Self.book("2", "Дюна", ["Frank Herbert", "Фрэнк Герберт"])),
            FederatedSearch.Hit(catalog: a, entry: Self.book("3", "Солярис", ["Иван Петров"])),
        ]
        let onShelf: (FederatedSearch.Hit) -> Bool = { shelf.contains(title: $0.entry.title, authors: $0.entry.authors) }
        #expect(onShelf(hits[0]))
        // Аудиокнига на полке — не текст: как у дубликатов.
        #expect(!onShelf(hits[1]))
        #expect(!onShelf(hits[2]))

        let downloading: Set<URL> = [hits[1].entry.acquisitions[0].url]
        let merged = FederatedSearch.Merged(hits: [hits[0]])
        let isDownloading: (URL) -> Bool = { downloading.contains($0) }
        let solaris = merged.marks(onShelf: onShelf, isDownloading: isDownloading)
        #expect(solaris == FederatedSearch.Marks(onShelf: true, downloading: false))
        let dune = FederatedSearch.Merged(hits: [hits[1]]).marks(onShelf: onShelf, isDownloading: isDownloading)
        #expect(dune == FederatedSearch.Marks(onShelf: false, downloading: true))
    }

    @Test("Ключ сопоставления: регистр, «ё», приписки в скобках, порядок имени; разные тома — разные книги")
    func matchKey() {
        let key = Duplicates.MatchKey.init(title:authors:isAudio:)
        #expect(Duplicates.sameBook(key("Ёлка (fb2)", ["Толстой Лев"], false), key("елка", ["Лев Николаевич Толстой"], false)))
        #expect(!Duplicates.sameBook(key("Война и мир. Том 1", ["Лев Толстой"], false), key("Война и мир. Том 2", ["Лев Толстой"], false)))
        #expect(!Duplicates.sameBook(key("", [], false), key("", [], false)))
        #expect(Duplicates.clusters(["a", "b", "a"]) { key($0, [], false) } == [[0, 2], [1]])
    }
}
