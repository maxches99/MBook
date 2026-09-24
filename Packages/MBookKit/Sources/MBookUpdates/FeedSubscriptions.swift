import Foundation
import MBookOPDS

/// Подписка на раздел каталога: «Новинки», книги автора, выдача поиска.
/// Новое — записи, которых не было при прошлой проверке.
public struct FeedSubscription: Codable, Hashable, Identifiable, Sendable {
    public let id: UUID
    public let catalogID: UUID
    public var url: URL
    public var title: String
    /// Уже виденные записи — чтобы отличить новое. Храним последние 2000.
    public var knownIDs: [String]
    /// Новые, ещё не просмотренные.
    public var newEntries: [NewEntry]
    public var checkedAt: Date?

    public struct NewEntry: Codable, Hashable, Sendable {
        public let id: String
        public let title: String
    }

    public init(catalogID: UUID, url: URL, title: String, knownIDs: [String]) {
        id = UUID()
        self.catalogID = catalogID
        self.url = url
        self.title = title
        self.knownIDs = knownIDs
        newEntries = []
        checkedAt = Date()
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
}

public actor FeedSubscriptionStore {
    private let url: URL
    private var cache: [FeedSubscription]?

    public init(root: URL) {
        url = root.appendingPathComponent("subscriptions.json")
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

    public func remove(_ id: UUID) throws {
        try write(all().filter { $0.id != id })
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
