import Foundation
import Testing
@testable import MBookLibrary
@testable import MBookOPDS
@testable import MBookSync
@testable import MBookUpdates

/// Подставная библиография: авторы по ключу имени, циклы по названию книги; считает
/// вопросы и умеет «нет сети».
final class FakeBibliography: ReleaseBibliography, @unchecked Sendable {
    private let lock = NSLock()
    private var authors: [String: AuthorBibliography] = [:]
    private var cycles: [String: SeriesListing] = [:]
    private var failure: (any Error)?
    private(set) var calls: [(name: String, id: String?)] = []
    private(set) var cycleCalls: [String] = []

    func add(_ name: String, _ bibliography: AuthorBibliography) {
        lock.withLock { authors[AuthorName(name).key] = bibliography }
    }

    func addCycle(for title: String, _ listing: SeriesListing) {
        lock.withLock { cycles[title] = listing }
    }

    func fail(_ error: (any Error)?) {
        lock.withLock { failure = error }
    }

    var callCount: Int { lock.withLock { calls.count } }

    func author(named name: String, id: String?) async throws -> AuthorBibliography? {
        try lock.withLock {
            calls.append((name, id))
            if let failure { throw failure }
            return authors[AuthorName(name).key]
        }
    }

    func cycle(title: String, authors: [String]) async throws -> SeriesListing? {
        try lock.withLock {
            cycleCalls.append(title)
            if let failure { throw failure }
            return cycles[title]
        }
    }
}

/// Подставной каталог для новинок — свой, без общих счётчиков `StubTransport`: те считают
/// параллельность для тестов общего поиска (ADR-114), а наши проходы идут одновременно с ними.
final class ReleaseCatalogFake: CatalogTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var replies: [String: OPDSFeed] = [:]
    private var log: [String] = []
    let delay: Duration

    init(delay: Duration = .zero) {
        self.delay = delay
    }

    func set(_ url: String, _ feed: OPDSFeed) {
        lock.withLock { replies[url] = feed }
    }

    var requested: [String] { lock.withLock { log } }
    var requestCount: Int { lock.withLock { log.count } }

    func feed(at url: URL) async throws -> OPDSFeed {
        let reply = lock.withLock {
            log.append(url.absoluteString)
            return replies[url.absoluteString]
        }
        if delay > .zero { try await Task.sleep(for: delay) }
        guard let reply else { throw OPDSError.http(404) }
        return reply
    }

    func searchURL(for search: OPDSSearch, query: String, feedURL: URL?) async throws -> URL? {
        guard case .template(let template) = search else { return nil }
        return OpenSearch.url(from: template, query: query)
    }

    /// Каталог с поиском: корень с шаблоном и выдача по запросу.
    func searchable(_ catalog: OPDSCatalog, query: String, books: [OPDSEntry]) {
        let base = "https://\(catalog.url.host()!)"
        set(catalog.url.absoluteString, OPDSFeed(title: catalog.title, url: catalog.url, search: .template("\(base)/search?q={searchTerms}")))
        let url = OpenSearch.url(from: "\(base)/search?q={searchTerms}", query: query)!
        set(url.absoluteString, OPDSFeed(title: "Выдача", url: url, entries: books))
    }
}

@Suite("Новинки авторов и продолжения циклов (ADR-116)", .serialized)
struct NewReleasesTests {
    static let year = 2026
    static let now = Date(timeIntervalSince1970: 1_793_000_000)

    static func fixture(_ name: String) throws -> Data {
        try MetadataLookupTests.fixture(name)
    }

    static func lukyanenko() throws -> AuthorBibliography {
        try FantLab.parseAuthor(fixture("fantlab-autor-60.json"))
    }

    static func book(_ title: String, _ authors: [String], series: String? = nil, index: Double? = nil, rating: Int? = nil,
                     finished: Bool = false, progression: Double = 0) -> BookRecord {
        var record = BookRecord(title: title, authors: authors, series: series, seriesIndex: index, format: .fb2,
                                fileName: "\(title).fb2", fileSize: 1, contentHash: UUID().uuidString, hasCover: false)
        record.rating = rating
        record.progression = progression
        if finished { record.finishedAt = now.addingTimeInterval(-86400) }
        return record
    }

    static func listing(_ bibliography: AuthorBibliography, _ name: String) throws -> SeriesListing {
        try #require(bibliography.cycles.first { $0.ref.name == name })
    }

    // MARK: - Имена

    @Test("Имя автора: порядок слов, запятая, инициалы — один человек; тёзки по фамилии — разные")
    func authorNames() {
        #expect(AuthorName.same("Лукьяненко, Сергей", "Сергей Лукьяненко"))
        #expect(AuthorName.same("С. Лукьяненко", "Сергей Лукьяненко"))
        #expect(AuthorName.same("Сергей Васильевич Лукьяненко", "Сергей Лукьяненко"))
        #expect(!AuthorName.same("Фрэнк Герберт", "Брайан Герберт"))
        #expect(!AuthorName.same("Сергей", "Сергей Лукьяненко"), "одно имя без фамилии — не он")
        #expect(AuthorName("Лукьяненко Сергей").key == AuthorName("Сергей Лукьяненко").key)

        let groups = AuthorName.groups(["Лукьяненко С.", "Сергей Лукьяненко", "Сергей Лукьяненко", "Фрэнк Герберт", "Брайан Герберт"])
        #expect(groups.count == 3)
        let sergey = try? #require(groups.first { $0.name == "Сергей Лукьяненко" })
        #expect(Set(sergey?.variants ?? []) == ["Лукьяненко С.", "Сергей Лукьяненко"])
    }

