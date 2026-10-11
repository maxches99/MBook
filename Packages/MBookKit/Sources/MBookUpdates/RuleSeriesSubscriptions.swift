import Foundation
import MBookDomain
import MBookOPDS

/// Подписка на серию из источника по правилам (ADR-075): колокольчик на странице
/// серии. Новое — главы, которых не было при прошлой проверке; сравниваются
/// канонические адреса глав.
public struct RuleSeriesSubscription: Codable, Hashable, Identifiable, Sendable {
    public let id: UUID
    /// `id` правил источника.
    public var sourceID: String
    public var seriesURL: URL
    public var title: String
    public var cover: URL?
    /// Уже виденные главы — канонические адреса. Храним последние 5000.
    public var knownChapters: [String]
    /// Новые, ещё не просмотренные.
    public var newChapters: [NewChapter]
    public var checkedAt: Date?
    public var lastError: String?
    /// Новые главы — сразу на полку, но только по Wi-Fi.
    public var autoDownload: Bool
    /// Подписались или сменили автоскачивание — для синхронизации профиля (ADR-074).
    /// Новое и виденное синхронизируются отметками `SubscriptionMarks`.
    public var modifiedAt: Date?

    public struct NewChapter: Codable, Hashable, Sendable {
        public let url: URL
        public let title: String
        /// Место главы в серии, с единицы, — номер выпуска на полке.
        public let number: Int
    }

    public init(
        id: UUID = UUID(), sourceID: String, seriesURL: URL, title: String, cover: URL? = nil, chapters: [RuleSourceChapter],
        at date: Date = Date()
    ) {
        self.id = id
        self.sourceID = sourceID
        self.seriesURL = seriesURL
        self.title = title
        self.cover = cover
        knownChapters = chapters.map { ChapterReadMarks.canonical($0.url) }
        newChapters = []
        checkedAt = date
        autoDownload = false
        modifiedAt = date
    }

    public var updatedAt: Date { modifiedAt ?? .distantPast }

    /// Свежий список глав → какие из них новые. Уже числящиеся новыми второй раз
    /// не добавляются. Пустой список (сайт не отдал главы) ничего не меняет, а
    /// список, где не узнаётся ни одна прежняя глава, — это сайт сменил адреса, а
    /// не вышли сразу все главы: такие главы просто запоминаются.
    public mutating func absorb(_ chapters: [RuleSourceChapter], at date: Date = Date()) -> [NewChapter] {
        checkedAt = date
        lastError = nil
        guard !chapters.isEmpty else { return [] }
        let canonical = chapters.map { ChapterReadMarks.canonical($0.url) }
        let known = Set(knownChapters)
        if !known.isEmpty, newChapters.isEmpty, !canonical.contains(where: known.contains) {
            knownChapters = Array(canonical.suffix(5000))
            return []
        }
        let pending = Set(newChapters.map { ChapterReadMarks.canonical($0.url) })
        var fresh: [NewChapter] = []
        for (index, chapter) in chapters.enumerated() where !known.contains(canonical[index]) && !pending.contains(canonical[index]) {
            fresh.append(NewChapter(url: chapter.url, title: chapter.title, number: index + 1))
        }
        newChapters += fresh
        return fresh
    }

    /// Серию открыли — новое стало виденным.
    public mutating func markSeen() {
        knownChapters = Array((knownChapters + newChapters.map { ChapterReadMarks.canonical($0.url) }).suffix(5000))
        newChapters = []
    }

    /// Виденное на другом устройстве — уже не новое и здесь (канонические адреса).
    public mutating func markSeen(_ chapters: Set<String>) {
        let seen = newChapters.map { ChapterReadMarks.canonical($0.url) }.filter(chapters.contains)
        guard !seen.isEmpty else { return }
        knownChapters = Array((knownChapters + seen).suffix(5000))
        newChapters.removeAll { chapters.contains(ChapterReadMarks.canonical($0.url)) }
    }
}

public actor RuleSeriesSubscriptionStore {
    private let url: URL
    private let deletedURL: URL
    private var cache: [RuleSeriesSubscription]?

    /// Файл подменили в обход хранилища (восстановление резервной копии, ADR-095):
    /// перечитать его при следующем обращении.
    public func dropCache() {
        cache = nil
    }

    public init(root: URL) {
        url = root.appendingPathComponent("rule-series-subscriptions.json")
        deletedURL = root.appendingPathComponent("rule-series-subscriptions-deleted.json")
    }

    public func all() -> [RuleSeriesSubscription] {
        if let cache { return cache }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let loaded = (try? Data(contentsOf: url)).flatMap { try? decoder.decode([RuleSeriesSubscription].self, from: $0) } ?? []
        cache = loaded
        return loaded
    }

    public func save(_ subscription: RuleSeriesSubscription) throws {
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

    /// Отписки: id → когда.
    public func deleted() -> [UUID: Date] {
        ProfileFiles.read([UUID: Date].self, from: deletedURL) ?? [:]
    }

    /// Итог слияния с другими устройствами.
    public func replace(_ list: [RuleSeriesSubscription], deleted: [UUID: Date]) throws {
        try write(list)
        try ProfileFiles.write(deleted, to: deletedURL)
    }

    private func write(_ list: [RuleSeriesSubscription]) throws {
        cache = list
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoder.encode(list).write(to: url, options: .atomic)
    }
}
