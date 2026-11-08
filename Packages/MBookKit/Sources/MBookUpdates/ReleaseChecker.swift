import Foundation
import MBookLibrary
import MBookOPDS

/// Откуда библиография и состав циклов (ADR-116). Настоящая — FantLab
/// (`FantLabBibliography`), в тестах — подставная, без сети.
public protocol ReleaseBibliography: Sendable {
    /// Автор с библиографией; `id` — номер, который уже знаем (тогда без поиска).
    /// nil — такого автора источник не знает.
    func author(named name: String, id: String?) async throws -> AuthorBibliography?
    /// Цикл, куда входит книга: поиск произведения, произведение, его цикл. nil — не
    /// нашли или книга не в цикле.
    func cycle(title: String, authors: [String]) async throws -> SeriesListing?
}

/// FantLab через `MetadataClient`: вежливо (запрос к API не чаще раза в секунду,
/// подпись программы), ответы — в кэше на диске.
public struct FantLabBibliography: ReleaseBibliography {
    public let client: MetadataClient

    public init(client: MetadataClient) {
        self.client = client
    }

    /// Свой клиент для новинок: кэш отдельно и на двое суток — недельная проверка берёт
    /// свежую библиографию, а «Проверить сейчас» дважды подряд не ходит на FantLab заново.
    public static func standard() -> FantLabBibliography {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return FantLabBibliography(client: MetadataClient(cacheDirectory: caches.appendingPathComponent("NewReleases", isDirectory: true),
                                                          maxAge: 2 * 86400))
    }

    public func author(named name: String, id: String?) async throws -> AuthorBibliography? {
        var resolved = id
        if resolved == nil {
            let query = MetadataLookup.authorName(name)
            let found = try FantLab.parseAuthorSearch(await client.data(FantLab.authorSearchURL(query.isEmpty ? name : query)))
            resolved = FantLab.pickAuthor(name, among: found)?.id
        }
        guard let resolved else { return nil }
        do {
            return try FantLab.parseAuthor(await client.data(FantLab.authorURL(resolved)))
        } catch MetadataError.notFound {
            return nil
        }
    }

    public func cycle(title: String, authors: [String]) async throws -> SeriesListing? {
        let lookup = MetadataLookup(client: client, credentials: ComicCredentials())
        let record = BookRecord(title: title, authors: authors, format: .fb2, fileName: "", fileSize: 0, contentHash: "", hasCover: false)
        let candidates = try await lookup.search(for: record, in: .fantLab)
        guard case .confident(let candidate) = MetadataPick.decide(record, candidates: candidates) else { return nil }
        let work = try FantLab.parseWork(await client.data(FantLab.workURL(candidate.remoteID)))
        guard let ref = work.series else { return nil }
        return try await lookup.series(ref)
    }
}

/// Кэш ответов каталогов на время жизни приложения (ADR-116): «Проверить сейчас» через
/// минуту после фоновой проверки не спрашивает каталоги заново. Ключ — адрес фида или
/// описание поиска с запросом.
public actor CatalogResponseCache {
    private struct Entry {
        let feed: OPDSFeed
        let at: Date
    }

    private let maxAge: TimeInterval
    private var feeds: [String: Entry] = [:]
    private var searches: [String: (url: URL?, at: Date)] = [:]

    public init(maxAge: TimeInterval = 6 * 3600) {
        self.maxAge = maxAge
    }

    func feed(_ key: String, now: Date = Date()) -> OPDSFeed? {
        guard let entry = feeds[key], now.timeIntervalSince(entry.at) < maxAge else { return nil }
        return entry.feed
    }

    func store(_ feed: OPDSFeed, for key: String, now: Date = Date()) {
        if feeds.count > 500 { feeds.removeAll() }
        feeds[key] = Entry(feed: feed, at: now)
    }

    func search(_ key: String, now: Date = Date()) -> URL?? {
        guard let entry = searches[key], now.timeIntervalSince(entry.at) < maxAge else { return nil }
        return .some(entry.url)
    }

    func store(search url: URL?, for key: String, now: Date = Date()) {
        if searches.count > 500 { searches.removeAll() }
        searches[key] = (url, now)
    }

    public func removeAll() {
        feeds.removeAll()
        searches.removeAll()
    }
}

/// Транспорт каталога через кэш ответов. Ошибки не кэшируются.
public struct CachingTransport: CatalogTransport {
    public let base: any CatalogTransport
    public let cache: CatalogResponseCache
    /// Каталог — в ключе: у двух каталогов с разными логинами один адрес может отвечать по-разному.
    public let scope: String

    public init(base: any CatalogTransport, cache: CatalogResponseCache, scope: String) {
        self.base = base
        self.cache = cache
        self.scope = scope
    }

    public func feed(at url: URL) async throws -> OPDSFeed {
        let key = scope + "|" + url.absoluteString
        if let cached = await cache.feed(key) { return cached }
        let feed = try await base.feed(at: url)
        await cache.store(feed, for: key)
        return feed
    }

