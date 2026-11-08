import Foundation
import MBookDomain
import MBookLibrary
import MBookOPDS
import MBookUpdates
import Observation
import UserNotifications

extension Notification.Name {
    /// Список «Новое для вас» обновился — экранам перечитать его.
    public static let newReleasesChanged = Notification.Name("MBookNewReleasesChanged")
}

/// «Новое для вас» (ADR-116): новинки любимых авторов, продолжения циклов и книги из
/// «Хочу прочитать», появившиеся в каталогах. Проверка — раз в неделю при запуске и в
/// фоновой задаче обновлений, и по кнопке «Проверить сейчас»; находки — списком,
/// уведомление — одно сводное на проверку и без повторов.
@MainActor
@Observable
public final class NewReleasesCenter {
    public private(set) var findings: [ReleaseFinding] = []
    public private(set) var targets = ReleaseTargets()
    /// Явный выбор об авторах.
    public private(set) var choices: [FollowedAuthor] = []
    /// Что ждём в циклах — по ключу цикла.
    public private(set) var waiting: [String: ReleaseCheckState.SeriesWait] = [:]
    public private(set) var isChecking = false
    public private(set) var lastCheck: Date?
    /// Последний проход дошёл не до всех целей — продолжится сам.
    public private(set) var isPartial = false
    public private(set) var problems: [String] = []
    /// Есть ли где искать: каталоги OPDS.
    public private(set) var hasCatalogs = true
    /// Книги полки — для карточки автора.
    public private(set) var books: [BookRecord] = []
    /// Номера авторов на FantLab — по `AuthorName.key`; пустая строка — FantLab его не знает.
    public private(set) var fantLabIDs: [String: String] = [:]

