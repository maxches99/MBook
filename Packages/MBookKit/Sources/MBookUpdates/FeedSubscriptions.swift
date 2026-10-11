import Foundation
import MBookDomain
import MBookOPDS

/// Подписка на раздел каталога: «Новинки», книги автора, выдача поиска.
/// Новое — записи, которых не было при прошлой проверке.
public struct FeedSubscription: Codable, Hashable, Identifiable, Sendable {
    public let id: UUID
    public var catalogID: UUID
    public var url: URL
    public var title: String
    /// Уже виденные записи — чтобы отличить новое. Храним последние 2000.
    public var knownIDs: [String]
    /// Новые, ещё не просмотренные.
    public var newEntries: [NewEntry]
    public var checkedAt: Date?
    /// Подписались или переименовали — для синхронизации профиля (ADR-074). Новое и
    /// виденное синхронизируются отдельно — отметками `SubscriptionMarks`.
    public var modifiedAt: Date?

    public struct NewEntry: Codable, Hashable, Sendable {
        public let id: String
        public let title: String
    }

    public init(id: UUID = UUID(), catalogID: UUID, url: URL, title: String, knownIDs: [String], at date: Date = Date()) {
        self.id = id
        self.catalogID = catalogID
        self.url = url
        self.title = title
        self.knownIDs = knownIDs
        newEntries = []
        checkedAt = date
        modifiedAt = date
    }

    /// Свежий фид → что в нём нового. Записи, которые уже числятся новыми,
    /// второй раз не добавляются.
    public mutating func absorb(_ entries: [OPDSEntry], at date: Date = Date()) -> [NewEntry] {
        let known = Set(knownIDs).union(newEntries.map(\.id))
        let fresh = entries.filter { !known.contains($0.id) }.map { NewEntry(id: $0.id, title: $0.title) }
        newEntries += fresh
        checkedAt = date
        return fresh
    }

    /// Раздел открыли — новое стало виденным.
    public mutating func markSeen() {
        knownIDs = Array((knownIDs + newEntries.map(\.id)).suffix(2000))
        newEntries = []
    }

    /// Виденное на другом устройстве — уже не новое и здесь.
    public mutating func markSeen(_ ids: Set<String>) {
        let seen = newEntries.filter { ids.contains($0.id) }
        guard !seen.isEmpty else { return }
        knownIDs = Array((knownIDs + seen.map(\.id)).suffix(2000))
        newEntries.removeAll { ids.contains($0.id) }
    }

    public var updatedAt: Date { modifiedAt ?? .distantPast }
}

public actor FeedSubscriptionStore {
    private let url: URL
    private let deletedURL: URL
    private var cache: [FeedSubscription]?

    /// Файл подменили в обход хранилища (восстановление резервной копии, ADR-095):
    /// перечитать его при следующем обращении.
    public func dropCache() {
        cache = nil
    }

    public init(root: URL) {
        url = root.appendingPathComponent("subscriptions.json")
        deletedURL = root.appendingPathComponent("subscriptions-deleted.json")
    }

    public func all() -> [FeedSubscription] {
        if let cache { return cache }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let loaded = (try? Data(contentsOf: url)).flatMap { try? decoder.decode([FeedSubscription].self, from: $0) } ?? []
        cache = loaded
        return loaded
    }

    public func subscription(for feed: URL) -> FeedSubscription? {
        all().first { $0.url == feed }
    }

    public func save(_ subscription: FeedSubscription) throws {
        var list = all()
        if let index = list.firstIndex(where: { $0.id == subscription.id }) {
            list[index] = subscription
        } else {
            list.append(subscription)
        }
        try write(list)
    }

    public func remove(_ id: UUID, at date: Date = Date()) throws {
        try write(all().filter { $0.id != id })
        var deleted = deleted()
        deleted[id] = date
        try ProfileFiles.write(deleted, to: deletedURL)
        ProfileFiles.announce()
    }

    /// Отписки: id → когда. Иначе подписка вернулась бы с другого устройства.
    public func deleted() -> [UUID: Date] {
        ProfileFiles.read([UUID: Date].self, from: deletedURL) ?? [:]
    }

    /// Итог слияния с другими устройствами.
    public func replace(_ list: [FeedSubscription], deleted: [UUID: Date]) throws {
        try write(list)
        try ProfileFiles.write(deleted, to: deletedURL)
    }

    private func write(_ list: [FeedSubscription]) throws {
        cache = list
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoder.encode(list).write(to: url, options: .atomic)
    }
}

