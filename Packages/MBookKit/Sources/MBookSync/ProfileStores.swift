import Foundation
import MBookDomain
import MBookLibrary
import MBookOPDS
import MBookTypeset
import MBookUpdates

/// Хранилища профиля этого устройства: собрать из них `ProfileState` и разложить
/// слитый профиль обратно. Экземпляры — те же, с которыми работает интерфейс:
/// у хранилищ кэш в памяти, и запись в обход него не была бы видна.
public struct ProfileStores: Sendable {
    public let library: LibraryStore
    public let catalogs: CatalogStore
    public let ruleSources: RuleSourceStore
    public let subscriptions: FeedSubscriptionStore
    public let marks: SubscriptionMarksStore
    public let articleFeeds: ArticleFeedStore
    public let presets: ReaderPresetStore
    public let places: StreamPlaceStore
    /// Наборы правил, колокольчики на сериях и прочитанные главы (ADR-075).
    public let ruleSubscriptions: RuleSubscriptionStore
    public let seriesSubscriptions: RuleSeriesSubscriptionStore
    public let chapterReads: ChapterReadStore
    /// История «Подборки дня» (`QuoteDigestService.historyURL`).
    public let digestURL: URL
    /// Новинки (ADR-116): выбор об авторах и отметки находок.
    public let releases: ReleaseWatchStore

    public init(
        library: LibraryStore, catalogs: CatalogStore, ruleSources: RuleSourceStore, subscriptions: FeedSubscriptionStore,
        marks: SubscriptionMarksStore, articleFeeds: ArticleFeedStore, presets: ReaderPresetStore, places: StreamPlaceStore,
        ruleSubscriptions: RuleSubscriptionStore, seriesSubscriptions: RuleSeriesSubscriptionStore, chapterReads: ChapterReadStore,
        digestURL: URL, releases: ReleaseWatchStore? = nil
    ) {
        self.library = library
        self.catalogs = catalogs
        self.ruleSources = ruleSources
        self.subscriptions = subscriptions
        self.marks = marks
        self.articleFeeds = articleFeeds
        self.presets = presets
        self.places = places
        self.ruleSubscriptions = ruleSubscriptions
        self.seriesSubscriptions = seriesSubscriptions
        self.chapterReads = chapterReads
        self.digestURL = digestURL
        self.releases = releases ?? ReleaseWatchStore(root: catalogs.root)
    }

    /// Всё в одной папке — для тестов и для устройства без интерфейса.
    public init(root: URL, library: LibraryStore, keychain: KeychainStore = KeychainStore(service: "MBook.OPDS")) {
        self.init(
            library: library, catalogs: CatalogStore(root: root, keychain: keychain), ruleSources: RuleSourceStore.shared(root: root),
            subscriptions: FeedSubscriptionStore(root: root), marks: SubscriptionMarksStore(root: root),
            articleFeeds: ArticleFeedStore(root: root), presets: ReaderPresetStore(root: root), places: StreamPlaceStore(root: root),
            ruleSubscriptions: RuleSubscriptionStore(root: root), seriesSubscriptions: RuleSeriesSubscriptionStore(root: root),
            chapterReads: ChapterReadStore(root: root), digestURL: root.appendingPathComponent("quote-digest.json"),
            releases: ReleaseWatchStore(root: root)
        )
    }

    /// Файлы профиля подменили целиком (восстановление резервной копии, ADR-095):
    /// кэши хранилищ — прочь, следующее чтение — с диска.
    public func dropCaches() async {
        await catalogs.dropCache()
        await ruleSources.dropCache()
        await subscriptions.dropCache()
        await marks.dropCache()
        await articleFeeds.dropCache()
        await presets.dropCache()
        await places.dropCache()
        await ruleSubscriptions.dropCache()
        await seriesSubscriptions.dropCache()
        await chapterReads.dropCache()
        await releases.dropCache()
        await library.reloadFromDisk()
    }

    // MARK: - Снимок

