import Foundation
import MBookDomain
import MBookLibrary
import MBookOPDS
import MBookTypeset
import MBookUpdates

/// Всё «вокруг книг» одного устройства (ADR-074): каталоги OPDS, источники по
/// правилам, подписки и их отметки, пресеты оформления, места в потоковых
/// комиксах, история «Подборки дня». Каждое устройство пишет свою копию в
/// `_profile/<id устройства>.json` и читает чужие — как книги и коллекции (ADR-027).
///
/// Паролей здесь нет и быть не может: в `OPDSCatalog` их нет, они в Связке ключей.
/// Cookies, которые сайт источника выдал через Set-Cookie, живут только в памяти
/// клиента; в правилах — лишь те, что вписал сам пользователь.
///
/// Тот же формат — файл `.mbookprofile` (резервная копия без iCloud); в нём ещё
/// «Хочу прочитать» и словарик: в синхронизации они едут своими путями
/// (`_library` и копии книг), а в файле без них профиль был бы неполным.
public struct ProfileState: Codable, Hashable, Sendable {
    public static let currentFormat = 1

    public var format = ProfileState.currentFormat
    public var deviceID: String
    public var deviceName: String
    /// Когда файл профиля выгрузили; у копий синхронизации — нет.
    public var exportedAt: Date?

    /// Без `lastUsedAt` — это своё у каждого устройства.
    public var catalogs: [OPDSCatalog] = []
    public var catalogsDeleted: [UUID: Date] = [:]
    public var ruleSources: [SyncedRuleSource] = []
    public var ruleSourcesDeleted: [String: Date] = [:]
    public var subscriptions: [SyncedSubscription] = []
    public var subscriptionsDeleted: [UUID: Date] = [:]
    public var articleFeeds: [SyncedArticleFeed] = []
    public var articleFeedsDeleted: [UUID: Date] = [:]
    /// Подписки на наборы правил и колокольчики на сериях источников по правилам (ADR-075).
    public var ruleSubscriptions: [SyncedRuleSubscription] = []
    public var ruleSubscriptionsDeleted: [UUID: Date] = [:]
    public var seriesSubscriptions: [SyncedSeriesSubscription] = []
    public var seriesSubscriptionsDeleted: [UUID: Date] = [:]
    /// Отметки подписок (уведомили, видели) — по id подписки: разделы каталогов,
    /// ленты и серии.
    public var marks: [String: SubscriptionMarks] = [:]
    /// Прочитанные главы потоковых комиксов (ADR-075).
    public var chapterReads: [ChapterReadMark] = []
    public var presets: [ReaderPreset] = []
    public var presetsDeleted: [UUID: Date] = [:]
    public var streamPlaces: [StreamPlace] = []
    public var digest: QuoteDigest.History?
    /// Новинки (ADR-116): явный выбор «следить / не следить» за авторами с метками
    /// удаления и отметки находок — что скрыли и о чём уже уведомили.
    public var releaseAuthors: [FollowedAuthor] = []
    public var releaseAuthorsDeleted: [String: Date] = [:]
    public var releaseMarks = ReleaseMarks()

    // Только в файле профиля.
    public var wishlist: [WishlistItem]?
    public var wishlistDeleted: [UUID: Date]?
    /// Словарик: хеш книги → её слова с расписанием повторений.
    public var words: [String: [VocabularyWord]]?

    public init(deviceID: String, deviceName: String) {
        self.deviceID = deviceID
        self.deviceName = deviceName
    }

    private enum CodingKeys: String, CodingKey {
        case format, deviceID, deviceName, exportedAt
        case catalogs, catalogsDeleted, ruleSources, ruleSourcesDeleted, subscriptions, subscriptionsDeleted
        case articleFeeds, articleFeedsDeleted, marks, presets, presetsDeleted, streamPlaces, digest
        case ruleSubscriptions, ruleSubscriptionsDeleted, seriesSubscriptions, seriesSubscriptionsDeleted, chapterReads
        case wishlist, wishlistDeleted, words
        case releaseAuthors, releaseAuthorsDeleted, releaseMarks
    }

