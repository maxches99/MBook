import Foundation
import MBookDomain
import MBookLibrary
import MBookOPDS
import MBookReader
import MBookUpdates
import Observation
import UserNotifications

/// Обновления: книги по их источнику, подписки на разделы каталогов и на серии
/// источников по правилам, наборы правил и исправность источников (ADR-075).
/// Проверка — при открытии приложения, если с прошлой прошло 6 часов, по кнопке
/// и в фоне (iOS). Нашлось новое в фоне — уведомление.
@MainActor
@Observable
public final class UpdateCenter {
    /// Найденные новые версии книг: ждут «Обновить».
    public internal(set) var bookUpdates: [UUID: BookUpdate] = [:]
    /// Что изменилось в найденных версиях (ADR-111) — сводка для плашки и уведомления.
    public internal(set) var versionDiffs: [UUID: VersionDiff] = [:]
    public private(set) var subscriptions: [FeedSubscription] = []
    /// Колокольчики на сериях источников по правилам.
    public internal(set) var seriesSubscriptions: [RuleSeriesSubscription] = []
    /// Подписки на наборы правил.
    public internal(set) var ruleSubscriptions: [RuleSubscription] = []
    /// Исправность источников по `id` правил.
    public internal(set) var ruleHealth: [String: RuleSourceHealth] = [:]
    /// Растёт, когда обновление поменяло список источников, — экраны перечитывают его.
    public internal(set) var ruleRevision = 0
    public private(set) var isChecking = false
    public private(set) var lastCheck: Date? {
        didSet { UserDefaults.standard.set(lastCheck, forKey: "updates.lastCheck") }
    }

    public var isEnabled: Bool {
        get { !UserDefaults.standard.bool(forKey: "updates.disabled") }
        set { UserDefaults.standard.set(!newValue, forKey: "updates.disabled") }
    }

    public let store: LibraryStore
    public let catalogStore: CatalogStore
    /// Подписки на разделы и отметки «уведомили / видели», общие с другими
    /// устройствами (ADR-074), — те же экземпляры отдаются синхронизации профиля.
    public let feeds: FeedSubscriptionStore
    public let marks: SubscriptionMarksStore
    /// Ленты RSS/Atom (ADR-067): обновляются вместе с остальным — при запуске и в фоне.
    public let articleFeeds: ArticleFeedCenter
    private let interval: TimeInterval = 6 * 3600
    /// Источники по правилам — то же хранилище, что у экрана каталогов.
    public let ruleSources: RuleSourceStore
    let seriesStore: RuleSeriesSubscriptionStore
    let ruleSubscriptionStore: RuleSubscriptionStore
    let healthStore: RuleSourceHealthStore
    /// Очередь глав на полку — для новых глав подписанных серий (только по Wi-Fi).
    let downloads: DownloadCenter?
    /// «Новое для вас» (ADR-116): новинки авторов и продолжения циклов в каталогах —
    /// раз в неделю, в той же фоновой задаче.
    public let releases: NewReleasesCenter