    /// Профиль этого устройства. `full` — для файла профиля: ещё «Хочу прочитать» и словарик.
    public func snapshot(device: SyncDevice, full: Bool = false) async -> ProfileState {
        var state = ProfileState(deviceID: device.id, deviceName: device.name)
        state.catalogs = await catalogs.catalogs().map { catalog in
            var catalog = catalog
            catalog.lastUsedAt = nil
            return catalog
        }
        .sorted { $0.id.uuidString < $1.id.uuidString }
        state.catalogsDeleted = await catalogs.deleted()

        let info = await ruleSources.syncInfo()
        state.ruleSources = await ruleSources.sources().map { SyncedRuleSource(source: $0, modifiedAt: info.modified[$0.id] ?? ProfileMerge.epoch) }
            .sorted { $0.source.id < $1.source.id }
        state.ruleSourcesDeleted = info.deleted

        let subscriptions = await subscriptions.all()
        state.subscriptions = subscriptions.map(SyncedSubscription.init).sorted { $0.id.uuidString < $1.id.uuidString }
        state.subscriptionsDeleted = await self.subscriptions.deleted()
        let feeds = await articleFeeds.all()
        state.articleFeeds = feeds.map(SyncedArticleFeed.init).sorted { $0.id.uuidString < $1.id.uuidString }
        state.articleFeedsDeleted = await articleFeeds.deleted()

        // Отметки. Своё виденное — и в них: подписки старых версий отметок не знали,
        // а запись, которую это устройство уже видело (или из которой сделало статью),
        // на другом не должна оказаться новой или прийти уведомлением. Только то, чего
        // в отметках ещё нет: даты не сдвигаются, и копия не переписывается зря.
        var marks = await self.marks.all()
        for subscription in subscriptions {
            var mark = marks[subscription.id.uuidString] ?? SubscriptionMarks()
            let missing = subscription.knownIDs.filter { mark.seen[$0] == nil }
            guard !missing.isEmpty else { continue }
            mark.see(missing, at: subscription.checkedAt ?? ProfileMerge.epoch)
            marks[subscription.id.uuidString] = mark
        }
        for feed in feeds {
            var mark = marks[feed.id.uuidString] ?? SubscriptionMarks()
            let missing = feed.knownIDs.filter { mark.notified[$0] == nil }
            guard !missing.isEmpty else { continue }
            mark.notify(missing, at: feed.checkedAt ?? ProfileMerge.epoch)
            marks[feed.id.uuidString] = mark
        }
        // Серии: свои известные главы — в виденное, как у разделов каталогов.
        let series = await seriesSubscriptions.all()
        for subscription in series {
            var mark = marks[subscription.id.uuidString] ?? SubscriptionMarks()
            let missing = subscription.knownChapters.filter { mark.seen[$0] == nil }
            guard !missing.isEmpty else { continue }
            mark.see(missing, at: subscription.checkedAt ?? ProfileMerge.epoch)
            marks[subscription.id.uuidString] = mark
        }
        state.marks = marks
        state.seriesSubscriptions = series.map(SyncedSeriesSubscription.init).sorted { $0.id.uuidString < $1.id.uuidString }
        state.seriesSubscriptionsDeleted = await seriesSubscriptions.deleted()
        state.ruleSubscriptions = await ruleSubscriptions.all().map(SyncedRuleSubscription.init)
            .sorted { $0.id.uuidString < $1.id.uuidString }
        state.ruleSubscriptionsDeleted = await ruleSubscriptions.deleted()
        state.chapterReads = await chapterReads.all().sorted { $0.id < $1.id }

        state.presets = await presets.presets().sorted { $0.id.uuidString < $1.id.uuidString }
        state.presetsDeleted = await presets.deleted()
        state.streamPlaces = await places.all().sorted { $0.key < $1.key }
        if FileManager.default.fileExists(atPath: digestURL.path) { state.digest = QuoteDigest.load(from: digestURL) }
        state.releaseAuthors = await releases.authors()
        state.releaseAuthorsDeleted = await releases.deletedAuthors()
        state.releaseMarks = await releases.marks()

        if full {
            state.wishlist = await library.wishlist()
            state.wishlistDeleted = await library.deletedWishlist()
            var words: [String: [VocabularyWord]] = [:]
            for record in await library.books() {
                let list = await library.annotations(for: record.id).words
                if !list.isEmpty { words[record.contentHash, default: []] += list }
            }
            state.words = words
        }
        return state
    }

