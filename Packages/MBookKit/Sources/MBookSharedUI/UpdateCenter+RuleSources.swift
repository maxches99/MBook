import Foundation
import MBookDomain
import MBookOPDS
import MBookUpdates
import Network

/// Источники комиксов по правилам в «Обновлениях» (ADR-075): подписки на наборы
/// правил, колокольчики на сериях и проверка исправности. Всё идёт в той же
/// проверке, что книги и каталоги: при запуске раз в 6 часов, по кнопке и в фоне.
extension UpdateCenter {
    func reloadRuleState() async {
        seriesSubscriptions = await seriesStore.all()
        ruleSubscriptions = await ruleSubscriptionStore.all()
        ruleHealth = await healthStore.all()
        runPendingChapterDownloads()
    }

    /// Наборы правил, новые главы, исправность. Возвращает строки для уведомления.
    func checkRuleSources(force: Bool) async -> [String] {
        announcedSeries = []
        await refreshRuleSubscriptions()
        var clients: [String: RuleSourceSession] = [:]
        let lines = await checkSeries(clients: &clients)
        for source in await ruleSources.sources() where ruleHealth[source.id]?.isDue() ?? true {
            if Task.isCancelled { break }
            let session = await client(for: source, cache: &clients)
            await probe(source, session: session)
        }
        return lines
    }

    /// Клиент источника с сессией прошлой проверки «не робот», один на проверку.
    private func client(for source: RuleSource, cache: inout [String: RuleSourceSession]) async -> RuleSourceSession {
        if let session = cache[source.id] { return session }
        let session = RuleSourceSession(source: source)
        await RuleSourceBrowserSession.restore(session)
        cache[source.id] = session
        return session
    }

    // MARK: - Исправность

    /// «Проверить сейчас» у источника — без оглядки на срок.
    public func checkHealth(_ source: RuleSource) async {
        let session = RuleSourceSession(source: source)
        await RuleSourceBrowserSession.restore(session)
        await probe(source, session: session)
    }

    private func probe(_ source: RuleSource, session: RuleSourceSession) async {
        var outcome = await RuleSourceProbe.run(source, client: session.client)
        // Проверка «не робот» — пробуем пройти её невидимым браузером, пока
        // приложение на экране; в фоне браузер не работает, там только отметка.
        if outcome == .browserCheck, AppActivity.isForeground,
           await HiddenSiteCheck.pass(session.gate, from: source.baseURL) {
            outcome = await RuleSourceProbe.run(source, client: session.client)
        }
        ruleHealth[source.id] = await healthStore.record(outcome, for: source.id)
    }

    /// Источник удалён или правила поменялись — старые неудачи не в счёт.
    public func resetHealth(_ sourceID: String) async {
        await healthStore.reset(sourceID)
        ruleHealth[sourceID] = nil
    }

    // MARK: - Наборы правил

    /// Подписка, из которой пришёл источник.
    public func ruleSubscription(forSource id: String) -> RuleSubscription? {
        ruleSubscriptions.first { $0.origins[id] != nil }
    }

    /// Обновление правил, ждущее решения, — у источника `id`.
    public func pendingRuleUpdate(forSource id: String) -> RuleSource? {
        ruleSubscriptions.lazy.compactMap { $0.pending(for: id) }.first
    }

    /// Подписаться на набор: источники `adopted` уже сохранены импортом.
    public func subscribeToRules(url: URL, title: String, adopted: [RuleSource]) async {
        var subscription = ruleSubscriptions.first { $0.url == url } ?? RuleSubscription(url: url, title: title)
        subscription.adopt(adopted)
        subscription.checkedAt = Date()
        subscription.modifiedAt = Date()
        try? await ruleSubscriptionStore.save(subscription)
        ruleSubscriptions = await ruleSubscriptionStore.all()
        ProfileFiles.announce()
    }

    /// Отписка не удаляет источники: они просто перестают обновляться.
    public func unsubscribeFromRules(_ id: UUID) async {
        try? await ruleSubscriptionStore.remove(id)
        ruleSubscriptions = await ruleSubscriptionStore.all()
    }

    /// Забрать наборы правил; `only` — один набор («Обновить правила» у сломанного источника).
    public func refreshRuleSubscriptions(only: UUID? = nil) async {
        let client = RuleSubscriptionClient()
        var changed = false
        for var subscription in await ruleSubscriptionStore.all() where only == nil || subscription.id == only {
            if Task.isCancelled { break }
            do {
                switch try await client.fetch(subscription.url, etag: subscription.etag, lastModified: subscription.lastModified) {
                case .notModified:
                    subscription.checkedAt = Date()
                    subscription.lastError = nil
                case .package(let package, let etag, let lastModified):
                    let changes = subscription.absorb(package, local: await ruleSources.sources())
                    subscription.etag = etag
                    subscription.lastModified = lastModified
                    if !changes.save.isEmpty {
                        try await ruleSources.save(changes.save)
                        for source in changes.save { await resetHealth(source.id) }
                    }
                    changed = changed || !changes.isEmpty
                }
            } catch {
                subscription.checkedAt = Date()
                subscription.lastError = error.localizedDescription
            }
            try? await ruleSubscriptionStore.save(subscription)
        }
        ruleSubscriptions = await ruleSubscriptionStore.all()
        if changed || only != nil { ruleRevision += 1 }
    }