    public func searchURL(for search: OPDSSearch, query: String, feedURL: URL?) async throws -> URL? {
        let key = "\(scope)|\(search)|\(query)"
        if case .some(let cached) = await cache.search(key) { return cached }
        let url = try await base.searchURL(for: search, query: query, feedURL: feedURL)
        await cache.store(search: url, for: key)
        return url
    }
}

/// Проверка новинок (ADR-116): цели по расписанию, библиографии и циклы с FantLab,
/// поиск по каталогам движком общего поиска (ADR-114, без интерфейса), сопоставление с
/// полкой. Цели — по одной, запросы в каталог — по одному: каталоги одного запроса
/// опрашиваются параллельно, но не больше `maxConcurrent` и `perHost` на хост.
public struct ReleaseChecker: Sendable {
    public struct Options: Sendable {
        /// Срок на весь проход: в фоне система даёт полминуты. Не успели — проход
        /// продолжится в следующий раз с непроверенных целей.
        public var budget: Duration
        /// Запросов в каталоги за проход — не больше.
        public var maxQueries: Int
        /// Общий поиск: на каталог — свой срок, параллельность и хост, как в ADR-114, но
        /// строже: проверка идёт сама, торопиться ей некуда.
        public var search: FederatedSearch.Options
        /// Текущий год — «новинка» считается от него.
        public var year: Int
        /// Искать заново авторов, которых FantLab в прошлый раз не знал.
        public var retryUnknownAuthors: Bool

        public init(
            budget: Duration = .seconds(180), maxQueries: Int = 60,
            search: FederatedSearch.Options = FederatedSearch.Options(timeout: .seconds(20), maxConcurrent: 3, perHost: 1, limit: 30, resolveLinks: 3),
            year: Int = Calendar(identifier: .gregorian).component(.year, from: Date()), retryUnknownAuthors: Bool = false
        ) {
            self.budget = budget
            self.maxQueries = maxQueries
            self.search = search
            self.year = year
            self.retryUnknownAuthors = retryUnknownAuthors
        }
    }

    public struct Report: Sendable {
        public var findings: [ReleaseFinding] = []
        public var state: ReleaseCheckState
        /// Проверенные цели.
        public var checked: [String] = []
        /// Все цели прохода проверены — срок не кончился.
        public var isComplete = true
        public var queries = 0
        /// Что не удалось: «FantLab: нет сети».
        public var problems: [String] = []
    }

    public let catalogs: [FederatedSearch.Target]
    public let bibliography: any ReleaseBibliography
    public let options: Options
    public let capabilities: FederatedSearch.Capabilities

    public init(catalogs: [FederatedSearch.Target], bibliography: any ReleaseBibliography, options: Options = Options(),
                capabilities: FederatedSearch.Capabilities = FederatedSearch.Capabilities()) {
        self.catalogs = catalogs
        self.bibliography = bibliography
        self.options = options
        self.capabilities = capabilities
    }

