import Foundation
import MBookDomain
import MBookLibrary

/// Подписка на ленту RSS/Atom поверх «Статей» (ADR-067). Не путать с `FeedSubscription`
/// — подпиской на раздел каталога OPDS.
public struct ArticleFeed: Codable, Hashable, Identifiable, Sendable {
    public enum Mode: String, Codable, CaseIterable, Sendable {
        /// Каждая статья ленты — отдельная книга.
        case perArticle
        /// Статьи ленты за неделю — главами одной книги-выпуска.
        case digest
    }

    /// Откуда брать полный текст.
    public enum FullText: String, Codable, CaseIterable, Sendable {
        /// Лента несёт достаточно текста — он; коротко (анонс) — страница по ссылке.
        case auto
        /// Только то, что в ленте.
        case feedOnly
        /// Всегда страница по ссылке (разбор — как у «Статей»).
        case page
    }

    public enum Retention: Codable, Hashable, Sendable {
        /// Оставлять N последних статей ленты.
        case keepLast(Int)
        /// Оставлять статьи не старше N дней.
        case keepDays(Int)

        public static let standard = Retention.keepLast(30)
    }

    public let id: UUID
    public var url: URL
    public var siteURL: URL?
    public var title: String
    public var language: String?
    public var mode: Mode
    public var fullText: FullText
    public var retention: Retention
    public var isPaused: Bool
    public var addedAt: Date
    /// Правка пользователя (название, режим, хранение, пауза) — для синхронизации
    /// профиля (ADR-074). Проверки ленты правкой не считаются.
    public var modifiedAt: Date?

    // Вежливая сеть: условные запросы и отсрочка после ошибок.
    public var etag: String?
    public var lastModified: String?
    public var checkedAt: Date?
    /// Раньше этого срока ленту не трогаем (`Retry-After`, откат после ошибок, обычный интервал).
    public var nextCheckAt: Date?
    public var failures: Int
    public var lastError: String?

    /// Записи, которые уже видели: не превращаются в статьи второй раз. Хранятся последние 600.
    public var knownIDs: [String]

    /// Режим «выпуск»: статьи, собранные за неделю, — файлы EPUB ждут выпуска.
    public var pending: [PendingArticle]
    public var lastDigestAt: Date?

    public struct PendingArticle: Codable, Hashable, Sendable {
        public var itemID: String
        public var title: String
        public var date: Date
        /// Имя файла в папке ожидающих статей этой ленты.
        public var fileName: String

        public init(itemID: String, title: String, date: Date, fileName: String) {
            self.itemID = itemID
            self.title = title
            self.date = date
            self.fileName = fileName
        }
    }

    public init(id: UUID = UUID(), url: URL, title: String, siteURL: URL? = nil, mode: Mode = .perArticle, at date: Date = Date()) {
        self.id = id
        self.url = url
        self.title = title
        self.siteURL = siteURL
        self.mode = mode
        fullText = .auto
        retention = .standard
        isPaused = false
        addedAt = date
        failures = 0
        knownIDs = []
        pending = []
        lastDigestAt = date
    }

    public var updatedAt: Date { modifiedAt ?? addedAt }

    public static let maxKnownIDs = 600
    /// В ожидании выпуска — не больше: лента, которая выдаёт по сто записей в день,
    /// не должна раздувать хранилище.
    public static let maxPending = 60

    public mutating func remember(_ ids: [String]) {
        var seen = Set(knownIDs)
        for id in ids where seen.insert(id).inserted { knownIDs.append(id) }
        if knownIDs.count > Self.maxKnownIDs { knownIDs.removeFirst(knownIDs.count - Self.maxKnownIDs) }
    }

    /// Успешная проверка: обычный интервал до следующей, ошибки забыты.
    public mutating func succeeded(at date: Date, interval: TimeInterval, etag: String?, lastModified: String?) {
        checkedAt = date
        failures = 0
        lastError = nil
        nextCheckAt = date.addingTimeInterval(interval)
        if let etag { self.etag = etag }
        if let lastModified { self.lastModified = lastModified }
    }

    /// Ошибка: следующая попытка через 1, 2, 4… часа, но не позже суток;
    /// `retryAfter` от сервера — не раньше него.
    public mutating func failed(_ message: String, at date: Date, retryAfter: TimeInterval? = nil) {
        checkedAt = date
        failures += 1
        lastError = message
        let backoff = min(pow(2, Double(min(failures - 1, 5))) * 3600, 24 * 3600)
        nextCheckAt = date.addingTimeInterval(max(backoff, retryAfter ?? 0))
    }

    public func isDue(at date: Date, force: Bool) -> Bool {
        guard !isPaused else { return false }
        if force { return true }
        return nextCheckAt.map { $0 <= date } ?? true
    }
}

// MARK: - Хранилище