    public let store: ReleaseWatchStore
    let library: LibraryStore
    let catalogStore: CatalogStore
    let downloads: DownloadCenter?
    private let bibliography: any ReleaseBibliography
    /// Кэш ответов каталогов и знание «где есть поиск» — на время жизни приложения.
    private let cache = CatalogResponseCache()
    private let capabilities = FederatedSearch.Capabilities()
    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    public init(library: LibraryStore, catalogStore: CatalogStore, root: URL, downloads: DownloadCenter?,
                bibliography: (any ReleaseBibliography)? = nil) {
        self.library = library
        self.catalogStore = catalogStore
        self.downloads = downloads
        self.bibliography = bibliography ?? FantLabBibliography.standard()
        store = ReleaseWatchStore(root: root)
        Task { await reload() }
        // Выбор об авторах и скрытое пришли с другого устройства; полка и «Хочу прочитать» поменялись.
        for name in [Notification.Name.profileDidSync, .wishlistChanged] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    Task { await self.reload() }
                }
            })
        }
    }

    // MARK: - Настройки (свои у устройства)

    public var isEnabled: Bool {
        get { access(keyPath: \.isEnabled); return !UserDefaults.standard.bool(forKey: "releases.disabled") }
        set { withMutation(keyPath: \.isEnabled) { UserDefaults.standard.set(!newValue, forKey: "releases.disabled") } }
    }

    public var scope: ReleaseScope {
        get {
            access(keyPath: \.scope)
            return ReleaseScope(rawValue: UserDefaults.standard.string(forKey: "releases.scope") ?? "") ?? .seriesAndAuthors
        }
        set {
            withMutation(keyPath: \.scope) { UserDefaults.standard.set(newValue.rawValue, forKey: "releases.scope") }
            Task { await reload() }
        }
    }

    public var notifies: Bool {
        get { access(keyPath: \.notifies); return !UserDefaults.standard.bool(forKey: "releases.quiet") }
        set { withMutation(keyPath: \.notifies) { UserDefaults.standard.set(!newValue, forKey: "releases.quiet") } }
    }

    /// Когда список последний раз открывали: новее — «новое» для баннера.
    private var viewedAt: Date? {
        get { access(keyPath: \.viewedAt); return UserDefaults.standard.object(forKey: "releases.viewedAt") as? Date }
        set { withMutation(keyPath: \.viewedAt) { UserDefaults.standard.set(newValue, forKey: "releases.viewedAt") } }
    }

    /// Нашлось после того, как список открывали в последний раз.
    public var newCount: Int {
        guard let viewedAt else { return findings.count }
        return findings.filter { $0.foundAt > viewedAt }.count
    }

    // MARK: - Состояние

    public func reload() async {
        let books = await library.books()
        let history = await library.readingHistory()
        let wishlist = await library.wishlist()
        choices = await store.authors()
        targets = ReleaseTargets.make(books: books, history: history, wishlist: wishlist, choices: choices, scope: scope)
        let state = await store.state()
        waiting = state.waiting
        fantLabIDs = state.fantLabIDs
        lastCheck = state.ranAt
        isPartial = state.ranAt != nil && (state.completedAt ?? .distantPast) < state.ranAt!
        let marks = await store.marks()
        let shelf = Self.shelfIndex(books, history)
        findings = ReleaseMatching.updated(await store.findings(), with: [], shelf: shelf, marks: marks, now: Date())
        self.books = books
        hasCatalogs = !(await catalogStore.catalogs()).isEmpty
    }

    static func shelfIndex(_ books: [BookRecord], _ history: [ReadingHistoryEntry]) -> Duplicates.ShelfIndex {
        Duplicates.ShelfIndex(books + history.map(\.placeholderRecord))
    }

    /// Книга легла на полку — убрать её из списка.
    public func refreshShelf() {
        Task { await reload() }
    }

    // MARK: - Проверка

    /// При запуске: если включено и подошёл срок (неделя или продолжение прерванного прохода).
    public func checkIfDue() {
        guard isEnabled, !isChecking else { return }
        Task {
            guard ReleaseSchedule.isDue(await store.state(), now: Date()) else { return }
            await check(force: false, notify: false, budget: .seconds(180))
        }
    }

    /// Фоновая задача обновлений: проверить, если подошёл срок, — коротко: системе
    /// нужно уложиться в полминуты. Возвращает, о скольких находках уведомили.
    public func checkInBackgroundIfDue() async -> Int {
        guard isEnabled, !isChecking, ReleaseSchedule.isDue(await store.state(), now: Date()) else { return 0 }
        return await check(force: false, notify: true, budget: .seconds(15))
    }

    /// Проверить. `force` — «Проверить сейчас»: все цели, не только давние, и заново
    /// авторов, которых FantLab в прошлый раз не знал. Возвращает число новых уведомлённых находок.
    @discardableResult
    public func check(force: Bool, notify: Bool = false, budget: Duration = .seconds(300)) async -> Int {
        guard !isChecking else { return 0 }
        isChecking = true
        defer { isChecking = false }
        if force { await cache.removeAll() }
        let now = Date()
        let books = await library.books()
        let history = await library.readingHistory()
        let wishlist = await library.wishlist()
        choices = await store.authors()
        targets = ReleaseTargets.make(books: books, history: history, wishlist: wishlist, choices: choices, scope: scope)

        let catalogs = await catalogStore.catalogs().sorted { ($0.lastUsedAt ?? $0.addedAt) > ($1.lastUsedAt ?? $1.addedAt) }
        hasCatalogs = !catalogs.isEmpty
        var searchTargets: [FederatedSearch.Target] = []
        for catalog in catalogs {
            let client = OPDSClient(credentials: await catalogStore.credentials(for: catalog), timeout: 15)
            let transport = CachingTransport(base: client, cache: cache, scope: catalog.id.uuidString)
            searchTargets.append(FederatedSearch.Target(catalog: catalog, transport: transport,
                                                        lacksPassword: await catalogStore.needsPassword(catalog)))
        }
        let state = await store.state()
        let due = ReleaseSchedule.due(targets.ids, checked: state.checked, now: now, force: force)
        let shelf = Self.shelfIndex(books, history)
        let checker = ReleaseChecker(
            catalogs: searchTargets, bibliography: bibliography,
            options: ReleaseChecker.Options(budget: budget, retryUnknownAuthors: force), capabilities: capabilities
        )
        let report = await checker.run(targets, due: due, state: state, shelf: shelf, now: now)
        try? await store.save(report.state)
        let marks = await store.marks()
        let updated = ReleaseMatching.updated(await store.findings(), with: report.findings, shelf: shelf, marks: marks, now: now)
        try? await store.save(updated)
        findings = updated
        waiting = report.state.waiting
        fantLabIDs = report.state.fantLabIDs
        lastCheck = report.state.ranAt
        isPartial = !report.isComplete
        problems = report.problems
        self.books = books
        NotificationCenter.default.post(name: .newReleasesChanged, object: nil)

        guard notify, notifies else { return 0 }
        let downloads = self.downloads
        let active = Set(updated.flatMap(\.offers).map(\.url).filter { downloads?.state(for: $0)?.isActive == true })
        let fresh = (try? await store.unannounced(updated, isDownloading: { active.contains($0) })) ?? []
        if let text = ReleaseMatching.noticeText(fresh) { await Self.notify(title: text.title, body: text.body) }
        return fresh.count
    }

    /// Список открыли — показанное больше не придёт уведомлением ни здесь, ни на других
    /// устройствах, а баннер «новое» гаснет.
    public func markShown() {
        viewedAt = Date()
        let shown = findings
        Task { _ = try? await store.unannounced(shown) }
    }

    // MARK: - Действия

    public func hide(_ finding: ReleaseFinding) {
        findings.removeAll { $0.id == finding.id }
        Task {
            try? await store.hide([finding.id])
            try? await store.save(findings)
        }
    }

    public func download(_ finding: ReleaseFinding, offer: ReleaseOffer? = nil) {
        guard let downloads, let offer = offer ?? finding.offers.first else { return }
        downloads.enqueue(offer.url, catalog: offer.catalog, title: offer.title)
    }

    public enum DownloadState: Equatable {
        case none, active, done
        case failed(String)
    }

    public func downloadState(_ finding: ReleaseFinding) -> DownloadState {
        guard let downloads else { return .none }
        var result = DownloadState.none
        for offer in finding.offers {
            switch downloads.state(for: offer.url) {
            case .queued?, .downloading?, .importing?: return .active
            case .done?: result = .done
            case .failed(let message)?: if result == .none { result = .failed(message) }
            case nil: break
            }
        }
        return result
    }

    /// Растёт, когда книга из каталога легла на полку, — список убирает её.
    public var importedCount: Int { downloads?.importedCount ?? 0 }

    /// Ссылка на автора на FantLab, если его там нашли.
    public func fantLabLink(for name: String) -> URL? {
        guard let id = fantLabIDs[AuthorName(name).key], !id.isEmpty else { return nil }
        return URL(string: "https://fantlab.ru/autor\(id)")
    }

    /// Находки, где автор — этот.
    public func findings(by name: String) -> [ReleaseFinding] {
        let parsed = AuthorName(name)
        return findings.filter { $0.authors.contains { AuthorName.same(AuthorName($0), parsed) } }
    }

    /// Книги этого автора на полке.
    public func books(by name: String) -> [BookRecord] {
        let parsed = AuthorName(name)
        return books.filter { $0.authors.contains { AuthorName.same(AuthorName($0), parsed) } }
    }

    /// Авторы с явным «Не следить».
    public var unfollowed: [FollowedAuthor] {
        choices.filter { !$0.isFollowed }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// Явный выбор: true — «Следить», false — «Не следить», nil — решает полка.
    public func choice(for name: String) -> Bool? {
        let parsed = AuthorName(name)
        return choices.first { $0.id == parsed.key || AuthorName.same(AuthorName($0.name), parsed) }?.isFollowed
    }

    /// Отслеживается ли автор сейчас — по выбору или по полке.
    public func isTracked(_ name: String) -> Bool {
        if let choice = choice(for: name) { return choice }
        return autoTarget(for: name) != nil
    }

    /// Цель-автор, если он отслеживается (в том числе сам по полке).
    public func autoTarget(for name: String) -> AuthorTarget? {
        let parsed = AuthorName(name)
        let auto = ReleaseTargets.make(books: books, history: [], wishlist: [], choices: [], scope: .seriesAndAuthors)
        return targets.authors.first { AuthorName.same(AuthorName($0.name), parsed) }
            ?? auto.authors.first { AuthorName.same(AuthorName($0.name), parsed) }
    }

    public func follow(_ name: String, _ followed: Bool) {
        Task {
            try? await store.setFollowed(name, followed)
            await reload()
            if followed { await Self.requestPermission() }
        }
    }

    /// «Пусть решает полка» — снять явный выбор.
    public func clearChoice(_ name: String) {
        Task {
            try? await store.clearChoice(name)
            await reload()
        }
    }

    // MARK: - Уведомление

    static func requestPermission() async {
        _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge])
    }

    /// Одно сводное уведомление; нажатие открывает «Новое для вас». В фокусе, где
    /// приглушили подписки, приходит тихо (ADR-066).
    static func notify(title: String, body: String) async {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.userInfo = ["kind": FocusFilter.Notice.subscriptions.rawValue, "newReleases": true]
        if FocusFilterStore.load()?.mutes(.subscriptions) == true { content.interruptionLevel = .passive }
        let request = UNNotificationRequest(identifier: "new-releases-\(UUID().uuidString)", content: content, trigger: nil)
        try? await UNUserNotificationCenter.current().add(request)
    }
}