    // Копия другой версии приложения читается без ошибок: нет раздела — пусто.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        format = try c.decodeIfPresent(Int.self, forKey: .format) ?? 1
        deviceID = try c.decodeIfPresent(String.self, forKey: .deviceID) ?? ""
        deviceName = try c.decodeIfPresent(String.self, forKey: .deviceName) ?? ""
        exportedAt = try c.decodeIfPresent(Date.self, forKey: .exportedAt)
        catalogs = try c.decodeIfPresent([OPDSCatalog].self, forKey: .catalogs) ?? []
        catalogsDeleted = try c.decodeIfPresent([UUID: Date].self, forKey: .catalogsDeleted) ?? [:]
        ruleSources = try c.decodeIfPresent([SyncedRuleSource].self, forKey: .ruleSources) ?? []
        ruleSourcesDeleted = try c.decodeIfPresent([String: Date].self, forKey: .ruleSourcesDeleted) ?? [:]
        subscriptions = try c.decodeIfPresent([SyncedSubscription].self, forKey: .subscriptions) ?? []
        subscriptionsDeleted = try c.decodeIfPresent([UUID: Date].self, forKey: .subscriptionsDeleted) ?? [:]
        articleFeeds = try c.decodeIfPresent([SyncedArticleFeed].self, forKey: .articleFeeds) ?? []
        articleFeedsDeleted = try c.decodeIfPresent([UUID: Date].self, forKey: .articleFeedsDeleted) ?? [:]
        marks = try c.decodeIfPresent([String: SubscriptionMarks].self, forKey: .marks) ?? [:]
        ruleSubscriptions = try c.decodeIfPresent([SyncedRuleSubscription].self, forKey: .ruleSubscriptions) ?? []
        ruleSubscriptionsDeleted = try c.decodeIfPresent([UUID: Date].self, forKey: .ruleSubscriptionsDeleted) ?? [:]
        seriesSubscriptions = try c.decodeIfPresent([SyncedSeriesSubscription].self, forKey: .seriesSubscriptions) ?? []
        seriesSubscriptionsDeleted = try c.decodeIfPresent([UUID: Date].self, forKey: .seriesSubscriptionsDeleted) ?? [:]
        chapterReads = try c.decodeIfPresent([ChapterReadMark].self, forKey: .chapterReads) ?? []
        presets = try c.decodeIfPresent([ReaderPreset].self, forKey: .presets) ?? []
        presetsDeleted = try c.decodeIfPresent([UUID: Date].self, forKey: .presetsDeleted) ?? [:]
        streamPlaces = try c.decodeIfPresent([StreamPlace].self, forKey: .streamPlaces) ?? []
        digest = try c.decodeIfPresent(QuoteDigest.History.self, forKey: .digest)
        releaseAuthors = try c.decodeIfPresent([FollowedAuthor].self, forKey: .releaseAuthors) ?? []
        releaseAuthorsDeleted = try c.decodeIfPresent([String: Date].self, forKey: .releaseAuthorsDeleted) ?? [:]
        releaseMarks = try c.decodeIfPresent(ReleaseMarks.self, forKey: .releaseMarks) ?? ReleaseMarks()
        wishlist = try c.decodeIfPresent([WishlistItem].self, forKey: .wishlist)
        wishlistDeleted = try c.decodeIfPresent([UUID: Date].self, forKey: .wishlistDeleted)
        words = try c.decodeIfPresent([String: [VocabularyWord]].self, forKey: .words)
    }

    public static func decode(_ data: Data) throws -> ProfileState {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(ProfileState.self, from: data)
    }

    public func encoded(pretty: Bool = false) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = pretty ? [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes] : [.sortedKeys]
        return try encoder.encode(self)
    }
}

/// Источник по правилам в синхронизации: правила целиком и дата правки.
public struct SyncedRuleSource: Codable, Hashable, Sendable {
    public var source: RuleSource
    public var modifiedAt: Date

    public init(source: RuleSource, modifiedAt: Date) {
        self.source = source
        self.modifiedAt = modifiedAt
    }
}

/// Подписка на раздел каталога — без своего у устройства: новое и виденное едут
/// отметками (`ProfileState.marks`).
public struct SyncedSubscription: Codable, Hashable, Sendable {
    public var id: UUID
    public var catalogID: UUID
    public var url: URL
    public var title: String
    public var modifiedAt: Date

    public init(id: UUID, catalogID: UUID, url: URL, title: String, modifiedAt: Date) {
        self.id = id
        self.catalogID = catalogID
        self.url = url
        self.title = title
        self.modifiedAt = modifiedAt
    }

    public init(_ subscription: FeedSubscription) {
        self.init(id: subscription.id, catalogID: subscription.catalogID, url: subscription.url, title: subscription.title,
                  modifiedAt: subscription.modifiedAt ?? ProfileMerge.epoch)
    }
}

