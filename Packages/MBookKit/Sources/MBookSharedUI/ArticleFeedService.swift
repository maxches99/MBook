import Foundation
import MBookDomain
import MBookFormats
import MBookLibrary
import MBookUpdates

/// Ленты RSS/Atom поверх «Статей» (ADR-067): найти ленту по адресу, подписаться,
/// обновить, собрать выпуск, вычистить устаревшее. Без интерфейса — так его можно
/// проверить тестами с подменённой сетью; экран и фоновая задача — в `ArticleFeedCenter`.
public struct ArticleFeedService: Sendable {
    public struct Settings: Sendable {
        /// День недели выпуска, как в `Calendar`: 1 — воскресенье … 7 — суббота.
        public var digestWeekday = 7
        public var storageCap = FeedRetention.defaultStorageCap
        public init(digestWeekday: Int = 7, storageCap: Int = FeedRetention.defaultStorageCap) {
            self.digestWeekday = digestWeekday
            self.storageCap = storageCap
        }
    }

    public struct Report: Sendable, Equatable {
        public var articles = 0
        public var digests = 0
        public var removed = 0
        public var failedFeeds = 0
        /// Что нового по лентам: id записей, ставших статьями, и «digest:<день>» за
        /// выпуск — чтобы не уведомлять о том, о чём уже уведомило другое устройство (ADR-074).
        public var items: [UUID: [String]] = [:]
        public init() {}
        var changed: Bool { articles + digests > 0 }
    }

    public struct Discovered: Sendable {
        public var feedURL: URL
        public var feed: SyndicationFeed
        /// Ответ сервера с лентой — чтобы первое обновление не ходило за ней второй раз.
        public var response: FeedFetcher.Response
        /// Другие ленты сайта, если их несколько (например, «Все записи» и «Комментарии»).
        public var alternatives: [FeedDiscovery.Candidate]
    }

    public enum Failure: LocalizedError {
        case badAddress
        case noFeed

        public var errorDescription: String? {
            switch self {
            case .badAddress: String(localized: "Не похоже на адрес сайта или ленты.")
            case .noFeed: String(localized: "По этому адресу не нашлось ленты RSS или Atom.")
            }
        }
    }

    /// Не больше стольких сайтов одновременно; к одному сайту — по одному запросу.
    static let maxParallelHosts = 3
    /// За одно обновление ленты — не больше стольких новых статей.
    static let maxPerRefresh = 10
    /// Первая подписка: последние статьи, а не вся история ленты.
    static let initialArticles = 3
    static let initialDigestDays = 7
    /// Записи ленты без своего полного текста короче этого — берём страницу по ссылке.
    static let fullTextLength = 1200
    static let maxImages = 12
    static let feedInterval: TimeInterval = 3600
    static let digestFeedInterval: TimeInterval = 6 * 3600
    /// Ленты arXiv (ADR-123): новое там появляется раз в сутки, по будням.
    static let arxivFeedInterval: TimeInterval = 12 * 3600

    let store: LibraryStore
    public let feeds: ArticleFeedStore
    let fetcher: FeedFetcher
    let importer: ArticleImporter
    /// Статьи из лент arXiv — научным импортом: HTML-версия или PDF со сведениями (ADR-123).
    let scholarly: ScholarlyClient
    /// Пауза перед запросом ленты к arXiv API — общая очередь с поиском и импортом.
    var arxivSpacing: Duration
    /// Где помнится, что коллекция «Статьи» уже создавалась (в тестах — своё хранилище).
    nonisolated(unsafe) let defaults: UserDefaults

    public init(store: LibraryStore, root: URL = LibraryStore.defaultRoot(), session: URLSession = FeedFetcher.makeSession(),
                defaults: UserDefaults = .standard, scholarly: ScholarlyClient? = nil) {
        self.store = store
        self.scholarly = scholarly ?? ScholarlyClient()
        arxivSpacing = scholarly == nil ? ArXivPace.spacing : .zero
        self.defaults = defaults
        feeds = ArticleFeedStore(root: root)
        fetcher = FeedFetcher(session: session)
        importer = ArticleImporter(session: session)
    }