    // MARK: - FantLab (сохранённые ответы, 08.11.2026)

    @Test("FantLab: поиск автора и выбор тёзки — по имени или оригиналу, самый читаемый")
    func fantLabAuthorSearch() throws {
        let found = try FantLab.parseAuthorSearch(Self.fixture("fantlab-search-autors-lukyanenko.json"))
        #expect(found.first?.id == "60")
        #expect(found.first?.name == "Сергей Лукьяненко")
        #expect(FantLab.pickAuthor("Лукьяненко, Сергей", among: found)?.id == "60")

        let herberts = try FantLab.parseAuthorSearch(Self.fixture("fantlab-search-autors-gerbert.json"))
        #expect(FantLab.pickAuthor("Фрэнк Герберт", among: herberts)?.id == "146")
        #expect(FantLab.pickAuthor("Herbert, Frank", among: herberts)?.id == "146", "имя в оригинале")
        #expect(FantLab.pickAuthor("Брайан Герберт", among: herberts)?.id == "151")
        #expect(FantLab.pickAuthor("Герберт Уэллс", among: herberts)?.id == "227")
        #expect(FantLab.pickAuthor("Иван Петров", among: herberts) == nil)
    }

    @Test("FantLab: библиография — книги без рассказов, изданное и планы, циклы с подциклами")
    func fantLabBibliography() throws {
        let bibliography = try Self.lukyanenko()
        #expect(bibliography.author.id == "60")
        let byTitle = Dictionary(bibliography.works.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        #expect(byTitle["2094003"]?.title == "Седьмой")
        #expect(byTitle["2094003"]?.year == 2025)
        #expect(byTitle["2094003"]?.isPublished == true)
        #expect(byTitle["2237749"]?.isPublished == false, "«Первый» — в планах")
        #expect(byTitle["1090326"]?.isPublished == false, "«Вечный Дозор» — в планах")
        #expect(byTitle["1051757"]?.isPublished == false, "неопубликованное")
        #expect(byTitle["1975705"] == nil, "рассказ отдельной книгой не выходит")
        #expect(Set(bibliography.works.map(\.id)).count == bibliography.works.count, "без повторов из разных блоков")

        let names = Set(bibliography.cycles.map(\.ref.name))
        #expect(names.isSuperset(of: ["Диптаун", "Дозоры", "Небесное воинство", "Школа Инквизиции"]))
        let heaven = try Self.listing(bibliography, "Небесное воинство")
        #expect(heaven.entries.map(\.title) == ["Седьмой", "Девятый", "Первый"])
        #expect(heaven.entries.map(\.isUnpublished) == [false, false, true])
        let school = try Self.listing(bibliography, "Школа Инквизиции")
        #expect(school.entries.map(\.title) == ["Школьный Надзор"])
    }

    @Test("FantLabBibliography: автор по имени — поиск и библиография; по номеру — без поиска")
    func fantLabClient() async throws {
        let name = "Лукьяненко, Сергей"
        let searchURL = FantLab.authorSearchURL(MetadataLookup.authorName(name))
        MetadataStub.set(searchURL, try Self.fixture("fantlab-search-autors-lukyanenko.json"))
        MetadataStub.set(FantLab.authorURL("60"), try Self.fixture("fantlab-autor-60.json"))
        let client = MetadataClient(cacheDirectory: nil, protocolClasses: [MetadataStub.self], spacing: [:], fallbackSpacing: .zero)
        let source = FantLabBibliography(client: client)

        let searches = MetadataStub.hitCount(searchURL)
        let found = try #require(try await source.author(named: name, id: nil))
        #expect(found.author.id == "60")
        #expect(MetadataStub.hitCount(searchURL) == searches + 1)
        _ = try await source.author(named: name, id: "60")
        #expect(MetadataStub.hitCount(searchURL) == searches + 1, "номер известен — поиск не нужен")
    }

    // MARK: - Кого отслеживать

    @Test("Автор — сам: книга с оценкой 4–5 или две дочитанные без оценки; оценка 1–3 — не в счёт")
    func authorRule() {
        let books = [
            Self.book("Лабиринт отражений", ["Лукьяненко С."], rating: 5),
            Self.book("Ночной Дозор", ["Сергей Лукьяненко"], finished: true),
            Self.book("Дюна", ["Фрэнк Герберт"], finished: true),
            Self.book("Пикник на обочине", ["Аркадий Стругацкий", "Борис Стругацкий"], finished: true),
            Self.book("Град обреченный", ["Аркадий Стругацкий", "Борис Стругацкий"], finished: true),
            Self.book("Скучная", ["Иван Скучный"], rating: 3, finished: true),
            Self.book("Ещё скучная", ["Иван Скучный"], rating: 2, finished: true),
        ]
        let targets = ReleaseTargets.make(books: books)
        let byName = Dictionary(targets.authors.map { ($0.name, $0.why) }, uniquingKeysWith: { a, _ in a })
        #expect(byName["Сергей Лукьяненко"] == .liked(1), "«Лукьяненко С.» и «Сергей Лукьяненко» — один автор, имя полное")
        #expect(byName["Аркадий Стругацкий"] == .finished(2))
        #expect(byName["Борис Стругацкий"] == .finished(2))
        #expect(byName["Фрэнк Герберт"] == nil, "одна дочитанная без оценки — мало")
        #expect(byName["Иван Скучный"] == nil, "низкие оценки — не голос «за»")
        let sergey = targets.authors.first { $0.name == "Сергей Лукьяненко" }
        #expect(Set(sergey?.variants ?? []) == ["Лукьяненко С.", "Сергей Лукьяненко"])
    }

    @Test("Явный выбор: «Не следить» сильнее оценок, «Следить» — и без книг на полке; «только циклы» — без авторов")
    func authorChoices() {
        let books = [Self.book("Лабиринт отражений", ["Сергей Лукьяненко"], rating: 5)]
        let choices = [
            FollowedAuthor(name: "Лукьяненко, Сергей", isFollowed: false),
            FollowedAuthor(name: "Мария Галина", isFollowed: true),
        ]
        let targets = ReleaseTargets.make(books: books, choices: choices)
        #expect(targets.authors.map(\.name) == ["Мария Галина"])
        #expect(targets.authors.first?.why == .chosen)
        #expect(ReleaseTargets.make(books: books, choices: choices, scope: .series).authors.isEmpty)
    }

    @Test("Цикл — если начат; статьи, комиксы и книги по ссылке не в счёт; «Хочу прочитать» — что ещё не на полке")
    func seriesAndWishes() {
        var article = Self.book("Колонка", ["Сергей Лукьяненко"], rating: 5)
        article.isArticle = true
        let books = [
            Self.book("Ночной Дозор", ["Сергей Лукьяненко"], series: "Дозоры", index: 1, progression: 0.4),
            Self.book("Дневной Дозор", ["Сергей Лукьяненко"], series: "Дозоры", index: 2),
            Self.book("Лабиринт отражений", ["Сергей Лукьяненко"], series: "Диптаун", index: 1),
            article,
        ]
        var shelved = WishlistItem(title: "Солярис", authors: ["Станислав Лем"])
        shelved.shelvedHash = "x"
        shelved.shelvedAt = Self.now
        let wish = WishlistItem(title: "Пикник на обочине", authors: ["Стругацкие"])
        let targets = ReleaseTargets.make(books: books, wishlist: [shelved, wish])
        #expect(targets.series.map(\.name) == ["Дозоры"], "«Диптаун» не начат")
        #expect(targets.series.first?.next == 3)
        #expect(targets.authors.isEmpty, "статья с оценкой — не голос за автора")
        #expect(targets.wishes.map(\.title) == ["Пикник на обочине"])

        // «Не следить» за единственным автором цикла — и цикл не ждём.
        let muted = ReleaseTargets.make(books: books, choices: [FollowedAuthor(name: "Сергей Лукьяненко", isFollowed: false)])
        #expect(muted.series.isEmpty)
    }

    // MARK: - Циклы

    @Test("Следующая в цикле: по составу на FantLab, номер из книги — запасной")
    func nextInSeries() throws {
        let bibliography = try Self.lukyanenko()
        let watches = try Self.listing(bibliography, "Дозоры")
        let target = SeriesTarget(name: "Дозоры", key: "дозоры", authors: ["Сергей Лукьяненко"], books: [
            .init(title: "Ночной Дозор", authors: ["Сергей Лукьяненко"], index: 1),
            .init(title: "Дневной Дозор", authors: ["Сергей Лукьяненко"], index: 2),
        ])
        #expect(ReleaseMatching.cycle(for: target, among: bibliography.cycles)?.ref.name == "Дозоры")
        let next = ReleaseMatching.next(in: watches, for: target)
        #expect(next.wait?.index == 3)
        #expect(next.wait?.title == "Сумеречный Дозор")
        #expect(next.candidate?.title == "Сумеречный Дозор")
        let total = watches.entries.filter { !$0.isExtra && $0.index != nil }.count
        #expect(next.candidate?.reasons == [.nextInSeries(series: "Дозоры", index: 3, total: total)])

        // Издательство пронумеровало по-своему: «Дневной Дозор» — № 5. FantLab узнаёт книгу — ждём № 3.
        var renumbered = target
        renumbered.books[1].index = 5
        #expect(ReleaseMatching.next(in: watches, for: renumbered).wait?.index == 3)

        // Книги полки в составе не узнаются — номер из книги.
        let unknown = SeriesTarget(name: "Дозоры", key: "дозоры", authors: ["Сергей Лукьяненко"], books: [
            .init(title: "Ночной патруль", authors: ["Сергей Лукьяненко"], index: 1),
        ])
        #expect(ReleaseMatching.next(in: watches, for: unknown).wait?.title == "Дневной Дозор")
    }

    @Test("Следующая ещё не издана — ждём без поиска; цикл кончился — не ждём")
    func unpublishedNext() throws {
        let heaven = try Self.listing(Self.lukyanenko(), "Небесное воинство")
        let target = SeriesTarget(name: "Небесное воинство", key: "небесное воинство", authors: ["Сергей Лукьяненко"], books: [
            .init(title: "Седьмой", authors: ["Сергей Лукьяненко"], index: 1),
            .init(title: "Девятый", authors: ["Сергей Лукьяненко"], index: 2),
        ])
        let next = ReleaseMatching.next(in: heaven, for: target)
        #expect(next.wait == ReleaseCheckState.SeriesWait(title: "Первый", index: 3, total: 3, isPublished: false))
        #expect(next.candidate == nil)

        var finished = target
        finished.books.append(.init(title: "Первый", authors: ["Сергей Лукьяненко"], index: 3))
        #expect(ReleaseMatching.next(in: heaven, for: finished).wait == nil)
    }

    // MARK: - Новое у автора

    @Test("Новое у автора: в первый раз — этого и прошлого года; потом — и появившееся в библиографии")
    func newWorks() throws {
        let bibliography = try Self.lukyanenko()
        let target = AuthorTarget(name: "Сергей Лукьяненко", variants: [], why: .liked(1))
        let first = ReleaseMatching.newWorks(bibliography, for: target, known: nil, year: Self.year)
        #expect(first.candidates.map(\.title) == ["Девятый", "Седьмой"], "«Первый» не издан, старое — не новинки")
        #expect(first.candidates.first?.reasons == [.newByAuthor(author: "Сергей Лукьяненко", year: 2025)])
        #expect(first.known.contains("1242"))
        #expect(!first.known.contains("2237749"), "неизданное не запоминаем: выйдет — будет новым")

        // Появилось в библиографии с прошлой проверки (старый роман добавили) — тоже новое.
        let known = Set(first.known).subtracting(["1021573"])
        let later = ReleaseMatching.newWorks(bibliography, for: target, known: known, year: Self.year)
        #expect(later.candidates.map(\.title).contains("Порог"))

        // Плодовитый автор: не больше пяти за проход, одна книга романом и сборником — одна.
        let flood = ReleaseMatching.newWorks(bibliography, for: target, known: [], year: Self.year)
        #expect(flood.candidates.count == ReleaseMatching.worksPerAuthor)
        let wide = ReleaseMatching.newWorks(bibliography, for: target, known: nil, year: 2024)
        #expect(wide.candidates.filter { $0.title == "Форсайт" }.count <= 1)
    }

    // MARK: - Сопоставление с каталогом и полкой

    static let flibusta = OPDSCatalog(title: "Флибуста", url: URL(string: "https://flibusta.test/opds")!)

    static func hit(_ title: String, _ authors: [String], formats: [String] = ["fb2", "epub"], id: String = UUID().uuidString) -> FederatedSearch.Hit {
        FederatedSearch.Hit(catalog: flibusta, entry: FederatedSearchTests.book(id, title, authors, formats: formats, host: "flibusta"))
    }

    @Test("Выдача каталога: та же книга (автор в другом порядке) — находка с форматами; тёзка книги — нет")
    func findingFromHits() {
        let candidate = ReleaseCandidate(title: "Девятый", authors: ["Сергей Лукьяненко"],
                                         reasons: [.nextInSeries(series: "Небесное воинство", index: 2, total: 3)])
        let shelf = Duplicates.ShelfIndex([])
        let finding = ReleaseMatching.finding(candidate, hits: [
            Self.hit("Девятый", ["Кренев Павел Григорьевич"]),
            Self.hit("Девятый", ["Лукьяненко Сергей"], formats: ["fb2", "epub"]),
        ], shelf: shelf, now: Self.now)
        #expect(finding?.title == "Девятый")
        #expect(finding?.offers.count == 2)
        #expect(finding?.offers.allSatisfy { $0.catalog.id == Self.flibusta.id } == true)
        #expect(finding?.noticeLine.hasPrefix("Вышла 2-я книга цикла «Небесное воинство»: «Девятый» — есть в каталоге «Флибуста»") == true)
        #expect(ReleaseMatching.finding(candidate, hits: [Self.hit("Девятый", ["Кренев Павел Григорьевич"])], shelf: shelf, now: Self.now) == nil)

        // На полке — под названием из каталога: не находка.
        let shelved = Duplicates.ShelfIndex([Self.book("Девятый", ["Лукьяненко С."])])
        #expect(ReleaseMatching.isShelved("Девятый", ["Сергей Лукьяненко"], shelf: shelved))
        #expect(ReleaseMatching.finding(candidate, hits: [Self.hit("Девятый", ["Лукьяненко Сергей"])], shelf: shelved, now: Self.now) == nil)
    }

    @Test("Запросы: название с фамилией, потом одно название (Флибуста ищет только по названию)")
    func queries() {
        #expect(ReleaseMatching.queries(title: "Девятый", authors: ["Сергей Лукьяненко"]) == ["Девятый Лукьяненко", "Девятый"])
        #expect(ReleaseMatching.queries(title: "Дюна: мессия", authors: ["Герберт, Фрэнк"]) == ["Дюна Герберт", "Дюна"])
        #expect(ReleaseMatching.queries(title: "Он", authors: ["Стивен Кинг"]) == ["Он Кинг"], "из двух букв — только с фамилией")
        #expect(ReleaseMatching.queries(title: "Солярис", authors: []) == ["Солярис"])
    }

    // MARK: - Список и уведомления

    static func finding(_ title: String, foundAt: Date = now, reason: ReleaseReason = .wishlist) -> ReleaseFinding {
        let offer = ReleaseOffer(catalog: flibusta, url: URL(string: "https://flibusta.test/b/\(title.hashValue)")!, format: "FB2", title: title)
        return ReleaseFinding(id: ReleaseMatching.key(title: title, authors: ["Сергей Лукьяненко"]), title: title,
                              authors: ["Сергей Лукьяненко"], reasons: [reason], offers: [offer], foundAt: foundAt)
    }

    @Test("Список: новое заменяет прежнее с датой первой находки; скрытое, на полке и давнее — уходят")
    func updatedList() {
        let week = 7 * 86400.0
        var old = Self.finding("Девятый", foundAt: Self.now.addingTimeInterval(-2 * week))
        old.seenAt = Self.now.addingTimeInterval(-2 * week)
        var stale = Self.finding("Старое", foundAt: Self.now.addingTimeInterval(-100 * 86400))
        stale.seenAt = stale.foundAt
        let hidden = Self.finding("Скрытое")
        let shelved = Self.finding("Седьмой")
        let fresh = Self.finding("Девятый", reason: .nextInSeries(series: "Небесное воинство", index: 2, total: 3))
        var marks = ReleaseMarks()
        marks.hide([hidden.id], at: Self.now)
        let shelf = Duplicates.ShelfIndex([Self.book("Седьмой", ["Сергей Лукьяненко"])])

        let list = ReleaseMatching.updated([old, stale, hidden, shelved], with: [fresh], shelf: shelf, marks: marks, now: Self.now)
        #expect(list.map(\.title) == ["Девятый"])
        #expect(list.first?.foundAt == old.foundAt, "дата первой находки сохраняется")
        #expect(list.first?.primaryReason == .nextInSeries(series: "Небесное воинство", index: 2, total: 3))
    }

    @Test("Уведомление: одно на проверку, без уведомлённого, скрытого и того, что качается")
    func notices() {
        let items = ["Один", "Два", "Три", "Четыре", "Пять"].map { Self.finding($0) }
        var marks = ReleaseMarks()
        marks.announce([items[0].id], at: Self.now)
        marks.hide([items[1].id], at: Self.now)
        let downloading = items[2].offers[0].url
        let fresh = ReleaseMatching.notices(items, marks: marks, isDownloading: { $0 == downloading })
        #expect(fresh.map(\.title) == ["Четыре", "Пять"])
        #expect(ReleaseMatching.noticeText([]) == nil)
        let text = ReleaseMatching.noticeText(items)
        #expect(text?.title == "Новое для вас")
        #expect(text?.body.components(separatedBy: "\n").count == 4)
        #expect(text?.body.hasSuffix("И ещё книг: 2") == true)
    }

    @Test("Отметки находок: слияние — объединение по поздней дате, коммутативно и идемпотентно")
    func marksMerge() {
        let early = Self.now
        let late = Self.now.addingTimeInterval(60)
        let a = ReleaseMarks(hidden: ["x": early], announced: ["y": late])
        let b = ReleaseMarks(hidden: ["x": late, "z": early], announced: [:])
        let ab = ReleaseMarks.merged(a, b)
        #expect(ab == ReleaseMarks.merged(b, a))
        #expect(ReleaseMarks.merged(ab, ab) == ab)
        #expect(ab.hidden == ["x": late, "z": early])
        #expect(ab.announced == ["y": late])
    }

    // MARK: - Расписание

    @Test("Раз в неделю; прерванный проход — продолжить через час; цели — сначала непроверенные")
    func schedule() {
        var state = ReleaseCheckState()
        #expect(ReleaseSchedule.isDue(state, now: Self.now))
        state.ranAt = Self.now.addingTimeInterval(-3 * 86400)
        state.completedAt = state.ranAt
        #expect(!ReleaseSchedule.isDue(state, now: Self.now))
        #expect(ReleaseSchedule.isDue(state, now: Self.now.addingTimeInterval(5 * 86400)))
        // Прошлый проход не успел: продолжить, но не чаще раза в час.
        state.ranAt = Self.now.addingTimeInterval(-1800)
        #expect(!ReleaseSchedule.isDue(state, now: Self.now))
        #expect(ReleaseSchedule.isDue(state, now: Self.now.addingTimeInterval(3600)))

        let checked = ["a": Self.now.addingTimeInterval(-8 * 86400), "b": Self.now.addingTimeInterval(-86400),
                       "c": Self.now.addingTimeInterval(-10 * 86400)]
        #expect(ReleaseSchedule.due(["a", "b", "c", "d", "a"], checked: checked, now: Self.now) == ["d", "c", "a"])
        #expect(ReleaseSchedule.due(["a", "b", "c", "d"], checked: checked, now: Self.now, force: true) == ["d", "c", "a", "b"])
    }

    // MARK: - Проверка на подставных каталогах и библиографии

    struct Setup {
        let transport = ReleaseCatalogFake()
        let bibliography = FakeBibliography()
        let catalog = FederatedSearchTests.catalog("flibusta")

        /// Выдача по запросу; без неё каталог отвечает 404.
        func answer(_ query: String, _ books: [OPDSEntry]) {
            transport.searchable(catalog, query: query, books: books)
        }

        func checker(maxQueries: Int = 60, budget: Duration = .seconds(30), retry: Bool = false) -> ReleaseChecker {
            ReleaseChecker(
                catalogs: [FederatedSearch.Target(catalog: catalog, transport: transport)], bibliography: bibliography,
                options: ReleaseChecker.Options(budget: budget, maxQueries: maxQueries, year: NewReleasesTests.year, retryUnknownAuthors: retry)
            )
        }

        func searched(_ query: String) -> Bool {
            let url = OpenSearch.url(from: "https://flibusta.test/search?q={searchTerms}", query: query)!.absoluteString
            return transport.requested.contains(url)
        }
    }

    static func heavenTargets() -> ReleaseTargets {
        ReleaseTargets(
            authors: [AuthorTarget(name: "Сергей Лукьяненко", variants: ["Сергей Лукьяненко"], why: .liked(1))],
            series: [SeriesTarget(name: "Небесное воинство", key: "небесное воинство", authors: ["Сергей Лукьяненко"], books: [
                .init(title: "Седьмой", authors: ["Сергей Лукьяненко"], index: 1),
            ])]
        )
    }

    @Test("Проход: продолжение цикла и новинка автора — одна находка с двумя причинами; что на полке — не ищем")
    func checkerFindsNextBook() async throws {
        let setup = Setup()
        setup.bibliography.add("Сергей Лукьяненко", try Self.lukyanenko())
        // Каталог ищет только по названию: с фамилией — пусто.
        setup.answer("Девятый Лукьяненко", [])
        setup.answer("Девятый", [
            FederatedSearchTests.book("k", "Девятый", ["Кренев Павел"], host: "flibusta"),
            FederatedSearchTests.book("l", "Девятый", ["Лукьяненко Сергей"], formats: ["fb2", "epub"], host: "flibusta"),
        ])
        let targets = Self.heavenTargets()
        let shelf = Duplicates.ShelfIndex([Self.book("Седьмой", ["Сергей Лукьяненко"], series: "Небесное воинство", index: 1)])
        let report = await setup.checker().run(targets, due: targets.ids, state: ReleaseCheckState(), shelf: shelf, now: Self.now)

        #expect(report.isComplete)
        #expect(report.problems.isEmpty)
        let finding = try #require(report.findings.first)
        #expect(report.findings.count == 1)
        #expect(finding.title == "Девятый")
        #expect(finding.reasons.contains(.nextInSeries(series: "Небесное воинство", index: 2, total: 3)))
        #expect(finding.reasons.contains(.newByAuthor(author: "Сергей Лукьяненко", year: 2025)))
        #expect(finding.offers.count == 2)
        #expect(!setup.searched("Седьмой Лукьяненко"), "«Седьмой» на полке — в каталог за ним не ходим")
        #expect(report.queries == 2, "один и тот же запрос за проход — один раз")
        #expect(setup.bibliography.callCount == 1, "библиография автора — одна на проход, и для цикла тоже")

        let key = AuthorName("Сергей Лукьяненко").key
        #expect(report.state.fantLabIDs[key] == "60")
        #expect(report.state.knownWorks[key]?.contains("1242") == true)
        #expect(report.state.waiting["небесное воинство"]?.title == "Девятый")
        #expect(Set(report.state.checked.keys) == Set(targets.ids))
        #expect(report.state.completedAt == Self.now)

        // Следующий проход: номер автора известен — FantLab без поиска.
        _ = await setup.checker().run(targets, due: targets.ids, state: report.state, shelf: shelf, now: Self.now)
        #expect(setup.bibliography.calls.last?.id == "60")
    }

    @Test("Отмена посреди прохода (фоновой задаче вышел срок): начатая цель не отмечается проверенной")
    func checkerCancelled() async throws {
        let bibliography = FakeBibliography()
        bibliography.add("Сергей Лукьяненко", try Self.lukyanenko())
        let catalog = FederatedSearchTests.catalog("slow")
        let transport = ReleaseCatalogFake(delay: .seconds(3))
        transport.searchable(catalog, query: "Девятый Лукьяненко", books: [])
        let checker = ReleaseChecker(catalogs: [FederatedSearch.Target(catalog: catalog, transport: transport)],
                                     bibliography: bibliography, options: ReleaseChecker.Options(year: Self.year))
        let targets = Self.heavenTargets()
        let shelf = Duplicates.ShelfIndex([Self.book("Седьмой", ["Сергей Лукьяненко"])])
        let started = ContinuousClock.now
        let task = Task { await checker.run(targets, due: targets.ids, state: ReleaseCheckState(), shelf: shelf, now: Self.now) }
        try await Task.sleep(for: .milliseconds(200))
        task.cancel()
        let report = await task.value
        #expect(ContinuousClock.now - started < .seconds(3))
        #expect(!report.isComplete)
        #expect(report.state.checked.isEmpty)
        #expect(report.state.completedAt == nil)
        #expect(report.problems.isEmpty, "отмена — не ошибка каталога")
    }

    @Test("Срок или лимит запросов: проход прерывается, непроверенное не отмечается")
    func checkerBudget() async throws {
        let setup = Setup()
        setup.bibliography.add("Сергей Лукьяненко", try Self.lukyanenko())
        setup.answer("Девятый Лукьяненко", [])
        setup.answer("Девятый", [])
        setup.answer("Седьмой Лукьяненко", [])
        setup.answer("Седьмой", [])
        let targets = Self.heavenTargets()
        let report = await setup.checker(maxQueries: 1).run(targets, due: targets.ids, state: ReleaseCheckState(),
                                                          shelf: Duplicates.ShelfIndex([]), now: Self.now)
        #expect(!report.isComplete)
        #expect(report.queries == 1)
        #expect(report.state.checked.isEmpty)
        #expect(report.state.completedAt == nil)
        #expect(report.state.ranAt == Self.now)
        #expect(ReleaseSchedule.isDue(report.state, now: Self.now.addingTimeInterval(3600)), "продолжится через час")
    }

    @Test("Нет каталогов — никуда не ходим; каталог без поиска не спрашиваем")
    func checkerWithoutSearch() async throws {
        let bibliography = FakeBibliography()
        bibliography.add("Сергей Лукьяненко", try Self.lukyanenko())
        let empty = ReleaseChecker(catalogs: [], bibliography: bibliography)
        let targets = Self.heavenTargets()
        let report = await empty.run(targets, due: targets.ids, state: ReleaseCheckState(), shelf: Duplicates.ShelfIndex([]), now: Self.now)
        #expect(bibliography.callCount == 0)
        #expect(report.state.completedAt == Self.now)

        let plain = FederatedSearchTests.catalog("plain")
        let transport = ReleaseCatalogFake()
        transport.set(plain.url.absoluteString, OPDSFeed(title: "Без поиска", url: plain.url))
        let checker = ReleaseChecker(catalogs: [FederatedSearch.Target(catalog: plain, transport: transport)], bibliography: bibliography,
                                     options: ReleaseChecker.Options(year: Self.year))
        let result = await checker.run(targets, due: targets.ids, state: ReleaseCheckState(), shelf: Duplicates.ShelfIndex([]), now: Self.now)
        #expect(result.findings.isEmpty)
        #expect(transport.requested == [plain.url.absoluteString], "корень — один раз: поиска нет, дальше не спрашиваем")
        #expect(result.isComplete)
    }

    @Test("FantLab не отвечает: цели авторов и циклов ждут следующего раза, «Хочу прочитать» проверяется")
    func checkerFantLabDown() async throws {
        let setup = Setup()
        setup.bibliography.fail(URLError(.notConnectedToInternet))
        let wish = WishlistItem(title: "Пикник на обочине", authors: ["Аркадий Стругацкий"])
        setup.answer("Пикник на обочине Стругацкий", [
            FederatedSearchTests.book("p", "Пикник на обочине", ["Стругацкий Аркадий", "Стругацкий Борис"], host: "flibusta"),
        ])
        var targets = Self.heavenTargets()
        targets.wishes = [wish]
        let report = await setup.checker().run(targets, due: targets.ids, state: ReleaseCheckState(), shelf: Duplicates.ShelfIndex([]), now: Self.now)
        #expect(!report.isComplete)
        #expect(report.problems.count == 1)
        #expect(report.problems.first?.hasPrefix("FantLab") == true)
        #expect(setup.bibliography.callCount == 1, "после первой ошибки FantLab больше не спрашиваем")
        #expect(Set(report.state.checked.keys) == [ReleaseTargets.wishID(wish)])
        #expect(report.findings.map(\.title) == ["Пикник на обочине"])
        #expect(report.findings.first?.primaryReason == .wishlist)
    }

    @Test("Каталог не ответил ни на один запрос — нет сети: проход прерывается, цель не отмечается")
    func checkerCatalogDown() async throws {
        let setup = Setup()
        setup.bibliography.add("Сергей Лукьяненко", try Self.lukyanenko())
        // Корень с поиском есть, выдачи — нет (404).
        setup.answer("что-то другое", [])
        let targets = Self.heavenTargets()
        let report = await setup.checker().run(targets, due: targets.ids, state: ReleaseCheckState(), shelf: Duplicates.ShelfIndex([]), now: Self.now)
        #expect(!report.isComplete)
        #expect(report.state.checked.isEmpty)
        #expect(report.problems.contains("Каталоги не ответили — проверка продолжится позже"))
    }

    @Test("Автора нет на FantLab: запоминаем и не спрашиваем до «Проверить сейчас»")
    func checkerUnknownAuthor() async throws {
        let setup = Setup()
        let targets = ReleaseTargets(authors: [AuthorTarget(name: "Иван Неизвестный", variants: [], why: .chosen)])
        let first = await setup.checker().run(targets, due: targets.ids, state: ReleaseCheckState(), shelf: Duplicates.ShelfIndex([]), now: Self.now)
        #expect(first.state.fantLabIDs[AuthorName("Иван Неизвестный").key] == "")
        #expect(first.isComplete)
        _ = await setup.checker().run(targets, due: targets.ids, state: first.state, shelf: Duplicates.ShelfIndex([]), now: Self.now)
        #expect(setup.bibliography.callCount == 1)
        _ = await setup.checker(retry: true).run(targets, due: targets.ids, state: first.state, shelf: Duplicates.ShelfIndex([]), now: Self.now)
        #expect(setup.bibliography.callCount == 2)
    }

    @Test("Кэш ответов каталога: второй проход тем же запросом в сеть не ходит")
    func responseCache() async throws {
        let transport = ReleaseCatalogFake()
        let catalog = FederatedSearchTests.catalog("cached")
        transport.searchable(catalog, query: "Девятый", books: [])
        let cache = CatalogResponseCache()
        let cached = CachingTransport(base: transport, cache: cache, scope: catalog.id.uuidString)
        let url = OpenSearch.url(from: "https://cached.test/search?q={searchTerms}", query: "Девятый")!
        _ = try await cached.feed(at: url)
        _ = try await cached.feed(at: url)
        #expect(transport.requestCount == 1)
        await cache.removeAll()
        _ = try await cached.feed(at: url)
        #expect(transport.requestCount == 2)
        // Ошибки не кэшируются.
        let missing = URL(string: "https://cached.test/none")!
        _ = try? await cached.feed(at: missing)
        _ = try? await cached.feed(at: missing)
        #expect(transport.requestCount == 4)
    }

    // MARK: - Хранилище и профиль

    @Test("Выбор об авторах и отметки — в файлах; «Пусть решает полка» оставляет метку удаления")
    func store() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("releases-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = ReleaseWatchStore(root: root)
        try await store.setFollowed("Лукьяненко, Сергей", false, at: Self.now)
        try await store.setFollowed("Сергей Лукьяненко", true, at: Self.now.addingTimeInterval(1))
        #expect(await store.authors().count == 1, "один автор — одна запись")
        #expect(await store.authors().first?.isFollowed == true)

        try await store.clearChoice("Сергей Лукьяненко", at: Self.now.addingTimeInterval(2))
        #expect(await store.authors().isEmpty)
        #expect(await store.deletedAuthors()[AuthorName("Сергей Лукьяненко").key] == Self.now.addingTimeInterval(2))

        let items = [Self.finding("Девятый"), Self.finding("Седьмой")]
        #expect(try await store.unannounced(items, at: Self.now).count == 2)
        #expect(try await store.unannounced(items, at: Self.now).isEmpty, "второй раз — не уведомляем")
        try await store.hide([items[0].id], at: Self.now)
        let reopened = ReleaseWatchStore(root: root)
        #expect(await reopened.marks().hidden[items[0].id] == Self.now)
        #expect(await reopened.marks().announced.count == 2)
    }

    @Test("Профиль: выбор об авторах и отметки переезжают на другое устройство; «пусть решает полка» — тоже")
    func profileSync() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("profile-116-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        func stores(_ name: String) -> ProfileStores {
            ProfileStores(root: root.appendingPathComponent(name), library: LibraryStore(root: root.appendingPathComponent(name)),
                          keychain: KeychainStore(service: "MBook.Tests.\(UUID().uuidString)"))
        }
        let phone = stores("phone")
        let mac = stores("mac")
        let phoneDevice = SyncDevice(id: "phone", name: "iPhone")
        let macDevice = SyncDevice(id: "mac", name: "Mac")
        try await phone.releases.setFollowed("Мария Галина", true, at: Self.now)
        try await phone.releases.setFollowed("Сергей Лукьяненко", false, at: Self.now)
        try await phone.releases.hide(["девятый#|лукьяненко сергей"], at: Self.now)

        let file = try await ProfileArchive.export(phone, device: phoneDevice)
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let summary = try await ProfileArchive.importFile(file, into: mac, device: macDevice)
        #expect(summary.releaseAuthors == 2)
        let arrived = await mac.releases.authors()
        #expect(Set(arrived.map(\.name)) == ["Мария Галина", "Сергей Лукьяненко"])
        #expect(await mac.releases.marks().hidden["девятый#|лукьяненко сергей"] == Self.now)

        // На Mac позже сняли выбор — на iPhone он не воскресает.
        try await mac.releases.clearChoice("Сергей Лукьяненко", at: Self.now.addingTimeInterval(60))
        let back = try await ProfileArchive.export(mac, device: macDevice)
        defer { try? FileManager.default.removeItem(at: back.deletingLastPathComponent()) }
        _ = try await ProfileArchive.importFile(back, into: phone, device: phoneDevice)
        #expect(await phone.releases.authors().map(\.name) == ["Мария Галина"])

        // Слияние коммутативно: поздний выбор побеждает в любом порядке.
        var a = ProfileState(deviceID: "a", deviceName: "A")
        a.releaseAuthors = [FollowedAuthor(name: "Сергей Лукьяненко", isFollowed: true, at: Self.now)]
        var b = ProfileState(deviceID: "b", deviceName: "B")
        b.releaseAuthors = [FollowedAuthor(name: "Лукьяненко, Сергей", isFollowed: false, at: Self.now.addingTimeInterval(5))]
        let ab = ProfileMerge.merged([a, b], deviceID: "x", deviceName: "X")
        let ba = ProfileMerge.merged([b, a], deviceID: "x", deviceName: "X")
        #expect(ab.releaseAuthors == ba.releaseAuthors)
        #expect(ab.releaseAuthors.map(\.isFollowed) == [false])
    }
}