/// Лента RSS/Atom — только настройки. Когда проверяли, что уже видели, что ждёт
/// выпуска, — своё у каждого устройства.
public struct SyncedArticleFeed: Codable, Hashable, Sendable {
    public var id: UUID
    public var url: URL
    public var siteURL: URL?
    public var title: String
    public var language: String?
    public var mode: ArticleFeed.Mode
    public var fullText: ArticleFeed.FullText
    public var retention: ArticleFeed.Retention
    public var isPaused: Bool
    public var addedAt: Date
    public var modifiedAt: Date

    public init(_ feed: ArticleFeed) {
        id = feed.id
        url = feed.url
        siteURL = feed.siteURL
        title = feed.title
        language = feed.language
        mode = feed.mode
        fullText = feed.fullText
        retention = feed.retention
        isPaused = feed.isPaused
        addedAt = feed.addedAt
        modifiedAt = feed.updatedAt
    }

    /// Настройки — поверх своей ленты; нет своей — новая, ещё ни разу не проверенная.
    public func applied(to local: ArticleFeed?) -> ArticleFeed {
        var feed = local ?? ArticleFeed(id: id, url: url, title: title, siteURL: siteURL, mode: mode, at: addedAt)
        feed.url = url
        feed.siteURL = siteURL ?? feed.siteURL
        feed.title = title
        feed.language = language ?? feed.language
        feed.mode = mode
        feed.fullText = fullText
        feed.retention = retention
        feed.isPaused = isPaused
        feed.addedAt = addedAt
        feed.modifiedAt = modifiedAt
        return feed
    }
}

/// Подписка на набор правил: адрес, название и что из набора взято (`origins`) —
/// без того, что своё у устройства (когда проверяли, ETag, ошибка). Взятое из набора
/// синхронизируется вместе с правилами: иначе другое устройство приняло бы правленый
/// источник за свой собственный, а удалённый — вернуло бы из набора.
public struct SyncedRuleSubscription: Codable, Hashable, Sendable {
    public var id: UUID
    public var url: URL
    public var title: String
    public var origins: [String: RuleSubscription.Origin]
    public var modifiedAt: Date

    public init(_ subscription: RuleSubscription) {
        id = subscription.id
        url = subscription.url
        title = subscription.title
        origins = subscription.origins
        modifiedAt = subscription.modifiedAt ?? ProfileMerge.epoch
    }

    public func applied(to local: RuleSubscription?) -> RuleSubscription {
        var subscription = local ?? RuleSubscription(id: id, url: url, title: title, at: modifiedAt)
        subscription.url = url
        subscription.title = title
        subscription.origins = origins
        subscription.modifiedAt = modifiedAt
        if local == nil { subscription.checkedAt = nil }
        return subscription
    }
}

/// Колокольчик на серии источника по правилам — без своего у устройства: новые
/// главы и виденное едут отметками (`ProfileState.marks`).
public struct SyncedSeriesSubscription: Codable, Hashable, Sendable {
    public var id: UUID
    public var sourceID: String
    public var seriesURL: URL
    public var title: String
    public var cover: URL?
    public var autoDownload: Bool
    public var modifiedAt: Date

    public init(_ subscription: RuleSeriesSubscription) {
        id = subscription.id
        sourceID = subscription.sourceID
        seriesURL = subscription.seriesURL
        title = subscription.title
        cover = subscription.cover
        autoDownload = subscription.autoDownload
        modifiedAt = subscription.modifiedAt ?? ProfileMerge.epoch
    }
}

// MARK: - Слияние

/// Слияние копий профиля. Каждый список — объединение по id, при совпадении
/// побеждает свежая правка (`modifiedAt`), при равных датах — копия, чей JSON
/// больше по байтам: так результат не зависит от порядка копий. Удаление — метка
/// `deleted[id] = дата`; удалённое позже последней правки не воскресает.
/// Коммутативно, ассоциативно и идемпотентно.
public enum ProfileMerge {
    /// Дата правки для записей старых версий, у которых её нет: любая правка и
    /// любое удаление новее.
    public static let epoch = Date(timeIntervalSince1970: 0)