    /// «Применить новые правила»: ваши правки уходят.
    public func acceptRuleUpdate(forSource id: String) async throws {
        guard var subscription = ruleSubscriptions.first(where: { $0.pending(for: id) != nil }),
              let rules = subscription.accept(id) else { return }
        try await ruleSources.save(rules)
        try await ruleSubscriptionStore.save(subscription)
        ProfileFiles.announce()
        await resetHealth(id)
        ruleSubscriptions = await ruleSubscriptionStore.all()
        ruleRevision += 1
    }

    /// «Оставить мои»: это обновление больше не предлагать.
    public func declineRuleUpdate(forSource id: String) async {
        guard var subscription = ruleSubscriptions.first(where: { $0.pending(for: id) != nil }) else { return }
        subscription.decline(id)
        try? await ruleSubscriptionStore.save(subscription)
        ruleSubscriptions = await ruleSubscriptionStore.all()
        ProfileFiles.announce()
    }

    // MARK: - Серии

    /// Есть очередь загрузок — «Догрузить» доступно.
    public var canDownloadChapters: Bool { downloads != nil }

    public var newChapterCount: Int { seriesSubscriptions.reduce(0) { $0 + $1.newChapters.count } }

    public func seriesSubscription(source: String, series: URL) -> RuleSeriesSubscription? {
        let key = ChapterReadMarks.canonical(series)
        return seriesSubscriptions.first { $0.sourceID == source && ChapterReadMarks.canonical($0.seriesURL) == key }
    }

    /// Колокольчик на странице серии: нынешние главы — уже виденные.
    public func subscribe(source: RuleSource, series: RuleSourceSeries) async {
        guard seriesSubscription(source: source.id, series: series.url) == nil else { return }
        let subscription = RuleSeriesSubscription(
            sourceID: source.id, seriesURL: series.url, title: series.title, cover: series.cover, chapters: series.chapters
        )
        try? await seriesStore.save(subscription)
        // Нынешние главы — виденные и на других устройствах (ADR-074).
        await marks.see(subscription.knownChapters, subscription: subscription.id)
        seriesSubscriptions = await seriesStore.all()
        ProfileFiles.announce()
        await Self.requestPermission()
    }

    public func unsubscribeSeries(_ id: UUID) async {
        try? await seriesStore.remove(id)
        await marks.remove(id)
        seriesSubscriptions = await seriesStore.all()
    }

    public func setAutoDownload(_ on: Bool, series id: UUID) async {
        guard var subscription = seriesSubscriptions.first(where: { $0.id == id }) else { return }
        subscription.autoDownload = on
        subscription.modifiedAt = Date()
        try? await seriesStore.save(subscription)
        seriesSubscriptions = await seriesStore.all()
        ProfileFiles.announce()
    }

    /// Серию открыли: свежие главы учтены, новое стало виденным.
    public func markSeen(series id: UUID, chapters: [RuleSourceChapter]) async {
        guard var subscription = seriesSubscriptions.first(where: { $0.id == id }) else { return }
        _ = subscription.absorb(chapters)
        let seen = subscription.newChapters.map { ChapterReadMarks.canonical($0.url) }
        subscription.markSeen()
        try? await seriesStore.save(subscription)
        await marks.see(seen, subscription: id)
        seriesSubscriptions = await seriesStore.all()
    }

    /// «Позже» в полосе над полкой — новое стало виденным, не открывая серию.
    public func markSeen(series id: UUID) async {
        guard var subscription = seriesSubscriptions.first(where: { $0.id == id }) else { return }
        let seen = subscription.newChapters.map { ChapterReadMarks.canonical($0.url) }
        subscription.markSeen()
        try? await seriesStore.save(subscription)
        await marks.see(seen, subscription: id)
        seriesSubscriptions = await seriesStore.all()
    }

    /// «Догрузить» (ADR-127): новые главы серии — в очередь на полку, как «На полку»
    /// со страницы серии, в любой сети; новое становится виденным. Возвращает,
    /// сколько глав поставлено в очередь.
    @discardableResult
    public func downloadNewChapters(series id: UUID) async throws -> Int {
        guard let downloads, let subscription = seriesSubscriptions.first(where: { $0.id == id }),
              !subscription.newChapters.isEmpty else { return 0 }
        guard let source = await ruleSources.source(id: subscription.sourceID) else {
            throw ChapterDownloadError.sourceMissing(subscription.title)
        }
        var cache: [String: RuleSourceSession] = [:]
        let session = await client(for: source, cache: &cache)
        let client = session.client
        let seriesURL = subscription.seriesURL
        // Карточка серии — название, авторы и обложка выпусков на полке, как при «На полку».
        let series = try await session.run { try await client.series(seriesURL) }
        let chapters = subscription.newChapters.map { (RuleSourceChapter(title: $0.title, url: $0.url), $0.number) }
        downloads.enqueueChapters(chapters, series: series, client: client)
        await markSeen(series: id)
        return chapters.count
    }