public actor ArticleFeedStore {
    private let url: URL
    private let deletedURL: URL
    public let pendingRoot: URL
    private var cache: [ArticleFeed]?

    /// Файл подменили в обход хранилища (восстановление резервной копии, ADR-095):
    /// перечитать его при следующем обращении.
    public func dropCache() {
        cache = nil
    }

    public init(root: URL) {
        url = root.appendingPathComponent("article-feeds.json")
        deletedURL = root.appendingPathComponent("article-feeds-deleted.json")
        pendingRoot = root.appendingPathComponent("feeds", isDirectory: true)
    }

    public func all() -> [ArticleFeed] {
        if let cache { return cache }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let loaded = (try? Data(contentsOf: url)).flatMap { try? decoder.decode([ArticleFeed].self, from: $0) } ?? []
        cache = loaded
        return loaded
    }

    public func feed(id: UUID) -> ArticleFeed? { all().first { $0.id == id } }

    public func feed(for url: URL) -> ArticleFeed? { all().first { $0.url == url } }

    public func save(_ feed: ArticleFeed) throws {
        var list = all()
        if let index = list.firstIndex(where: { $0.id == feed.id }) { list[index] = feed } else { list.append(feed) }
        try write(list)
    }

    /// Убрать подписку и ждущие выпуска файлы. Книги, уже попавшие на полку, остаются.
    public func remove(_ id: UUID, at date: Date = Date()) throws {
        try write(all().filter { $0.id != id })
        try? FileManager.default.removeItem(at: pendingDirectory(id))
        var deleted = deleted()
        deleted[id] = date
        try ProfileFiles.write(deleted, to: deletedURL)
        ProfileFiles.announce()
    }

    /// Отписки: id → когда.
    public func deleted() -> [UUID: Date] {
        ProfileFiles.read([UUID: Date].self, from: deletedURL) ?? [:]
    }

    /// Итог слияния с другими устройствами: у лент, что есть и здесь, своё остаётся
    /// своим — когда проверяли, что уже видели, что ждёт выпуска; приходят только
    /// настройки. Ленты, которых больше нет, уносят и ждущие выпуска файлы.
    public func replace(_ list: [ArticleFeed], deleted: [UUID: Date]) throws {
        let kept = Set(list.map(\.id))
        for feed in all() where !kept.contains(feed.id) { try? FileManager.default.removeItem(at: pendingDirectory(feed.id)) }
        try write(list)
        try ProfileFiles.write(deleted, to: deletedURL)
    }

    public func pendingDirectory(_ id: UUID) -> URL {
        pendingRoot.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    private func write(_ list: [ArticleFeed]) throws {
        cache = list
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoder.encode(list).write(to: url, options: .atomic)
    }
}

// MARK: - Расписание выпуска

public enum DigestSchedule {
    /// Выпуск пора собирать: после последнего выбранного дня недели (с полуночи) он ещё
    /// не выходил. `weekday` — как в `Calendar` (1 — воскресенье … 7 — суббота).
    public static func isDue(lastDigestAt: Date?, now: Date, weekday: Int, calendar: Calendar = .current) -> Bool {
        guard let last = lastOccurrence(of: weekday, before: now, calendar: calendar) else { return false }
        guard let lastDigestAt else { return true }
        return lastDigestAt < last
    }

    /// Начало последнего такого дня недели, не позже `now`.
    public static func lastOccurrence(of weekday: Int, before now: Date, calendar: Calendar) -> Date? {
        let today = calendar.startOfDay(for: now)
        if calendar.component(.weekday, from: today) == weekday { return today }
        return calendar.nextDate(after: today, matching: DateComponents(hour: 0, minute: 0, weekday: weekday),
                                 matchingPolicy: .nextTime, direction: .backward)
    }

    /// «Лента — 27 сентября 2026»: день выпуска.
    public static func title(feed: String, date: Date, locale: Locale = .current) -> String {
        let day = date.formatted(Date.FormatStyle(date: .long, time: .omitted).locale(locale))
        return "\(feed) — \(day)"
    }
}

// MARK: - Чистка

/// Что удалить с полки: устаревшие статьи лент — по лимиту ленты, затем по общему
/// потолку размера. Своё (в процессе чтения, с цитатами и закладками, с оценкой, в коллекции)
/// не трогаем никогда.
public enum FeedRetention {
    /// Общий потолок размера статей из лент, байт.
    public static let defaultStorageCap = 400 << 20

    /// Записи, которых нельзя касаться.
    public static func isProtected(_ record: BookRecord, hasNotes: Bool, inCollection: Bool) -> Bool {
        if hasNotes || inCollection { return true }
        if record.rating != nil || record.review != nil || record.pairedBookID != nil || record.audiobookID != nil { return true }
        // Начатая и не законченная — читатель к ней вернётся.
        if record.progression >= 0.05, !record.isFinished { return true }
        return false
    }

    public static func plan(
        books: [BookRecord], feeds: [ArticleFeed], protected: Set<UUID>, now: Date, storageCap: Int = defaultStorageCap
    ) -> [UUID] {
        var removed: [UUID] = []
        var remaining: [BookRecord] = []
        let known = Dictionary(uniqueKeysWithValues: feeds.map { ($0.id, $0) })

        // 1. Лимит ленты. Считаем от новых к старым; свои книги не считаются и не удаляются.
        let grouped = Dictionary(grouping: books.filter { $0.feedID != nil }, by: { $0.feedID! })
        for (feedID, list) in grouped {
            let sorted = list.sorted { $0.addedAt > $1.addedAt }
            guard let retention = known[feedID]?.retention else {
                // Подписку удалили: статьи — просто книги, чистить их некому.
                continue
            }
            var kept = 0
            for record in sorted {
                if protected.contains(record.id) { continue }
                switch retention {
                case .keepLast(let count):
                    if kept >= max(count, 1) { removed.append(record.id) } else { kept += 1; remaining.append(record) }
                case .keepDays(let days):
                    if record.addedAt < now.addingTimeInterval(-Double(max(days, 1)) * 86400) { removed.append(record.id) } else { remaining.append(record) }
                }
            }
        }

        // 2. Потолок размера: сначала самые старые прочитанные, потом самые старые непрочитанные.
        var total = remaining.reduce(0) { $0 + $1.fileSize }
        if total > storageCap {
            let order = remaining.sorted {
                if $0.isFinished != $1.isFinished { return $0.isFinished }
                return $0.addedAt < $1.addedAt
            }
            for record in order where total > storageCap {
                removed.append(record.id)
                total -= record.fileSize
            }
        }
        return removed
    }
}