    /// Один проход. `shelf` — полка вместе с историей чтения; `due` — цели по порядку
    /// (`ReleaseSchedule.due`). Каталогов с поиском нет — никуда не ходим: искать негде.
    public func run(
        _ targets: ReleaseTargets, due: [String], state initial: ReleaseCheckState, shelf: Duplicates.ShelfIndex,
        now: Date = Date()
    ) async -> Report {
        var report = Report(state: initial)
        report.state.ranAt = now
        guard !catalogs.isEmpty else {
            report.state.completedAt = now
            return report
        }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: options.budget)
        let authors = Dictionary(targets.authors.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let series = Dictionary(targets.series.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let wishes = Dictionary(targets.wishes.map { (ReleaseTargets.wishID($0), $0) }, uniquingKeysWith: { a, _ in a })
        var bibliographies: [String: AuthorBibliography?] = [:]
        var searched: [String: [FederatedSearch.Hit]] = [:]
        var found: [String: ReleaseFinding] = [:]
        var fantLabFailed = false

        func loadAuthor(_ name: String) async -> AuthorBibliography? {
            let key = AuthorName(name).key
            if let known = bibliographies[key] { return known }
            let id = report.state.fantLabIDs[key]
            if id == "", !options.retryUnknownAuthors {
                bibliographies[key] = .some(nil)
                return nil
            }
            guard !fantLabFailed else { return nil }
            do {
                let result = try await self.bibliography.author(named: name, id: id.flatMap { $0.isEmpty ? nil : $0 })
                report.state.fantLabIDs[key] = result?.author.id ?? ""
                bibliographies[key] = .some(result)
                return result
            } catch {
                // Проход отменили (фоновой задаче вышел срок) — это не ошибка FantLab.
                if error is CancellationError || Task.isCancelled { return nil }
                // Нет сети или FantLab не отвечает — в этот проход больше не спрашиваем.
                fantLabFailed = true
                report.problems.append(String(localized: "FantLab: \(error.localizedDescription)"))
                return nil
            }
        }

        targets: for id in due {
            guard clock.now < deadline, !Task.isCancelled else {
                report.isComplete = false
                break
            }
            var candidates: [ReleaseCandidate] = []
            if let target = authors[id] {
                let bibliography = await loadAuthor(target.name)
                if Task.isCancelled {
                    report.isComplete = false
                    break targets
                }
                // FantLab не ответил — цель остаётся непроверенной: продолжим в следующий раз.
                if bibliography == nil, fantLabFailed { continue }
                if let bibliography {
                    let known = report.state.knownWorks[target.key].map(Set.init)
                    let result = ReleaseMatching.newWorks(bibliography, for: target, known: known, year: options.year)
                    report.state.knownWorks[target.key] = result.known
                    candidates = result.candidates
                }
            } else if let target = series[id] {
                var listing: SeriesListing?
                for name in target.authors.prefix(2) {
                    guard let bibliography = await loadAuthor(name) else { continue }
                    listing = ReleaseMatching.cycle(for: target, among: bibliography.cycles)
                    if listing != nil { break }
                }
                if listing == nil, !fantLabFailed, let book = target.books.last {
                    do {
                        listing = try await self.bibliography.cycle(title: book.title, authors: book.authors)
                    } catch {
                        if error is CancellationError || Task.isCancelled {
                            report.isComplete = false
                            break targets
                        }
                        fantLabFailed = true
                        report.problems.append(String(localized: "FantLab: \(error.localizedDescription)"))
                    }
                }
                if Task.isCancelled {
                    report.isComplete = false
                    break targets
                }
                if fantLabFailed, listing == nil { continue }
                if let listing {
                    let next = ReleaseMatching.next(in: listing, for: target)
                    report.state.waiting[target.key] = next.wait
                    if let candidate = next.candidate { candidates = [candidate] }
                } else {
                    report.state.waiting[target.key] = nil
                }
            } else if let item = wishes[id] {
                candidates = [ReleaseMatching.candidate(item)]
            } else {
                continue
            }

            for candidate in candidates where !ReleaseMatching.isShelved(candidate.title, candidate.authors, shelf: shelf) {
                var hits: [FederatedSearch.Hit] = []
                for query in candidate.queries {
                    if searched[query] == nil {
                        // Лимит запросов или срок — цель не отмечаем: проход продолжится с неё.
                        guard report.queries < options.maxQueries, clock.now < deadline, !Task.isCancelled else {
                            report.isComplete = false
                            break targets
                        }
                        report.queries += 1
                        let result = await search(query)
                        // Отменили посреди запроса — выдача неполная, цель не отмечаем.
                        if Task.isCancelled {
                            report.isComplete = false
                            break targets
                        }
                        // Не ответил ни один каталог — нет сети: цель не отмечаем, проход продолжится позже.
                        if result.hits.isEmpty, result.allFailed {
                            report.problems.append(String(localized: "Каталоги не ответили — проверка продолжится позже"))
                            report.isComplete = false
                            break targets
                        }
                        for title in result.failed {
                            let problem = String(localized: "«\(title)» не ответил на поиск")
                            if !report.problems.contains(problem) { report.problems.append(problem) }
                        }
                        searched[query] = result.hits
                    }
                    hits = searched[query] ?? []
                    if ReleaseMatching.contains(candidate, in: hits) { break }
                }
                guard let finding = ReleaseMatching.finding(candidate, hits: hits, shelf: shelf, now: now) else { continue }
                if var existing = found[finding.id] {
                    for reason in finding.reasons where !existing.reasons.contains(reason) { existing.reasons.append(reason) }
                    found[finding.id] = existing
                } else {
                    found[finding.id] = finding
                }
            }
            report.checked.append(id)
            report.state.checked[id] = now
        }
        if report.isComplete, report.checked.count == due.count { report.state.completedAt = now } else { report.isComplete = false }
        report.findings = found.values.sorted { ($0.primaryReason.rank, $0.title) < ($1.primaryReason.rank, $1.title) }
        // Цели, которых больше нет (книгу удалили, цикл дочитан), не копятся в состоянии.
        let alive = Set(targets.ids)
        report.state.checked = report.state.checked.filter { alive.contains($0.key) }
        let seriesKeys = Set(targets.series.map(\.key))
        report.state.waiting = report.state.waiting.filter { seriesKeys.contains($0.key) }
        return report
    }

    /// Один запрос во все каталоги — выдача всех, кто ответил, и кто не ответил (срок,
    /// ошибка сети). Каталоги без поиска и без пароля — не «не ответили»: их просто не спрашивают.
    func search(_ query: String) async -> (hits: [FederatedSearch.Hit], failed: [String], allFailed: Bool) {
        var board = FederatedSearch.Board(catalogs: catalogs.map(\.catalog))
        for await update in FederatedSearch.run(catalogs, query: query, options: options.search, capabilities: capabilities) {
            board.apply(update)
        }
        let failed = board.groups.filter { group in
            switch group.status {
            case .timedOut, .failed: true
            default: false
            }
        }
        let asked = board.groups.filter { $0.status != .unsupported && $0.status != .needsLogin }
        return (board.hits, failed.map(\.catalog.title), !failed.isEmpty && failed.count == asked.count)
    }
}