    public init(
        store: LibraryStore, catalogStore: CatalogStore, root: URL = LibraryStore.defaultRoot(), downloads: DownloadCenter? = nil
    ) {
        self.store = store
        self.catalogStore = catalogStore
        self.downloads = downloads
        feeds = FeedSubscriptionStore(root: root)
        marks = SubscriptionMarksStore(root: root)
        articleFeeds = ArticleFeedCenter(store: store, root: root)
        ruleSources = RuleSourceStore.shared(root: catalogStore.root)
        seriesStore = RuleSeriesSubscriptionStore(root: root)
        ruleSubscriptionStore = RuleSubscriptionStore(root: root)
        healthStore = RuleSourceHealthStore(root: root)
        releases = NewReleasesCenter(library: store, catalogStore: catalogStore, root: root, downloads: downloads)
        lastCheck = UserDefaults.standard.object(forKey: "updates.lastCheck") as? Date
        Self.current = self
        Task {
            subscriptions = await feeds.all()
            await reloadRuleState()
        }
        // Подписки, ленты и серии пришли с другого устройства или из файла профиля.
        profileObserver = NotificationCenter.default.addObserver(forName: .profileDidSync, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                Task {
                    self.subscriptions = await self.feeds.all()
                    await self.articleFeeds.reload()
                    await self.reloadRuleState()
                }
            }
        }
    }

    @ObservationIgnored private var profileObserver: NSObjectProtocol?
    /// Серии, о новых главах которых сообщает эта проверка, — для «Догрузить» в уведомлении.
    @ObservationIgnored var announcedSeries: [UUID] = []
    /// Центр обновлений приложения — для действия «Догрузить» из уведомления.
    static weak var current: UpdateCenter?
    static var pendingChapterDownloads: [UUID] = []

    public var newInFeeds: Int { subscriptions.reduce(0) { $0 + $1.newEntries.count } }

    public func checkIfDue() {
        // Ленты знают свои сроки сами (не чаще раза в час, откат после ошибок).
        if isEnabled { articleFeeds.refreshIfDue() }
        // Новинки знают свой срок сами (неделя) и включаются отдельно.
        releases.checkIfDue()
        guard isEnabled, !isChecking else { return }
        if let lastCheck, Date().timeIntervalSince(lastCheck) < interval { return }
        Task { await check(force: false) }
    }

    /// Проверить всё. Возвращает, сколько нового нашлось, — для фоновой задачи.
    @discardableResult
    public func check(force: Bool, notify: Bool = false) async -> Int {
        guard !isChecking else { return 0 }
        isChecking = true
        defer {
            isChecking = false
            lastCheck = Date()
        }
        var found: [String] = []
        var foundFeeds: [String] = []
        // Фанфики проверяются от имени вошедшего в браузере фикбука.
        await Ficbook.shareCookies()
        await AO3Session.shareCookies()

        let books = await store.books()
        let due = force ? books.filter(\.checksSource) : BookUpdater.due(books, interval: interval)
        let updater = BookUpdater(store: store)
        for record in due where bookUpdates[record.id] == nil {
            if let update = try? await updater.check(record) {
                bookUpdates[record.id] = update
                let diff = await summarize(update)
                found.append("«\(update.title)»: \(diff?.headline ?? update.summary)")
            }
        }

        // Препринты arXiv: новые версии и выход в журнале — раз в неделю (ADR-123).
        found += await checkArXiv(force: force)

        for var subscription in await feeds.all() {
            let credentials = await catalogStore.credentials(forCatalogID: subscription.catalogID)
            guard let feed = try? await OPDSClient(credentials: credentials).feed(at: subscription.url) else { continue }
            let fresh = subscription.absorb(feed.entries)
            // Виденное на другом устройстве — уже не новое; о чём оно уже уведомило —
            // не уведомляем второй раз (ADR-074).
            let marks = await self.marks.marks(subscription.id)
            subscription.markSeen(Set(marks.seen.keys))
            try? await feeds.save(subscription)
            let announce = await self.marks.unannounced(fresh.map(\.id).filter { marks.seen[$0] == nil }, subscription: subscription.id)
            if !announce.isEmpty { foundFeeds.append(String(localized: "«\(subscription.title)»: новых книг — \(announce.count)")) }
        }
        subscriptions = await feeds.all()

        // Ленты: новые статьи и выпуски. В фоне уважаем сроки лент, вручную — обновляем всё.
        await articleFeeds.refresh(force: force)
        var articles = 0
        for (feedID, items) in articleFeeds.lastReport?.items ?? [:] {
            articles += await marks.unannounced(items, subscription: feedID).count
        }
        if articles > 0 { foundFeeds.append(String(localized: "Ленты: новых статей и выпусков — \(articles)")) }

        // Источники по правилам: наборы правил, новые главы серий, исправность (ADR-075).
        foundFeeds += await checkRuleSources(force: force)

        if notify {
            if !found.isEmpty { await Self.notify(found, kind: .bookUpdates) }
            if !foundFeeds.isEmpty { await Self.notify(foundFeeds, kind: .subscriptions, series: announcedSeries) }
        }
        // Новинки — в фоновой задаче, если подошла неделя; своё сводное уведомление.
        let releasesFound = notify ? await releases.checkInBackgroundIfDue() : 0
        return found.count + foundFeeds.count + releasesFound
    }

    /// Проверить одну книгу — из её карточки.
    public func check(_ record: BookRecord) async -> BookUpdate? {
        if !record.checksSource, record.scholarly?.arxiv != nil { return await checkArXiv(record) }
        guard let update = try? await BookUpdater(store: store).check(record) else { return nil }
        bookUpdates[record.id] = update
        _ = await summarize(update)
        return update
    }

    /// Заменить книгу новой версией: место чтения и цитаты остаются.
    public func apply(_ bookID: UUID) async throws {
        guard let update = bookUpdates[bookID] else { return }
        defer { try? FileManager.default.removeItem(at: update.file.deletingLastPathComponent()) }
        // Цитаты, закладки и место — по сравнению абзацев; сводка ложится к книге (ADR-111).
        try await VersionMigration.update(bookID: bookID, with: update.file, store: store)
        versionDiffs[bookID] = nil
        if let chapters = update.sourceChapters { await store.setSourceChapters(bookID: bookID, count: chapters) }
        if let arxiv = update.arxiv { await store.setArXivVersion(arxiv, bookID: bookID) }
        bookUpdates[bookID] = nil
    }

    public func dismiss(_ bookID: UUID) {
        versionDiffs[bookID] = nil
        if let update = bookUpdates.removeValue(forKey: bookID) {
            try? FileManager.default.removeItem(at: update.file.deletingLastPathComponent())
        }
    }

    // MARK: - Подписки

    public func subscription(for url: URL) -> FeedSubscription? {
        subscriptions.first { $0.url == url }
    }

    public func subscribe(catalogID: UUID, url: URL, title: String, current: [OPDSEntry]) async {
        let subscription = FeedSubscription(catalogID: catalogID, url: url, title: title, knownIDs: current.map(\.id))
        try? await feeds.save(subscription)
        // Что в разделе уже есть — видели: на других устройствах оно тоже не новое.
        await marks.see(subscription.knownIDs, subscription: subscription.id)
        subscriptions = await feeds.all()
        ProfileFiles.announce()
        await Self.requestPermission()
    }

    public func unsubscribe(_ id: UUID) async {
        try? await feeds.remove(id)
        await marks.remove(id)
        subscriptions = await feeds.all()
    }

    public func markSeen(_ url: URL) async {
        guard var subscription = subscription(for: url), !subscription.newEntries.isEmpty else { return }
        let seen = subscription.newEntries.map(\.id)
        subscription.markSeen()
        try? await feeds.save(subscription)
        await marks.see(seen, subscription: subscription.id)
        subscriptions = await feeds.all()
    }

    // MARK: - Уведомления

    public static func requestPermission() async {
        _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge])
    }

    /// В режиме фокусировки уведомления, которые там приглушили, приходят тихо:
    /// без баннера и звука, но остаются в списке уведомлений (ADR-066).
    /// `series` — серии с новыми главами: у уведомления действие «Догрузить» (ADR-127).
    static func notify(_ lines: [String], kind: FocusFilter.Notice, series: [UUID] = []) async {
        let content = UNMutableNotificationContent()
        content.title = lines.count == 1 ? String(localized: "Вышло обновление") : String(localized: "Вышли обновления")
        content.body = lines.prefix(4).joined(separator: "\n")
        content.userInfo = ["kind": kind.rawValue]
        if !series.isEmpty {
            content.userInfo["newChapterSeries"] = series.map(\.uuidString)
            content.categoryIdentifier = NotificationRouter.newChaptersCategory
        }
        if FocusFilterStore.load()?.mutes(kind) == true { content.interruptionLevel = .passive }
        let request = UNNotificationRequest(identifier: "updates-\(UUID().uuidString)", content: content, trigger: nil)
        try? await UNUserNotificationCenter.current().add(request)
    }
}