    public static func merged(_ states: [ProfileState], deviceID: String, deviceName: String) -> ProfileState {
        var result = ProfileState(deviceID: deviceID, deviceName: deviceName)

        // Каталоги: один и тот же адрес с тем же логином, добавленный на двух
        // устройствах до синхронизации, — один каталог (с меньшим id).
        let catalogs = lww(states.map(\.catalogs), deleted: states.map(\.catalogsDeleted), id: \.id, updatedAt: \.updatedAt)
        let (catalogList, catalogAliases) = collapse(catalogs.items, id: \.id, key: catalogKey)
        result.catalogs = catalogList
        result.catalogsDeleted = catalogs.deleted

        let rules = lww(states.map(\.ruleSources), deleted: states.map(\.ruleSourcesDeleted), id: \.source.id, updatedAt: \.modifiedAt)
        result.ruleSources = rules.items
        result.ruleSourcesDeleted = rules.deleted

        // Подписки: каталог — уже после слияния каталогов; дубликаты — по каталогу и адресу.
        let subscriptions = lww(states.map(\.subscriptions), deleted: states.map(\.subscriptionsDeleted), id: \.id, updatedAt: \.modifiedAt)
        let remapped = subscriptions.items.map { item -> SyncedSubscription in
            var item = item
            item.catalogID = catalogAliases[item.catalogID] ?? item.catalogID
            return item
        }
        let (subscriptionList, subscriptionAliases) = collapse(remapped, id: \.id) { "\($0.catalogID.uuidString)|\(StreamPlace.canonical($0.url))" }
        result.subscriptions = subscriptionList
        result.subscriptionsDeleted = subscriptions.deleted

        let feeds = lww(states.map(\.articleFeeds), deleted: states.map(\.articleFeedsDeleted), id: \.id, updatedAt: \.modifiedAt)
        let (feedList, feedAliases) = collapse(feeds.items, id: \.id) { StreamPlace.canonical($0.url) }
        result.articleFeeds = feedList
        result.articleFeedsDeleted = feeds.deleted

        // Наборы правил: адрес и название — у свежей правки, взятое из набора — по
        // всем копиям (`RuleSubscription.mergedOrigins`); дубликаты — по адресу.
        let ruleSubscriptions = lww(states.map(\.ruleSubscriptions), deleted: states.map(\.ruleSubscriptionsDeleted),
                                    id: \.id, updatedAt: \.modifiedAt)
        let originCopies = Dictionary(grouping: states.flatMap(\.ruleSubscriptions), by: \.id)
        let withOrigins = ruleSubscriptions.items.map { winner -> SyncedRuleSubscription in
            var item = winner
            item.origins = (originCopies[winner.id] ?? []).map(\.origins).reduce(winner.origins, RuleSubscription.mergedOrigins)
            return item
        }
        (result.ruleSubscriptions, _) = collapse(withOrigins, id: \.id) { StreamPlace.canonical($0.url) }
        result.ruleSubscriptionsDeleted = ruleSubscriptions.deleted

        let series = lww(states.map(\.seriesSubscriptions), deleted: states.map(\.seriesSubscriptionsDeleted),
                         id: \.id, updatedAt: \.modifiedAt)
        let (seriesList, seriesAliases) = collapse(series.items, id: \.id) { "\($0.sourceID)|\(StreamPlace.canonical($0.seriesURL))" }
        result.seriesSubscriptions = seriesList
        result.seriesSubscriptionsDeleted = series.deleted

        // Отметки: по максимуму дат; отметки слитой подписки — к оставшейся. Отметки
        // отписанных не храним.
        let aliases = Dictionary(uniqueKeysWithValues: (subscriptionAliases.map { ($0.key.uuidString, $0.value.uuidString) }
            + feedAliases.map { ($0.key.uuidString, $0.value.uuidString) }
            + seriesAliases.map { ($0.key.uuidString, $0.value.uuidString) }))
        let alive = Set(subscriptionList.map(\.id.uuidString) + feedList.map(\.id.uuidString) + seriesList.map(\.id.uuidString))
        var marks: [String: SubscriptionMarks] = [:]
        for state in states {
            for (key, value) in state.marks {
                let target = aliases[key] ?? key
                guard alive.contains(target) else { continue }
                marks[target] = marks[target].map { SubscriptionMarks.merged($0, value) } ?? SubscriptionMarks.merged(value, value)
            }
        }
        result.marks = marks

        let presets = lww(states.map(\.presets), deleted: states.map(\.presetsDeleted), id: \.id, updatedAt: \.modifiedAt)
        result.presets = presets.items
        result.presetsDeleted = presets.deleted

        // Места в потоках: позднее место побеждает, меток удаления нет.
        let places = lww(states.map(\.streamPlaces), deleted: [], id: \.key, updatedAt: \.updatedAt)
        result.streamPlaces = places.items

        // Прочитанные главы — слиянием из ADR-075: по каждой отметке поздняя правка.
        result.chapterReads = states.map(\.chapterReads).reduce([], ChapterReadMarks.merge)

        let digests = states.compactMap(\.digest)
        result.digest = digests.isEmpty ? nil : digests.dropFirst().reduce(digests[0]) { QuoteDigest.History.merged($0, $1) }

        // Новинки (ADR-116): выбор об авторах — свежая правка с метками удаления, как
        // остальные списки; отметки находок — объединение по максимуму дат.
        let releaseAuthors = lww(states.map(\.releaseAuthors), deleted: states.map(\.releaseAuthorsDeleted),
                                 id: \.id, updatedAt: \.modifiedAt)
        result.releaseAuthors = releaseAuthors.items
        result.releaseAuthorsDeleted = releaseAuthors.deleted
        result.releaseMarks = states.map(\.releaseMarks).reduce(ReleaseMarks(), ReleaseMarks.merged)

        let wishlists = states.compactMap(\.wishlist)
        if !wishlists.isEmpty || states.contains(where: { $0.wishlistDeleted != nil }) {
            let wishlist = lww(states.map { $0.wishlist ?? [] }, deleted: states.map { $0.wishlistDeleted ?? [:] }, id: \.id, updatedAt: \.updatedAt)
            result.wishlist = wishlist.items
            result.wishlistDeleted = wishlist.deleted
        }

        let vocabularies = states.compactMap(\.words)
        if !vocabularies.isEmpty {
            var words: [String: [VocabularyWord]] = [:]
            for hash in Set(vocabularies.flatMap(\.keys)) {
                let merged = vocabularies.compactMap { $0[hash] }.map { BookAnnotations(words: $0) }.reduce(BookAnnotations(), BookAnnotations.merged)
                words[hash] = merged.words
            }
            result.words = words
        }
        return result
    }

