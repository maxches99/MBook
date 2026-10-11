import Foundation
import MBookDomain

/// Источники по правилам, добавленные пользователем, — рядом со списком каталогов.
/// Рядом — даты правок и метки удаления для синхронизации профиля (ADR-074): сами
/// правила остаются ровно тем JSON, что вписал пользователь.
public actor RuleSourceStore {
    private let fileURL: URL
    private let syncURL: URL
    private var cache: [RuleSource]?
    /// Когда файл читали: экземпляров хранилища несколько (экран каталогов, синхронизация),
    /// и чужая запись должна быть видна, а не прятаться за кэшем.
    private var cacheDate: Date?

    /// Даты правок и удалений по id источника.
    public struct SyncInfo: Codable, Hashable, Sendable {
        public var modified: [String: Date] = [:]
        public var deleted: [String: Date] = [:]

        public init(modified: [String: Date] = [:], deleted: [String: Date] = [:]) {
            self.modified = modified
            self.deleted = deleted
        }
    }

    public init(root: URL) {
        fileURL = root.appendingPathComponent("rule-sources.json")
        syncURL = root.appendingPathComponent("rule-sources-sync.json")
    }

    public func sources() -> [RuleSource] {
        let date = modificationDate()
        if let cache, date == cacheDate { return cache }
        let loaded = (try? Data(contentsOf: fileURL)).flatMap { try? JSONDecoder().decode([RuleSource].self, from: $0) } ?? []
        cache = loaded
        cacheDate = date
        return loaded
    }

    public func syncInfo() -> SyncInfo {
        ProfileFiles.read(SyncInfo.self, from: syncURL) ?? SyncInfo()
    }

    /// Новый источник или замена прежнего с тем же `id`.
    public func save(_ source: RuleSource, at date: Date = Date()) throws {
        var list = sources()
        if let index = list.firstIndex(where: { $0.id == source.id }) {
            list[index] = source
        } else {
            list.append(source)
        }
        try write(list)
        var info = syncInfo()
        info.modified[source.id] = date
        try ProfileFiles.write(info, to: syncURL)
        ProfileFiles.announce()
    }

    public func delete(id: String, at date: Date = Date()) throws {
        try write(sources().filter { $0.id != id })
        var info = syncInfo()
        info.modified[id] = nil
        info.deleted[id] = date
        try ProfileFiles.write(info, to: syncURL)
        ProfileFiles.announce()
    }

    /// Итог слияния с другими устройствами.
    public func replace(_ list: [RuleSource], info: SyncInfo) throws {
        try write(list)
        try ProfileFiles.write(info, to: syncURL)
    }

    private func write(_ list: [RuleSource]) throws {
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Self.encode(list).write(to: fileURL, options: .atomic)
        cache = list
        cacheDate = modificationDate()
    }

    /// Через FileManager, а не `resourceValues`: те кэшируются в самом URL.
    private func modificationDate() -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: fileURL.path))?[.modificationDate] as? Date
    }

    static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }
}

extension RuleSource {
    /// Правила текстом — для правки: как их сохранили, с отступами.
    public var prettyJSON: String {
        (try? RuleSourceStore.encode(self)).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }
}