    // MARK: - Применение

    /// Разложить слитый профиль по хранилищам: пишется только то, что изменилось
    /// против `local` (снимка, из которого слияние начиналось). Возвращает, что
    /// пришло нового.
    @discardableResult
    public func apply(_ merged: ProfileState, over local: ProfileState) async throws -> ProfileSummary {
        var summary = ProfileSummary()

        if merged.catalogs != local.catalogs || merged.catalogsDeleted != local.catalogsDeleted {
            let known = Set(local.catalogs.map(\.id))
            let kept = Set(merged.catalogs.map(\.id))
            // Каталог, слитый с таким же под другим id: пароль — к оставшемуся.
            var aliases: [UUID: UUID] = [:]
            let byKey = Dictionary(merged.catalogs.map { (ProfileMerge.catalogKey($0), $0.id) }, uniquingKeysWith: { a, _ in a })
            for catalog in local.catalogs where !kept.contains(catalog.id) {
                if let winner = byKey[ProfileMerge.catalogKey(catalog)] { aliases[catalog.id] = winner }
            }
            try await catalogs.replace(merged.catalogs, deleted: merged.catalogsDeleted, aliases: aliases)
            let added = merged.catalogs.filter { !known.contains($0.id) && !aliases.values.contains($0.id) }
            summary.catalogs = added.count
            for catalog in added where await catalogs.needsPassword(catalog) { summary.needPassword += 1 }
            summary.changed = true
        }

        if merged.ruleSources != local.ruleSources || merged.ruleSourcesDeleted != local.ruleSourcesDeleted {
            let known = Set(local.ruleSources.map(\.source.id))
            let info = RuleSourceStore.SyncInfo(
                modified: Dictionary(uniqueKeysWithValues: merged.ruleSources.map { ($0.source.id, $0.modifiedAt) }),
                deleted: merged.ruleSourcesDeleted
            )
            try await ruleSources.replace(merged.ruleSources.map(\.source), info: info)
            summary.ruleSources = merged.ruleSources.filter { !known.contains($0.source.id) }.count
            summary.changed = true
        }

        // Подписки и отметки — вместе: виденное на другом устройстве снимает «новое» здесь.
        let localSubscriptions = await subscriptions.all()
        let byID = Dictionary(localSubscriptions.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let subscriptionList = merged.subscriptions.map { synced -> FeedSubscription in
            let marks = merged.marks[synced.id.uuidString] ?? SubscriptionMarks()
            var subscription = byID[synced.id] ?? FeedSubscription(
                id: synced.id, catalogID: synced.catalogID, url: synced.url, title: synced.title,
                knownIDs: marks.seen.merging(marks.notified) { max($0, $1) }.sorted { ($0.value, $0.key) < ($1.value, $1.key) }.map(\.key),
                at: synced.modifiedAt
            )
            subscription.catalogID = synced.catalogID
            subscription.url = synced.url
            subscription.title = synced.title
            subscription.modifiedAt = synced.modifiedAt
            subscription.markSeen(Set(marks.seen.keys))
            return subscription
        }
        // Свои — на своих местах, пришедшие — в конце.
        let localOrder = Dictionary(localSubscriptions.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { a, _ in a })
        let list = subscriptionList.sorted { (localOrder[$0.id] ?? .max, $0.id.uuidString) < (localOrder[$1.id] ?? .max, $1.id.uuidString) }
        if list != localSubscriptions || merged.subscriptionsDeleted != local.subscriptionsDeleted {
            try await subscriptions.replace(list, deleted: merged.subscriptionsDeleted)
            summary.subscriptions = list.filter { byID[$0.id] == nil }.count
            summary.changed = true
        }
        // Колокольчики на сериях — так же: своё (известные главы, новое) остаётся своим.
        let localSeries = await seriesSubscriptions.all()
        let seriesByID = Dictionary(localSeries.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let seriesOrder = Dictionary(localSeries.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { a, _ in a })
        let seriesList = merged.seriesSubscriptions.map { synced -> RuleSeriesSubscription in
            let marks = merged.marks[synced.id.uuidString] ?? SubscriptionMarks()
            var subscription: RuleSeriesSubscription
            if let local = seriesByID[synced.id] {
                subscription = local
            } else {
                subscription = RuleSeriesSubscription(id: synced.id, sourceID: synced.sourceID, seriesURL: synced.seriesURL,
                                                      title: synced.title, cover: synced.cover, chapters: [], at: synced.modifiedAt)
                subscription.knownChapters = marks.seen.merging(marks.notified) { max($0, $1) }
                    .sorted { ($0.value, $0.key) < ($1.value, $1.key) }.map(\.key)
                subscription.checkedAt = nil
            }
            subscription.sourceID = synced.sourceID
            subscription.seriesURL = synced.seriesURL
            subscription.title = synced.title
            subscription.cover = synced.cover
            subscription.autoDownload = synced.autoDownload
            subscription.modifiedAt = synced.modifiedAt
            subscription.markSeen(Set(marks.seen.keys))
            return subscription
        }
        .sorted { (seriesOrder[$0.id] ?? .max, $0.id.uuidString) < (seriesOrder[$1.id] ?? .max, $1.id.uuidString) }
        if seriesList != localSeries || merged.seriesSubscriptionsDeleted != local.seriesSubscriptionsDeleted {
            try await seriesSubscriptions.replace(seriesList, deleted: merged.seriesSubscriptionsDeleted)
            summary.series = seriesList.filter { seriesByID[$0.id] == nil }.count
            summary.changed = true
        }

        if merged.ruleSubscriptions != local.ruleSubscriptions || merged.ruleSubscriptionsDeleted != local.ruleSubscriptionsDeleted {
            let localSets = await ruleSubscriptions.all()
            let setsByID = Dictionary(localSets.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            let setOrder = Dictionary(localSets.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { a, _ in a })
            let list = merged.ruleSubscriptions.map { $0.applied(to: setsByID[$0.id]) }
                .sorted { (setOrder[$0.id] ?? .max, $0.id.uuidString) < (setOrder[$1.id] ?? .max, $1.id.uuidString) }
            try await ruleSubscriptions.replace(list, deleted: merged.ruleSubscriptionsDeleted)
            summary.ruleSubscriptions = list.filter { setsByID[$0.id] == nil }.count
            summary.changed = true
        }

        if merged.chapterReads != local.chapterReads {
            let known = Dictionary(local.chapterReads.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            await chapterReads.replace(merged.chapterReads)
            summary.chapterReads = merged.chapterReads.filter { known[$0.id] != $0 }.count
            summary.changed = true
        }

        if merged.marks != local.marks {
            try await marks.replace(merged.marks)
            summary.changed = true
        }

        if merged.articleFeeds != local.articleFeeds || merged.articleFeedsDeleted != local.articleFeedsDeleted {
            let localFeeds = await articleFeeds.all()
            let feedsByID = Dictionary(localFeeds.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            let localOrder = Dictionary(localFeeds.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { a, _ in a })
            let list = merged.articleFeeds.map { $0.applied(to: feedsByID[$0.id]) }
                .sorted { (localOrder[$0.id] ?? .max, $0.id.uuidString) < (localOrder[$1.id] ?? .max, $1.id.uuidString) }
            try await articleFeeds.replace(list, deleted: merged.articleFeedsDeleted)
            summary.feeds = list.filter { feedsByID[$0.id] == nil }.count
            summary.changed = true
        }

        if merged.presets != local.presets || merged.presetsDeleted != local.presetsDeleted {
            let known = Set(local.presets.map(\.id))
            try await presets.replace(merged.presets, deleted: merged.presetsDeleted)
            summary.presets = merged.presets.filter { !known.contains($0.id) }.count
            summary.changed = true
        }

        if merged.streamPlaces != local.streamPlaces {
            let known = Dictionary(local.streamPlaces.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
            try await places.replace(merged.streamPlaces)
            summary.places = merged.streamPlaces.filter { known[$0.key] != $0 }.count
            summary.changed = true
        }

        if let digest = merged.digest, digest != local.digest {
            try QuoteDigest.save(digest, to: digestURL)
            summary.changed = true
        }

        if merged.releaseAuthors != local.releaseAuthors || merged.releaseAuthorsDeleted != local.releaseAuthorsDeleted {
            let known = Set(local.releaseAuthors.map(\.id))
            try await releases.replaceAuthors(merged.releaseAuthors, deleted: merged.releaseAuthorsDeleted)
            summary.releaseAuthors = merged.releaseAuthors.filter { !known.contains($0.id) }.count
            summary.changed = true
        }
        if merged.releaseMarks != local.releaseMarks {
            try await releases.replaceMarks(merged.releaseMarks)
            summary.changed = true
        }

        if let wishlist = merged.wishlist, let localWishlist = local.wishlist,
           Set(wishlist) != Set(localWishlist) || (merged.wishlistDeleted ?? [:]) != (local.wishlistDeleted ?? [:]) {
            let known = Set(localWishlist.map(\.id))
            try await library.replaceWishlist(wishlist, deleted: merged.wishlistDeleted ?? [:])
            summary.wishlist = wishlist.filter { !known.contains($0.id) }.count
            summary.changed = true
        }

        if let words = merged.words, words != local.words {
            let books = await library.books()
            for (hash, list) in words where list != local.words?[hash] {
                guard let record = books.first(where: { $0.contentHash == hash }) else {
                    summary.wordsWithoutBook += list.count
                    continue
                }
                let annotations = await library.annotations(for: record.id)
                let result = BookAnnotations.merged(annotations, BookAnnotations(words: list))
                guard result != annotations else { continue }
                let known = Set(annotations.words.map(\.id))
                // С уведомлением: слова уйдут и в синхронизацию книги.
                try await library.save(result, for: record.id)
                summary.words += result.words.filter { !known.contains($0.id) }.count
                summary.changed = true
            }
        }
        return summary
    }
}

/// Что пришло с другого устройства или из файла профиля.
public struct ProfileSummary: Sendable, Equatable {
    public var catalogs = 0
    /// Из новых каталогов — с логином, но без пароля на этом устройстве.
    public var needPassword = 0
    public var ruleSources = 0
    public var subscriptions = 0
    public var feeds = 0
    public var presets = 0
    public var ruleSubscriptions = 0
    public var series = 0
    /// Отметки прочитанных глав — новые и изменившиеся.
    public var chapterReads = 0
    /// Места в потоковых комиксах — новые и сдвинутые.
    public var places = 0
    public var wishlist = 0
    /// Выбор «следить / не следить» за авторами для новинок (ADR-116).
    public var releaseAuthors = 0
    public var words = 0
    /// Слова книг, которых на этой полке нет, — их некуда положить.
    public var wordsWithoutBook = 0
    /// Хоть что-то записано.
    public var changed = false

    public init() {}

    /// Строки сводки — «Каталоги OPDS: 2» и так далее; пустые разделы не показываются.
    public var lines: [String] {
        var lines: [String] = []
        if catalogs > 0 { lines.append(String(localized: "Каталоги OPDS: \(catalogs)")) }
        if needPassword > 0 { lines.append(String(localized: "Из них ждут пароля: \(needPassword)")) }
        if ruleSources > 0 { lines.append(String(localized: "Источники по правилам: \(ruleSources)")) }
        if subscriptions > 0 { lines.append(String(localized: "Подписки на разделы: \(subscriptions)")) }
        if feeds > 0 { lines.append(String(localized: "Ленты RSS: \(feeds)")) }
        if ruleSubscriptions > 0 { lines.append(String(localized: "Подписки на наборы правил: \(ruleSubscriptions)")) }
        if series > 0 { lines.append(String(localized: "Подписки на серии: \(series)")) }
        if presets > 0 { lines.append(String(localized: "Пресеты оформления: \(presets)")) }
        if chapterReads > 0 { lines.append(String(localized: "Отметки прочитанных глав: \(chapterReads)")) }
        if places > 0 { lines.append(String(localized: "Места в комиксах: \(places)")) }
        if wishlist > 0 { lines.append(String(localized: "«Хочу прочитать»: \(wishlist)")) }
        if releaseAuthors > 0 { lines.append(String(localized: "Авторы для новинок: \(releaseAuthors)")) }
        if words > 0 { lines.append(String(localized: "Слова в словарике: \(words)")) }
        if wordsWithoutBook > 0 { lines.append(String(localized: "Слов без книги на полке (пропущены): \(wordsWithoutBook)")) }
        return lines
    }
}

/// Файл профиля `.mbookprofile`: JSON того же `ProfileState`, что и копии
/// синхронизации, плюс «Хочу прочитать» и словарик.
public enum ProfileArchive {
    public static let fileExtension = "mbookprofile"
    public static let typeIdentifier = "com.maxchesnikov.mbook.profile"

    public static func isProfile(_ url: URL) -> Bool { url.pathExtension.lowercased() == fileExtension }

    /// Профиль из файла. Разделы необязательны, поэтому любой JSON-объект разобрался
    /// бы «пустым профилем» — профиль узнаётся по устройству, которое его выгрузило.
    public static func read(_ data: Data) throws -> ProfileState {
        let file: ProfileState
        do { file = try ProfileState.decode(data) } catch { throw ProfileError.unreadable }
        guard !file.deviceID.isEmpty else { throw ProfileError.unreadable }
        guard file.format <= ProfileState.currentFormat else { throw ProfileError.newerFormat }
        return file
    }

    /// Выгрузить профиль во временный файл «MBook — профиль 2026-10-10.mbookprofile».
    public static func export(_ stores: ProfileStores, device: SyncDevice, now: Date = Date()) async throws -> URL {
        var state = await stores.snapshot(device: device, full: true)
        state.exportedAt = now
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("profile-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let day = QuoteDigest.dayKey(now)
        let url = directory.appendingPathComponent(String(localized: "MBook — профиль \(day)") + ".\(fileExtension)")
        try state.encoded(pretty: true).write(to: url, options: .atomic)
        return url
    }

    /// Слить файл профиля со своим — тем же слиянием, что и синхронизация: ничего
    /// не затирается, удалённое здесь из файла не воскресает.
    public static func importFile(_ url: URL, into stores: ProfileStores, device: SyncDevice) async throws -> ProfileSummary {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        let file = try read(Data(contentsOf: url))
        let own = await stores.snapshot(device: device, full: true)
        let merged = ProfileMerge.merged([own, file], deviceID: device.id, deviceName: device.name)
        let summary = try await stores.apply(merged, over: own)
        if summary.changed { ProfileFiles.announce() }
        return summary
    }
}

public enum ProfileError: LocalizedError {
    case unreadable
    case newerFormat

    public var errorDescription: String? {
        switch self {
        case .unreadable: String(localized: "Это не файл профиля MBook или он повреждён.")
        case .newerFormat: String(localized: "Файл профиля из более новой версии MBook — обновите приложение.")
        }
    }
}
