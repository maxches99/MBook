import Foundation
import MBookDomain
import MBookLibrary
import MBookUpdates
import Observation

/// Ленты RSS/Atom для экрана и фоновых проверок. Работу делает `ArticleFeedService`;
/// здесь — состояние для SwiftUI, настройки и защита от двух обновлений сразу.
@MainActor
@Observable
public final class ArticleFeedCenter {
    public private(set) var feeds: [ArticleFeed] = []
    /// Непрочитанные статьи по лентам.
    public private(set) var unread: [UUID: Int] = [:]
    public private(set) var isRefreshing = false
    /// Растёт, когда на полке что-то появилось или исчезло, — полка по нему перечитывается.
    public private(set) var revision = 0
    public private(set) var lastReport: ArticleFeedService.Report?

    public let service: ArticleFeedService
    private let store: LibraryStore

    public init(store: LibraryStore, root: URL = LibraryStore.defaultRoot(), session: URLSession = FeedFetcher.makeSession()) {
        self.store = store
        service = ArticleFeedService(store: store, root: root, session: session)
        Task { await reload() }
    }

    // MARK: - Настройки

    /// День недели выпуска (1 — воскресенье … 7 — суббота).
    public var digestWeekday: Int {
        get { UserDefaults.standard.object(forKey: "feeds.digestWeekday") as? Int ?? 7 }
        set { UserDefaults.standard.set(min(max(newValue, 1), 7), forKey: "feeds.digestWeekday") }
    }

    /// Потолок размера статей из лент, МБ.
    public var storageCapMB: Int {
        get { UserDefaults.standard.object(forKey: "feeds.storageCapMB") as? Int ?? (FeedRetention.defaultStorageCap >> 20) }
        set { UserDefaults.standard.set(min(max(newValue, 50), 4000), forKey: "feeds.storageCapMB") }
    }

    var settings: ArticleFeedService.Settings {
        .init(digestWeekday: digestWeekday, storageCap: storageCapMB << 20)
    }

    // MARK: - Обновление

    public func reload() async {
        feeds = await service.feeds.all()
        var counts: [UUID: Int] = [:]
        for record in await store.books() where !record.isFinished {
            if let id = record.feedID { counts[id, default: 0] += 1 }
        }
        unread = counts
    }

    /// При запуске и возвращении в приложение: то, чему подошёл срок.
    public func refreshIfDue() {
        guard !isRefreshing else { return }
        Task { await refresh(force: false) }
    }

    /// Обновить ленты. Возвращает, сколько новых статей и выпусков появилось.
    @discardableResult
    public func refresh(force: Bool) async -> Int {
        guard !isRefreshing else { return 0 }
        isRefreshing = true
        defer { isRefreshing = false }
        let report = await service.refresh(force: force, settings: settings)
        lastReport = report
        await reload()
        if report.articles + report.digests + report.removed > 0 { revision += 1 }
        return report.articles + report.digests
    }

    // MARK: - Правка

    public func subscribe(_ found: ArticleFeedService.Discovered, mode: ArticleFeed.Mode) async throws {
        try await service.subscribe(found, mode: mode, settings: settings)
        await reload()
        revision += 1
        ProfileFiles.announce()
    }

    /// Подписка на запрос к arXiv (ADR-123).
    public func subscribe(arXiv query: ArXivQuery, mode: ArticleFeed.Mode) async throws {
        try await service.subscribe(arXiv: query, mode: mode, settings: settings)
        await reload()
        revision += 1
        ProfileFiles.announce()
    }

    /// Подписка на этот запрос уже есть.
    public func isSubscribed(arXiv query: ArXivQuery) -> Bool {
        var feedQuery = query
        feedQuery.sort = .submittedDate
        guard let url = ArXivAPI.searchURL(feedQuery, count: 50) else { return false }
        return feeds.contains { $0.url == url }
    }

    /// Правка пользователя: она же — правка для синхронизации профиля (ADR-074).
    public func update(_ feed: ArticleFeed) async {
        var feed = feed
        feed.modifiedAt = Date()
        try? await service.feeds.save(feed)
        await reload()
        ProfileFiles.announce()
    }

    public func remove(_ id: UUID) async {
        try? await service.feeds.remove(id)
        await reload()
    }

    public func markAllRead(_ id: UUID) async {
        await service.markAllRead(id)
        await reload()
    }

    public func buildDigestNow(_ id: UUID) async -> Bool {
        let built = await service.buildDigestNow(id)
        await reload()
        if built { revision += 1 }
        return built
    }

    public func importOPML(_ data: Data) async -> (added: Int, skipped: Int) {
        let result = await service.importOPML(data)
        await reload()
        // Новые подписки сразу подтянут по последним статьям.
        if result.added > 0 {
            ProfileFiles.announce()
            Task { await refresh(force: false) }
        }
        return result
    }
}