    /// «Догрузить всё» — по каждой серии с новыми главами; ошибки — по названиям серий.
    public func downloadAllNewChapters() async -> [String] {
        var failures: [String] = []
        for subscription in seriesSubscriptions where !subscription.newChapters.isEmpty {
            do { try await downloadNewChapters(series: subscription.id) } catch {
                failures.append("«\(subscription.title)»: \(error.localizedDescription)")
            }
        }
        return failures
    }

    /// «Догрузить» из уведомления: приложение могло ещё не создать центр обновлений —
    /// тогда просьба ждёт его и выполняется, когда подписки прочитаны.
    static func requestChapterDownload(_ ids: [UUID]) {
        pendingChapterDownloads += ids
        current?.runPendingChapterDownloads()
    }

    func runPendingChapterDownloads() {
        let ids = Self.pendingChapterDownloads
        guard !ids.isEmpty, !seriesSubscriptions.isEmpty else { return }
        Self.pendingChapterDownloads = []
        Task { for id in ids { _ = try? await downloadNewChapters(series: id) } }
    }

    /// Главы подписанных серий. Новые — строка для уведомления; у серий с
    /// автоскачиванием — в очередь на полку, если сеть — Wi-Fi.
    private func checkSeries(clients: inout [String: RuleSourceSession]) async -> [String] {
        var lines: [String] = []
        var unmetered: Bool?
        for var subscription in await seriesStore.all() {
            if Task.isCancelled { break }
            guard let source = await ruleSources.source(id: subscription.sourceID) else { continue }
            let session = await client(for: source, cache: &clients)
            let client = session.client
            do {
                let seriesURL = subscription.seriesURL
                // На экране — проверку пробует пройти невидимый браузер; в фоне — нет.
                let series = AppActivity.isForeground
                    ? try await session.run { try await client.series(seriesURL) }
                    : try await client.series(seriesURL)
                let fresh = subscription.absorb(series.chapters)
                // Виденное на другом устройстве — уже не новое; о чём оно уже уведомило —
                // второй раз не уведомляем (ADR-074). На полку новые главы всё равно идут:
                // файлов этого устройства другое не скачает.
                let marks = await self.marks.marks(subscription.id)
                subscription.markSeen(Set(marks.seen.keys))
                let announce = await self.marks.unannounced(
                    fresh.map { ChapterReadMarks.canonical($0.url) }.filter { marks.seen[$0] == nil }, subscription: subscription.id
                )
                if !announce.isEmpty {
                    lines.append(String(localized: "«\(subscription.title)»: новых глав — \(announce.count)"))
                    // Без автоскачивания — в уведомлении «Догрузить».
                    if !subscription.autoDownload { announcedSeries.append(subscription.id) }
                }
                if !fresh.isEmpty {
                    if subscription.autoDownload, let downloads {
                        if unmetered == nil { unmetered = await NetworkPath.isUnmetered() }
                        if unmetered == true {
                            downloads.enqueueChapters(
                                fresh.map { (RuleSourceChapter(title: $0.title, url: $0.url), $0.number) },
                                series: series, client: client
                            )
                        }
                    }
                }
            } catch {
                subscription.checkedAt = Date()
                subscription.lastError = error.localizedDescription
            }
            try? await seriesStore.save(subscription)
        }
        seriesSubscriptions = await seriesStore.all()
        return lines
    }
}

enum ChapterDownloadError: Error, LocalizedError {
    case sourceMissing(String)

    var errorDescription: String? {
        switch self {
        case .sourceMissing(let title):
            String(localized: "Источника серии «\(title)» больше нет в каталогах.")
        }
    }
}

/// Какая сейчас сеть: автоскачивание глав — только по Wi-Fi или проводу, не в
/// сотовой сети и не в режиме экономии данных.
enum NetworkPath {
    static func isUnmetered() async -> Bool {
        await withCheckedContinuation { continuation in
            let monitor = NWPathMonitor()
            let once = Once()
            monitor.pathUpdateHandler = { path in
                guard once.take() else { return }
                monitor.cancel()
                let local = path.usesInterfaceType(.wifi) || path.usesInterfaceType(.wiredEthernet)
                continuation.resume(returning: path.status == .satisfied && local && !path.isExpensive && !path.isConstrained)
            }
            monitor.start(queue: DispatchQueue(label: "mbook.network-path"))
        }
    }

    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var taken = false

        func take() -> Bool {
            lock.withLock {
                defer { taken = true }
                return !taken
            }
        }
    }
}