    /// Ключ одинакового каталога: адрес и логин.
    public static func catalogKey(_ catalog: OPDSCatalog) -> String {
        "\(StreamPlace.canonical(catalog.url))|\(catalog.username ?? "")"
    }

    /// Объединение по id: свежая правка, при равной дате — больший JSON; метки
    /// удаления — самые поздние; удалённое позже правки — прочь. Порядок — по id.
    static func lww<Item: Encodable, ID: Hashable>(
        _ lists: [[Item]], deleted: [[ID: Date]], id: (Item) -> ID, updatedAt: (Item) -> Date
    ) -> (items: [Item], deleted: [ID: Date]) {
        var tombstones: [ID: Date] = [:]
        for list in deleted { for (key, date) in list { tombstones[key] = max(date, tombstones[key] ?? date) } }
        var byID: [ID: (item: Item, bytes: [UInt8])] = [:]
        for list in lists {
            for item in list {
                let bytes = canonicalBytes(item)
                if let current = byID[id(item)] {
                    let (x, y) = (updatedAt(current.item), updatedAt(item))
                    guard y > x || (y == x && current.bytes.lexicographicallyPrecedes(bytes)) else { continue }
                }
                byID[id(item)] = (item, bytes)
            }
        }
        let alive = byID.filter { key, value in tombstones[key].map { $0 < updatedAt(value.item) } ?? true }
        let items = alive.sorted { "\($0.key)" < "\($1.key)" }.map(\.value.item)
        return (items, tombstones)
    }

    /// Одинаковые по `key` записи с разными id — одна, с меньшим id. Возвращает и
    /// какой id чем заменился.
    static func collapse<Item, ID: Hashable & CustomStringConvertible>(
        _ items: [Item], id: (Item) -> ID, key: (Item) -> String
    ) -> (items: [Item], aliases: [ID: ID]) {
        var winners: [String: Item] = [:]
        for item in items {
            let k = key(item)
            if let current = winners[k], id(current).description <= id(item).description { continue }
            winners[k] = item
        }
        var aliases: [ID: ID] = [:]
        for item in items {
            let winner = id(winners[key(item)]!)
            if winner != id(item) { aliases[id(item)] = winner }
        }
        let kept = Set(winners.values.map { id($0) })
        return (items.filter { kept.contains(id($0)) }, aliases)
    }

    static func canonicalBytes<T: Encodable>(_ value: T) -> [UInt8] {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(value)).map { Array($0) } ?? []
    }
}
