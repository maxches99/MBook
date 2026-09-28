import Foundation
import Testing
@testable import MBookLibrary

/// Подменная сеть сведений о книгах: ответы по полному адресу, счётчик запросов,
/// «нет сети» для отдельных адресов.
final class MetadataStub: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var routes: [String: Data] = [:]
    nonisolated(unsafe) static var offline: Set<String> = []
    nonisolated(unsafe) static var hits: [String: Int] = [:]
    nonisolated(unsafe) static var agents: Set<String> = []
    static let lock = NSLock()

    static func set(_ url: URL, _ data: Data) {
        lock.withLock { routes[url.absoluteString] = data }
    }

    static func setOffline(_ url: URL) {
        lock.withLock { _ = offline.insert(url.absoluteString) }
    }

    static func hitCount(_ url: URL) -> Int {
        lock.withLock { hits[url.absoluteString] ?? 0 }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        let (body, isOffline) = Self.lock.withLock { () -> (Data?, Bool) in
            Self.hits[url.absoluteString, default: 0] += 1
            if let agent = request.value(forHTTPHeaderField: "User-Agent") { Self.agents.insert(agent) }
            return (Self.routes[url.absoluteString], Self.offline.contains(url.absoluteString))
        }
        if isOffline {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: body == nil ? 404 : 200, httpVersion: nil,
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body ?? Data())
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@Suite("Сведения о книгах: FantLab и Open Library")
struct MetadataLookupTests {
    static let directory = Bundle.module.resourceURL!.appendingPathComponent("Fixtures/Metadata")

    static func fixture(_ name: String) throws -> Data {
        try Data(contentsOf: directory.appendingPathComponent(name))
    }

    static func book(_ title: String, _ authors: [String], language: String? = nil, hasCover: Bool = false) -> BookRecord {
        var record = BookRecord(title: title, authors: authors, language: language, format: .fb2, fileName: "book.fb2",
                                fileSize: 1, contentHash: UUID().uuidString, hasCover: hasCover)
        record.language = language
        return record
    }

    // MARK: - Разбор ответов (сохранённые ответы сервисов, 28.09.2026)

    @Test("FantLab: выдача поиска — только книги, рецензии и статьи отброшены")
    func fantLabSearch() throws {
        let labyrinth = try FantLab.parseSearch(Self.fixture("fantlab-search-labirint.json"))
        #expect(labyrinth.count == 1, "статьи, рецензии и «прочее» — не книги")
        let first = try #require(labyrinth.first)
        #expect(first.remoteID == "1242")
        #expect(first.title == "Лабиринт отражений")
        #expect(first.authors == ["Сергей Лукьяненко"])
        #expect(first.year == 1997)
        #expect(first.kind == "роман")
        #expect(first.coverURL?.absoluteString == "https://fantlab.ru/images/editions/small/187638")
        #expect(first.link.absoluteString == "https://fantlab.ru/work1242")

        let watch = try FantLab.parseSearch(Self.fixture("fantlab-search-dozor.json"))
        #expect(watch.map(\.remoteID) == ["1255", "1973507"], "сценарий, комикс, рецензии — мимо")
        #expect(watch[0].popularity == 11850)
    }

    @Test("FantLab: произведение — аннотация без разметки, жанры, ISBN изданий, ближайший цикл")
    func fantLabWork() throws {
        let details = try FantLab.parseWork(Self.fixture("fantlab-work-1242.json"))
        #expect(details.title == "Лабиринт отражений")
        #expect(details.authors == ["Сергей Лукьяненко"])
        #expect(details.year == 1997)
        #expect(details.annotation?.hasPrefix("Тестовая аннотация номер 1:") == true)
        #expect(details.annotation?.contains("\r") == false)
        #expect(details.tags.prefix(3) == ["Фантастика", "Киберпанк", "Приключенческое"])
        #expect(details.coverURL?.absoluteString == "https://fantlab.ru/images/editions/big/187638?r=1550451495")
        #expect(details.isbn == "9785170994311", "ISBN издания с обложки")
        #expect(details.isbns.contains("9785170047208"))
        #expect(details.isbns.contains(BookMatching.normalizedISBN("5-237-00878-X")!), "ISBN-10 — в виде ISBN-13")
        #expect(details.series == SeriesRef(source: .fantLab, id: "6414", name: "Диптаун"))
        #expect(details.seriesIndex == nil, "номер знает только состав цикла")
    }

    @Test("FantLab: цикл по порядку, «вне основной нумерации» — без номера")
    func fantLabCycle() throws {
        let cycle = try FantLab.parseCycle(Self.fixture("fantlab-work-6414.json"))
        #expect(cycle.ref.name == "Диптаун")
        #expect(cycle.entries.map(\.title) == ["Лабиринт отражений", "Фальшивые зеркала", "Прозрачные витражи", "Горячий старт"])
        #expect(cycle.entries.map(\.index) == [1, 2, nil, nil])
        #expect(cycle.entries[3].authors == ["Владимир Васильев"])
        #expect(cycle.index(of: "1257") == 2)
    }

    @Test("Open Library: поиск, работа с серией, серия целиком, поиск по ISBN")
    func openLibrary() throws {
        let found = try OpenLibrary.parseSearch(Self.fixture("openlibrary-search-guards.json"))
        #expect(found.count == 3)
        let guards = found[0]
        #expect(guards.remoteID == "/works/OL453735W")
        #expect(guards.authors == ["Terry Pratchett"])
        #expect(guards.year == 1989)
        #expect(guards.series == "Discworld")
        #expect(guards.seriesIndex == 8)
        #expect(guards.popularity == 58)
        #expect(guards.link.absoluteString == "https://openlibrary.org/works/OL453735W")

        let details = try OpenLibrary.parseWork(Self.fixture("openlibrary-work-OL453735W.json"), candidate: guards)
        #expect(details.annotation?.hasPrefix("Test description: made-up text") == true)
        #expect(details.series == SeriesRef(source: .openLibrary, id: "OL339711L", name: "Discworld"))
        #expect(details.seriesIndex == 8)
        #expect(details.coverURL?.absoluteString == "https://covers.openlibrary.org/b/id/13095550-L.jpg?default=false")
        #expect(!details.tags.isEmpty && details.tags.count <= 6)
        #expect(details.isbn == nil, "у работы нет «своего» ISBN")

        let series = try OpenLibrary.parseSeries(Self.fixture("openlibrary-series-OL339711L.json"), ref: details.series!)
        #expect(series.entries.count == 41)
        #expect(series.entries.prefix(3).map(\.title) == ["The Colour of Magic", "The Light Fantastic", "Equal Rites"])
        #expect(series.entries.map(\.index) == (1...41).map(Double.init))

        let byISBN = try OpenLibrary.parseSearch(Self.fixture("openlibrary-isbn-9780441478026.json"))
        #expect(byISBN.map(\.title) == ["The Left Hand of Darkness"])
        #expect(byISBN[0].isbns.contains("9780441478026"))
    }

    @Test("Описание Open Library: ссылки Markdown и сноски — прочь")
    func plainText() {
        let text = "[Comment by Kim][1]:\r\nOne of my favorite novels.\r\n\r\n\r\n  [1]: https://example.org/x"
        #expect(JSONField.plainText(text) == "Comment by Kim:\nOne of my favorite novels.")
        #expect(JSONField.plainText("[b]Жирный[/b] и [url=https://x]ссылка[/url]&nbsp;&laquo;да&raquo;") == "Жирный и ссылка «да»")
    }

    // MARK: - Выбор источника и уверенность

    @Test("Источник по языку книги: русский — FantLab, остальные — Open Library, без языка — по буквам")
    func preferredSource() {
        #expect(MetadataSource.preferred(for: Self.book("Дюна", [], language: "ru")) == .fantLab)
        #expect(MetadataSource.preferred(for: Self.book("Dune", [], language: "en-US")) == .openLibrary)
        #expect(MetadataSource.preferred(for: Self.book("Кобзар", [], language: "uk")) == .fantLab)
        #expect(MetadataSource.preferred(for: Self.book("Пикник на обочине", [])) == .fantLab)
        #expect(MetadataSource.preferred(for: Self.book("Roadside Picnic", [])) == .openLibrary)
    }

    @Test("Уверенно: одно совпадение по названию и автору, ISBN, явный фаворит; иначе — на выбор")
    func pick() throws {
        let watch = try FantLab.parseSearch(Self.fixture("fantlab-search-dozor.json"))
        // Роман и одноимённое стихотворение: у романа в тысячу раз больше оценок.
        guard case .confident(let novel) = MetadataPick.decide(Self.book("Ночной дозор", ["Лукьяненко Сергей"]), candidates: watch) else {
            Issue.record("роман не выбран")
            return
        }
        #expect(novel.remoteID == "1255")

        let guards = try OpenLibrary.parseSearch(Self.fixture("openlibrary-search-guards.json"))
        #expect(MetadataPick.decide(Self.book("Guards! Guards!", ["Pratchett, Terry"]), candidates: guards)
                == .confident(guards[0]))
        // Автор не тот — не уверены, но показываем, что нашлось.
        guard case .uncertain(let list) = MetadataPick.decide(Self.book("Guards! Guards!", ["Someone Else"]), candidates: guards) else {
            Issue.record("чужой автор принят за совпадение")
            return
        }
        #expect(list.count == 3)
        // Два равных кандидата — не угадываем.
        var twin = guards[0]
        twin.remoteID = "/works/OL1W"
        #expect(MetadataPick.decide(Self.book("Guards! Guards!", ["Terry Pratchett"]), candidates: [guards[0], twin])
                == .uncertain([guards[0], twin]))
        // ISBN решает сам, даже без автора.
        var byISBN = Self.book("Левая рука тьмы", [])
        byISBN.isbn = "0441478026"
        let lefthand = try OpenLibrary.parseSearch(Self.fixture("openlibrary-isbn-9780441478026.json"))
        #expect(MetadataPick.decide(byISBN, candidates: lefthand) == .confident(lefthand[0]))
        #expect(MetadataPick.decide(byISBN, candidates: []) == .none)
    }

    // MARK: - Было / станет и «только пустые поля»

    static func labyrinthDetails() throws -> MetadataDetails {
        var details = try FantLab.parseWork(fixture("fantlab-work-1242.json"))
        details.seriesIndex = 1
        return details
    }

    @Test("Сравнение: пустое отмечено, заполненное — нет, одинаковое не показывается")
    func changes() throws {
        let details = try Self.labyrinthDetails()
        var record = Self.book("Лабиринт отражений", ["Лукьяненко Сергей"], hasCover: true)
        record.annotation = "Своя аннотация"
        let changes = MetadataMerge.changes(for: record, details: details)
        #expect(changes.map(\.field) == [.cover, .authors, .series, .year, .annotation, .tags, .isbn], "название совпало — строки нет")
        #expect(changes.first { $0.field == .series }?.proposed == "Диптаун · 1")
        #expect(MetadataMerge.defaultSelection(changes) == [.series, .year, .tags], "обложка, авторы, аннотация заполнены; ISBN — только вручную")

        let applied = MetadataMerge.apply(details, to: record, fields: [.series, .year, .tags])
        #expect(applied.series == "Диптаун")
        #expect(applied.seriesIndex == 1)
        #expect(applied.year == 1997)
        #expect(applied.annotation == "Своя аннотация")
        #expect(applied.authors == ["Лукьяненко Сергей"])
        #expect(applied.isbn == nil)
        #expect(MetadataMerge.apply(details, to: record, fields: [.isbn, .title]).isbn == "9785170994311")
    }

    @Test("Пакет: заполняются только пустые поля, серия без номера получает номер")
    func onlyEmptyFields() throws {
        let details = try Self.labyrinthDetails()
        let empty = Self.book("Лабиринт отражений", ["Сергей Лукьяненко"])
        #expect(MetadataMerge.fillableFields(empty, details: details) == [.cover, .series, .year, .annotation, .tags])

        var full = empty
        full.hasCover = true
        full.series = "Диптаун"
        full.seriesIndex = 3
        full.year = 1996
        full.annotation = "Моя"
        full.tags = ["Моё"]
        #expect(MetadataMerge.fillableFields(full, details: details).isEmpty, "заполненное не трогаем, даже если иначе")

        var noIndex = full
        noIndex.seriesIndex = nil
        #expect(MetadataMerge.fillableFields(noIndex, details: details) == [.series])
        #expect(MetadataMerge.apply(details, to: noIndex, fields: [.series]).seriesIndex == 1)

        var otherSeries = noIndex
        otherSeries.series = "Мой цикл"
        #expect(MetadataMerge.fillableFields(otherSeries, details: details).isEmpty, "другая серия — своя, не трогаем")
    }

    // MARK: - Цикл и «Хочу прочитать»

    @Test("Цикл: что на полке, чего нет; недостающие — в «Хочу прочитать» один раз")
    func seriesAndWishlist() async throws {
        let cycle = try FantLab.parseCycle(Self.fixture("fantlab-work-6414.json"))
        let books = [Self.book("Лабиринт отражений", ["Лукьяненко Сергей"])]
        let wished = [WishlistItem(title: "Горячий старт", authors: ["Васильев Владимир"])]
        #expect(cycle.shelved(in: books).keys.sorted() == ["1242"])
        let missing = cycle.missing(books: books, wishlist: wished)
        #expect(missing.map(\.title) == ["Фальшивые зеркала", "Прозрачные витражи"])

        let item = cycle.wishlistItem(missing[0])
        #expect(item.series == "Диптаун")
        #expect(item.seriesIndex == 2)
        #expect(item.recommendedBy == "FantLab")
        #expect(item.link?.absoluteString == "https://fantlab.ru/work1257")

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("metadata-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LibraryStore(root: root)
        #expect(try await store.addToWishlist(missing.map { cycle.wishlistItem($0) }) == 2)
        #expect(try await store.addToWishlist(missing.map { cycle.wishlistItem($0) }) == 0, "второй раз — ничего")
        #expect(await store.wishlist().count == 2)
    }

    // MARK: - Сеть: подменённые ответы

    static func client(_ cache: URL?) -> MetadataClient {
        MetadataClient(cacheDirectory: cache, protocolClasses: [MetadataStub.self], spacing: [:], fallbackSpacing: .zero)
    }

    @Test("Пакетное дополнение по подменённой сети: FantLab, номер из цикла, название не трогается")
    func autoFillThroughStub() async throws {
        let record = Self.book("Лабиринт отражений", ["Лукьяненко Сергей"], language: "ru")
        MetadataStub.set(FantLab.searchURL(MetadataLookup.query(for: record)), try Self.fixture("fantlab-search-labirint.json"))
        MetadataStub.set(FantLab.workURL("1242"), try Self.fixture("fantlab-work-1242.json"))
        MetadataStub.set(FantLab.cycleURL("6414"), try Self.fixture("fantlab-work-6414.json"))
        #expect(MetadataLookup.query(for: record) == "Лабиринт отражений Лукьяненко Сергей")

        let lookup = MetadataLookup(client: Self.client(nil))
        let outcome = await lookup.autoFill(record)
        guard case .filled(let filled, let fields, let details) = outcome else {
            Issue.record("книга не дополнилась: \(outcome)")
            return
        }
        #expect(fields == [.cover, .series, .year, .annotation, .tags])
        #expect(filled.title == record.title)
        #expect(filled.authors == record.authors)
        #expect(filled.series == "Диптаун")
        #expect(filled.seriesIndex == 1)
        #expect(details.coverURL != nil)
        #expect(MetadataStub.agents.contains(MetadataClient.userAgent))

        // Всё уже есть — «без изменений».
        var full = MetadataMerge.apply(details, to: record, fields: MetadataMerge.batchFields.subtracting([.authors]))
        full.hasCover = true
        let again = await lookup.autoFill(full)
        guard case .unchanged = again else {
            Issue.record("заполненная книга должна остаться как есть: \(again)")
            return
        }
    }

    @Test("Кэш: второй раз без сети; нет сети — старый ответ, а без него — понятная ошибка")
    func cacheAndOffline() async throws {
        let cache = FileManager.default.temporaryDirectory.appendingPathComponent("metadata-cache-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: cache) }
        let url = OpenLibrary.workURL("/works/OL453735W-cache")
        MetadataStub.set(url, try Self.fixture("openlibrary-work-OL453735W.json"))

        _ = try await Self.client(cache).data(url)
        _ = try await Self.client(cache).data(url)
        #expect(MetadataStub.hitCount(url) == 1, "второй клиент берёт с диска")

        // Кэш устарел, а сети нет — отдаём старое.
        let stale = MetadataClient(cacheDirectory: cache, maxAge: 0, protocolClasses: [MetadataStub.self], spacing: [:], fallbackSpacing: .zero)
        MetadataStub.setOffline(url)
        #expect(try await stale.data(url) == (try Self.fixture("openlibrary-work-OL453735W.json")))

        let unknown = OpenLibrary.workURL("/works/OL0W-offline")
        MetadataStub.setOffline(unknown)
        await #expect(throws: MetadataError.offline) { try await stale.data(unknown) }
        MetadataStub.setOffline(OpenLibrary.searchURL(title: "Offline Book", author: "Nobody Special"))
        let lookup = MetadataLookup(client: stale)
        guard case .failed(let error) = await lookup.autoFill(Self.book("Offline Book", ["Special, Nobody"], language: "en")) else {
            Issue.record("без сети — ошибка, а не «не найдено»")
            return
        }
        #expect(error == .offline)
        #expect(MetadataError.offline.errorDescription?.contains("интернет") == true)
    }

    @Test("Частота: запросы к одному сайту идут с паузой")
    func spacing() async throws {
        let url = FantLab.workURL("spacing-test")
        MetadataStub.set(url, Data("{}".utf8))
        let client = MetadataClient(cacheDirectory: nil, protocolClasses: [MetadataStub.self],
                                    spacing: ["api.fantlab.ru": .milliseconds(150)])
        let start = ContinuousClock.now
        _ = try await client.data(url)
        _ = try? await client.data(FantLab.workURL("spacing-test-2"))
        _ = try? await client.data(FantLab.workURL("spacing-test-3"))
        #expect(ContinuousClock.now - start >= .milliseconds(300), "три запроса — две паузы")
    }

    // MARK: - Настоящая сеть: только по флагу

    @Test("Живые FantLab и Open Library (MBOOK_NETWORK_TESTS=1)",
          .enabled(if: ProcessInfo.processInfo.environment["MBOOK_NETWORK_TESTS"] == "1"))
    func live() async throws {
        let lookup = MetadataLookup(client: MetadataClient(cacheDirectory: nil))
        let russian = Self.book("Лабиринт отражений", ["Сергей Лукьяненко"], language: "ru")
        guard case .filled(let filled, _, _) = await lookup.autoFill(russian) else {
            Issue.record("FantLab не дополнил книгу")
            return
        }
        #expect(filled.series == "Диптаун")
        #expect(filled.seriesIndex == 1)

        let english = Self.book("Guards! Guards!", ["Terry Pratchett"], language: "en")
        guard case .filled(let other, _, let details) = await lookup.autoFill(english) else {
            Issue.record("Open Library не дополнил книгу")
            return
        }
        #expect(other.series == "Discworld")
        let series = try await lookup.series(try #require(details.series))
        #expect(series.entries.count > 30)
    }
}