    // MARK: - Автообнаружение

    /// Адрес ленты или сайта → лента. Сайт: ищем `<link rel="alternate">` в его HTML,
    /// нет — пробуем привычные пути.
    public func discover(_ input: String) async throws -> Discovered {
        guard let url = FeedDiscovery.normalized(input) else { throw Failure.badAddress }
        guard case .fetched(let first) = try await fetcher.get(url) else { throw Failure.noFeed }
        if let feed = try? FeedParser.parse(first.data, charset: first.charset), !feed.items.isEmpty || !feed.title.isEmpty {
            return Discovered(feedURL: first.url, feed: feed, response: first, alternatives: [])
        }
        var candidates = FeedDiscovery.links(in: Readability.decode(first.data), base: first.url)
        let advertised = !candidates.isEmpty
        if !advertised { candidates = FeedDiscovery.commonCandidates(for: first.url).map { .init(url: $0, title: nil) } }
        for (index, candidate) in candidates.enumerated() {
            guard case .fetched(let response)? = try? await fetcher.get(candidate.url),
                  let feed = try? FeedParser.parse(response.data, charset: response.charset), !feed.items.isEmpty || !feed.title.isEmpty
            else { continue }
            let others = advertised ? candidates.enumerated().filter { $0.offset != index }.map(\.element) : []
            return Discovered(feedURL: response.url, feed: feed, response: response, alternatives: others)
        }
        throw Failure.noFeed
    }

    // MARK: - Подписка

    /// Подписаться. Уже подписаны — вернуть ту же подписку. Первое обновление — сразу,
    /// но по краю: несколько последних статей (или неделя выпуска), остальное — виденное.
    @discardableResult
    public func subscribe(_ found: Discovered, mode: ArticleFeed.Mode, settings: Settings = Settings(), now: Date = Date()) async throws -> ArticleFeed {
        if let existing = await feeds.feed(for: found.feedURL) { return existing }
        var feed = ArticleFeed(url: found.feedURL, title: found.feed.title.isEmpty ? (found.feedURL.host() ?? "") : found.feed.title,
                               siteURL: found.feed.siteURL, mode: mode, at: now)
        feed.language = found.feed.language
        try await feeds.save(feed)
        _ = await refreshFeed(&feed, prefetched: found.response, now: now)
        try await feeds.save(feed)
        return feed
    }

    /// Подписка на запрос к arXiv (ADR-123): лента — тот же поиск, новые сверху. По статье —
    /// каждая работа на полку научным импортом; выпуск — аннотации недели одной книгой.
    @discardableResult
    public func subscribe(arXiv query: ArXivQuery, mode: ArticleFeed.Mode, settings: Settings = Settings(), now: Date = Date()) async throws -> ArticleFeed {
        var feedQuery = query
        feedQuery.sort = .submittedDate
        guard let url = ArXivAPI.searchURL(feedQuery, count: 50) else { throw Failure.badAddress }
        if let existing = await feeds.feed(for: url) { return existing }
        await ArXivPace.shared.wait(arxivSpacing)
        guard case .fetched(let response) = try await fetcher.get(url),
              let parsed = try? FeedParser.parse(response.data, charset: response.charset) else { throw Failure.noFeed }
        var feed = ArticleFeed(url: url, title: query.title, siteURL: URL(string: "https://arxiv.org"), mode: mode, at: now)
        feed.language = "en"
        // Текст записи — аннотация; страница arXiv по ссылке — не статья.
        feed.fullText = .feedOnly
        try await feeds.save(feed)
        _ = await refreshFeed(&feed, prefetched: response, parsed: parsed, now: now)
        try await feeds.save(feed)
        return feed
    }

    /// Номер arXiv записи ленты — по ссылке или id (`arxiv.org/abs/…`, `oai:arXiv.org:…`).
    static func arxivID(_ item: SyndicationItem) -> ArXivID? {
        for candidate in [item.link?.absoluteString, item.id.replacingOccurrences(of: "oai:arXiv.org:", with: "arXiv:")] {
            if let candidate, case .arxiv(let id)? = ScholarlyID.parse(candidate) { return id }
        }
        return nil
    }