/// Отметки подписки, общие для всех устройств (ADR-074): о каких записях уже
/// уведомили и какие уже видели — с датой, чтобы хранить только последние.
/// Ключ — id подписки на раздел каталога или ленты RSS/Atom.
public struct SubscriptionMarks: Codable, Hashable, Sendable {
    /// О записи уже уведомили (на любом устройстве) — второй раз не уведомлять.
    public var notified: [String: Date] = [:]
    /// Запись уже видели — на других устройствах она тоже не «новая».
    public var seen: [String: Date] = [:]

    public static let limit = 2000

    public init(notified: [String: Date] = [:], seen: [String: Date] = [:]) {
        self.notified = notified
        self.seen = seen
    }

    public var isEmpty: Bool { notified.isEmpty && seen.isEmpty }

    /// Объединение по максимуму дат, потом — последние `limit`: коммутативно и идемпотентно.
    public static func merged(_ a: SubscriptionMarks, _ b: SubscriptionMarks) -> SubscriptionMarks {
        SubscriptionMarks(notified: union(a.notified, b.notified), seen: union(a.seen, b.seen))
    }

    static func union(_ a: [String: Date], _ b: [String: Date]) -> [String: Date] {
        var result = a
        for (id, date) in b { result[id] = max(date, result[id] ?? date) }
        return trimmed(result)
    }

    static func trimmed(_ map: [String: Date]) -> [String: Date] {
        guard map.count > limit else { return map }
        let kept = map.sorted { ($0.value, $0.key) > ($1.value, $1.key) }.prefix(limit)
        return Dictionary(uniqueKeysWithValues: kept.map { ($0.key, $0.value) })
    }

    /// Запомнить записи, о которых уведомили.
    public mutating func notify(_ ids: [String], at date: Date) {
        for id in ids { notified[id] = max(date, notified[id] ?? date) }
        notified = Self.trimmed(notified)
    }

    public mutating func see(_ ids: [String], at date: Date) {
        for id in ids { seen[id] = max(date, seen[id] ?? date) }
        seen = Self.trimmed(seen)
    }
}

/// Отметки всех подписок этого устройства — `subscription-marks.json`.
public actor SubscriptionMarksStore {
    private let url: URL
    private var cache: [String: SubscriptionMarks]?

    /// Файл подменили в обход хранилища (восстановление резервной копии, ADR-095):
    /// перечитать его при следующем обращении.
    public func dropCache() {
        cache = nil
    }

    public init(root: URL) {
        url = root.appendingPathComponent("subscription-marks.json")
    }

    public func all() -> [String: SubscriptionMarks] {
        if let cache { return cache }
        let loaded = ProfileFiles.read([String: SubscriptionMarks].self, from: url) ?? [:]
        cache = loaded
        return loaded
    }

    public func marks(_ id: UUID) -> SubscriptionMarks { all()[id.uuidString] ?? SubscriptionMarks() }

    /// Из записей `ids` — те, о которых ещё никто не уведомлял; они же запоминаются.
    public func unannounced(_ ids: [String], subscription id: UUID, at date: Date = Date()) -> [String] {
        var marks = marks(id)
        let fresh = ids.filter { marks.notified[$0] == nil }
        guard !fresh.isEmpty else { return [] }
        marks.notify(fresh, at: date)
        update(id, marks)
        return fresh
    }

    public func see(_ ids: [String], subscription id: UUID, at date: Date = Date()) {
        guard !ids.isEmpty else { return }
        var marks = marks(id)
        marks.see(ids, at: date)
        update(id, marks)
    }

    /// Подписку убрали — её отметки больше не нужны.
    public func remove(_ id: UUID) {
        var map = all()
        guard map.removeValue(forKey: id.uuidString) != nil else { return }
        try? ProfileFiles.write(map, to: url)
        cache = map
    }

    /// Итог слияния с другими устройствами.
    public func replace(_ map: [String: SubscriptionMarks]) throws {
        try ProfileFiles.write(map, to: url)
        cache = map
    }

    private func update(_ id: UUID, _ marks: SubscriptionMarks) {
        var map = all()
        map[id.uuidString] = marks
        try? ProfileFiles.write(map, to: url)
        cache = map
        ProfileFiles.announce()
    }
}