    /// Запись arXiv — по номеру без версии: обновлённая статья приходит в ленту с новым id
    /// (`…v2`), но это та же статья, второй раз её класть не нужно.
    static func normalized(_ item: SyndicationItem) -> SyndicationItem {
        guard let id = arxivID(item) else { return item }
        var item = item
        item.id = "arxiv:" + id.id
        return item
    }

    static func isArXiv(_ feed: ArticleFeed) -> Bool {
        let host = feed.url.host()?.lowercased() ?? ""
        return host == "arxiv.org" || host.hasSuffix(".arxiv.org")
    }

    // MARK: - Обновление

    /// Обновить всё, что подошло по сроку (`force` — всё, кроме приостановленных),
    /// собрать выпуски, вычистить лишнее.
    @discardableResult
    public func refresh(force: Bool, settings: Settings = Settings(), now: Date = Date(), calendar: Calendar = .current) async -> Report {
        var report = Report()
        let due = await feeds.all().filter { $0.isDue(at: now, force: force) }
        let byHost = Array(Dictionary(grouping: due, by: { $0.url.host() ?? "" }).values)

        await withTaskGroup(of: Report.self) { group in
            var next = 0
            func launch() {
                guard next < byHost.count else { return }
                let batch = byHost[next]
                next += 1
                group.addTask {
                    var partial = Report()
                    // Один сайт — по одной ленте за раз, между запросами страниц — пауза.
                    for var feed in batch {
                        if Task.isCancelled { break }
                        let result = await self.refreshFeed(&feed, prefetched: nil, now: now)
                        try? await self.feeds.save(feed)
                        partial.articles += result.articles
                        if !result.items.isEmpty { partial.items[feed.id, default: []] += result.items[feed.id] ?? [] }
                        if feed.lastError != nil { partial.failedFeeds += 1 }
                    }
                    return partial
                }
            }
            for _ in 0..<Self.maxParallelHosts { launch() }
            for await partial in group {
                report.articles += partial.articles
                report.items.merge(partial.items) { $0 + $1 }
                report.failedFeeds += partial.failedFeeds
                launch()
            }
        }

        // Выпуски: по расписанию, независимо от того, отвечала ли лента.
        for var feed in await feeds.all() where feed.mode == .digest && !feed.isPaused {
            guard DigestSchedule.isDue(lastDigestAt: feed.lastDigestAt, now: now, weekday: settings.digestWeekday, calendar: calendar) else { continue }
            if await buildDigest(&feed, now: now) {
                report.digests += 1
                // Неделя выпуска — по дню недели выпуска, а не по дню сборки: устройства
                // собирают выпуск в разные дни, а неделя у них одна.
                let week = DigestSchedule.lastOccurrence(of: settings.digestWeekday, before: now, calendar: calendar) ?? now
                report.items[feed.id, default: []].append("digest:" + QuoteDigest.dayKey(week, calendar: calendar))
            }
            try? await feeds.save(feed)
        }
        report.removed = await prune(settings: settings, now: now)
        return report
    }

    /// Одна лента: условный запрос, разбор, новые записи — в статьи. Возвращает, сколько
    /// статей добавлено; итог проверки записывается в `feed`.
    func refreshFeed(_ feed: inout ArticleFeed, prefetched: FeedFetcher.Response?, parsed preparsed: SyndicationFeed? = nil, now: Date) async -> Report {
        var report = Report()
        let arxiv = Self.isArXiv(feed)
        let interval = arxiv ? Self.arxivFeedInterval : feed.mode == .digest ? Self.digestFeedInterval : Self.feedInterval
        let response: FeedFetcher.Response
        if let prefetched {
            response = prefetched
        } else {
            if feed.url.host() == ArXivAPI.host { await ArXivPace.shared.wait(arxivSpacing) }
            do {
                switch try await fetcher.get(feed.url, etag: feed.etag, lastModified: feed.lastModified) {
                case .notModified:
                    feed.succeeded(at: now, interval: interval, etag: nil, lastModified: nil)
                    return report
                case .fetched(let fetched):
                    response = fetched
                }
            } catch {
                feed.failed(error.localizedDescription, at: now, retryAfter: (error as? FeedFetcher.Failure)?.retryAfter)
                return report
            }
        }
        var parsed: SyndicationFeed
        do {
            parsed = try preparsed ?? FeedParser.parse(response.data, charset: response.charset)
        } catch {
            feed.failed(String(localized: "Ответ не похож на ленту"), at: now)
            return report
        }
        if arxiv { parsed.items = parsed.items.map(Self.normalized) }
        if !parsed.title.isEmpty, !arxiv, feed.title.isEmpty || feed.title == feed.url.host() { feed.title = parsed.title }
        feed.siteURL = feed.siteURL ?? parsed.siteURL
        feed.language = feed.language ?? parsed.language
        feed.succeeded(at: now, interval: interval, etag: response.etag, lastModified: response.lastModified)

        let known = Set(feed.knownIDs)
        var fresh: [SyndicationItem] = []
        var seen = known
        for item in parsed.items where seen.insert(item.id).inserted { fresh.append(item) }
        // Старые — вперёд: статьи ложатся на полку в порядке выхода.
        fresh.sort { ($0.published ?? .distantPast) < ($1.published ?? .distantPast) }
        let isFirst = feed.knownIDs.isEmpty && feed.pending.isEmpty && feed.lastDigestAt == feed.addedAt
        let (chosen, skipped) = Self.select(fresh, first: isFirst, mode: feed.mode, now: now)
        feed.remember(skipped.map(\.id))

        var first = true
        for item in chosen {
            if Task.isCancelled { break }
            switch await ingest(item, into: &feed, pausing: !first) {
            case .added:
                report.articles += 1
                report.items[feed.id, default: []].append(item.id)
                feed.remember([item.id])
            case .skipped:
                feed.remember([item.id])
            case .retry:
                break
            }
            first = false
        }
        return report
    }

    /// Какие из новых записей превращать в статьи: первая подписка — три последних
    /// (для выпуска — записи недели), дальше — не больше десяти самых свежих за раз.
    static func select(_ items: [SyndicationItem], first: Bool, mode: ArticleFeed.Mode, now: Date) -> (chosen: [SyndicationItem], skipped: [SyndicationItem]) {
        let limit: Int
        var pool = items
        if first {
            if mode == .digest {
                let cutoff = now.addingTimeInterval(-Double(initialDigestDays) * 86400)
                pool = items.filter { ($0.published ?? now) >= cutoff }
                limit = ArticleFeed.maxPending
            } else {
                limit = initialArticles
            }
        } else {
            limit = mode == .digest ? ArticleFeed.maxPending : maxPerRefresh
        }
        let chosen = Array(pool.suffix(limit))
        let chosenIDs = Set(chosen.map(\.id))
        return (chosen, items.filter { !chosenIDs.contains($0.id) })
    }

    enum Ingested { case added, skipped, retry }

    /// Запись → статья: на полку (по статье) или в ожидание выпуска.
    func ingest(_ item: SyndicationItem, into feed: inout ArticleFeed, pausing: Bool) async -> Ingested {
        if feed.mode == .perArticle, Self.isArXiv(feed), let id = Self.arxivID(item) {
            return await ingestPaper(id, feed: feed)
        }
        let built: (data: Data, link: URL)
        switch await build(item, feed: feed, pausing: pausing) {
        case .success(let value): built = value
        case .failure(let failure): return failure == .permanent ? .skipped : .retry
        }
        switch feed.mode {
        case .perArticle:
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("feed-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let file = folder.appendingPathComponent(ArticleImporter.fileName(item.title) + ".epub")
                try built.data.write(to: file)
                guard case .imported(let record) = try await store.importBook(from: file, announce: false) else { return .skipped }
                await store.setSource(bookID: record.id, url: built.link)
                await store.markArticle(bookID: record.id)
                await store.setFeed(bookID: record.id, feedID: feed.id)
                await ArticleImporter.ensureCollection(in: store, defaults: defaults)
                return .added
            } catch {
                return .retry
            }
        case .digest:
            let directory = await feeds.pendingDirectory(feed.id)
            let name = String(LibraryStore.contentHash(of: Data(item.id.utf8)).prefix(24)) + ".epub"
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try built.data.write(to: directory.appendingPathComponent(name), options: .atomic)
            } catch {
                return .retry
            }
            feed.pending.removeAll { $0.fileName == name }
            feed.pending.append(.init(itemID: item.id, title: item.title, date: item.published ?? Date(), fileName: name))
            // Потолок ожидающих: лишние старые — вон вместе с файлами.
            while feed.pending.count > ArticleFeed.maxPending {
                let dropped = feed.pending.removeFirst()
                try? FileManager.default.removeItem(at: directory.appendingPathComponent(dropped.fileName))
            }
            return .added
        }
    }

    /// Работа с arXiv — на полку научным импортом: сведения arXiv, HTML-версия книгой или PDF.
    /// Уже на полке или в «Хочу прочитать» (файла не нашлось) — дальше не пробуем.
    func ingestPaper(_ id: ArXivID, feed: ArticleFeed) async -> Ingested {
        do {
            switch try await ScholarlyImporter(store: store, client: scholarly).importWork(.arxiv(ArXivID(id: id.id))) {
            case .added(let record):
                await store.setFeed(bookID: record.id, feedID: feed.id)
                return .added
            case .duplicate, .wishlisted:
                return .skipped
            }
        } catch ScholarlySourceError.notFound {
            return .skipped
        } catch {
            return .retry
        }
    }

    enum BuildFailure: Error { case permanent, transient }

    /// Собрать EPUB статьи: текст из ленты или со страницы (`FullText`), картинки — с
    /// потолком, метаданные — из записи ленты.
    func build(_ item: SyndicationItem, feed: ArticleFeed, pausing: Bool) async -> Result<(data: Data, link: URL), BuildFailure> {
        guard let link = item.link ?? feed.siteURL else { return .failure(.permanent) }
        let published = item.published.map { ISO8601DateFormatter().string(from: $0) }
        let siteName = feed.title.isEmpty ? nil : feed.title

        var fromFeed: WebArticle?
        if let html = item.body {
            fromFeed = Readability.article(fragment: html, url: link, title: item.title, author: item.author, published: published,
                                           siteName: siteName, language: feed.language)
        }
        let feedIsFull = item.html != nil && (fromFeed?.textLength ?? 0) >= Self.fullTextLength
        var article = fromFeed
        var transient = false
        let wantsPage: Bool
        switch Self.arxivID(item) != nil && Self.isArXiv(feed) ? .feedOnly : feed.fullText {
        case .feedOnly: wantsPage = fromFeed == nil
        case .auto: wantsPage = !feedIsFull
        case .page: wantsPage = true
        }
        if wantsPage {
            if pausing { try? await Task.sleep(for: .milliseconds(400)) }
            do {
                if case .fetched(let page) = try await fetcher.get(link, accept: "text/html, application/xhtml+xml;q=0.9, */*;q=0.5", referer: feed.siteURL) {
                    if var extracted = Readability.extract(html: Readability.decode(page.data), url: link),
                       extracted.textLength >= (fromFeed?.textLength ?? 0) {
                        // Заголовок и подпись — из ленты: они точнее, чем угаданные со страницы.
                        if !item.title.isEmpty { extracted.title = item.title }
                        extracted.author = extracted.author ?? item.author
                        extracted.published = extracted.published ?? published
                        extracted.siteName = siteName ?? extracted.siteName
                        extracted.language = extracted.language ?? feed.language
                        article = extracted
                    }
                }
            } catch {
                transient = (error as? FeedFetcher.Failure).map { if case .status(let code, _) = $0 { code >= 500 || code == 429 } else { true } } ?? true
            }
        }
        guard var article else { return .failure(transient ? .transient : .permanent) }
        if article.title.isEmpty { article.title = item.title.isEmpty ? link.absoluteString : item.title }
        let images = await importer.download(Array(article.images.prefix(Self.maxImages)), referer: link)
        return .success((ArticleBook.epub(article, images: images), link))
    }

    // MARK: - Выпуск

    /// Собрать выпуск из ожидающих статей: главами одной книги. Пусто — выпуска нет,
    /// но срок отмечается: следующий — через неделю.
    func buildDigest(_ feed: inout ArticleFeed, now: Date) async -> Bool {
        defer { feed.lastDigestAt = now }
        let directory = await feeds.pendingDirectory(feed.id)
        var pieces: [ArticleBook.Piece] = []
        for pending in feed.pending.sorted(by: { $0.date < $1.date }) {
            guard let data = try? Data(contentsOf: directory.appendingPathComponent(pending.fileName)),
                  let piece = ArticleBook.piece(from: data) else { continue }
            pieces.append(piece)
        }
        let files = feed.pending.map(\.fileName)
        feed.pending = []
        defer { for name in files { try? FileManager.default.removeItem(at: directory.appendingPathComponent(name)) } }
        guard !pieces.isEmpty else { return false }

        let title = DigestSchedule.title(feed: feed.title, date: now)
        let data = ArticleBook.anthology(title: title, pieces: pieces, language: feed.language ?? "ru")
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("digest-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let file = folder.appendingPathComponent(ArticleImporter.fileName(title) + ".epub")
            try data.write(to: file)
            guard case .imported(let record) = try await store.importBook(from: file, announce: false) else { return false }
            await store.setSource(bookID: record.id, url: feed.url)
            await store.markArticle(bookID: record.id)
            await store.setFeed(bookID: record.id, feedID: feed.id)
            await ArticleImporter.ensureCollection(in: store, defaults: defaults)
            return true
        } catch {
            return false
        }
    }

    /// Выпуск сейчас, не дожидаясь дня недели.
    @discardableResult
    public func buildDigestNow(_ id: UUID, now: Date = Date()) async -> Bool {
        guard var feed = await feeds.feed(id: id) else { return false }
        let built = await buildDigest(&feed, now: now)
        try? await feeds.save(feed)
        return built
    }

    // MARK: - Чистка и «прочитано»

    /// Удалить устаревшее: по лимиту ленты и потолку размера. Своё не трогаем.
    @discardableResult
    public func prune(settings: Settings = Settings(), now: Date = Date()) async -> Int {
        let books = await store.books().filter { $0.feedID != nil }
        guard !books.isEmpty else { return 0 }
        let collections = await store.collections()
        var protected: Set<UUID> = []
        for record in books {
            let notes = await store.annotations(for: record.id)
            let hasNotes = !(notes.bookmarks.isEmpty && notes.highlights.isEmpty && notes.words.isEmpty && notes.inks.isEmpty)
            let inCollection = collections.contains { $0.bookIDs.contains(record.id) }
            if FeedRetention.isProtected(record, hasNotes: hasNotes, inCollection: inCollection) { protected.insert(record.id) }
        }
        let doomed = FeedRetention.plan(books: books, feeds: await feeds.all(), protected: protected, now: now, storageCap: settings.storageCap)
        for id in doomed {
            if let record = books.first(where: { $0.id == id }) { await store.delete(record) }
        }
        return doomed.count
    }

    /// Всё, что пришло из этой ленты, — прочитано.
    public func markAllRead(_ id: UUID) async {
        for record in await store.books() where record.feedID == id && !record.isFinished {
            await store.setFinished(bookID: record.id, rating: nil, review: nil)
        }
    }

    // MARK: - OPML

    /// Подписки из OPML — без походов в сеть: первое обновление возьмёт только последние
    /// статьи каждой ленты. Возвращает (добавлено, уже были).
    public func importOPML(_ data: Data, mode: ArticleFeed.Mode = .perArticle) async -> (added: Int, skipped: Int) {
        var added = 0
        var skipped = 0
        for entry in OPML.parse(data) {
            if await feeds.feed(for: entry.feedURL) != nil { skipped += 1; continue }
            let feed = ArticleFeed(url: entry.feedURL, title: entry.title, siteURL: entry.siteURL, mode: mode)
            if (try? await feeds.save(feed)) != nil { added += 1 }
        }
        return (added, skipped)
    }

    public func exportOPML() async -> Data {
        OPML.export(await feeds.all())
    }
}
