import Foundation

/// Источники по правилам, добавленные пользователем, — рядом со списком каталогов.
public actor RuleSourceStore {
    private let fileURL: URL
    private var cache: [RuleSource]?

    public init(root: URL) {
        fileURL = root.appendingPathComponent("rule-sources.json")
    }

    private static let registry = Registry()

    /// Одно хранилище на папку: список источников правят экран каталогов, импорт
    /// `.mbookrules` и подписка на набор правил (ADR-075) — у каждого своя копия
    /// списка в памяти разошлась бы с файлом.
    public static func shared(root: URL) -> RuleSourceStore {
        registry.store(for: root)
    }

    private final class Registry: @unchecked Sendable {
        private let lock = NSLock()
        private var stores: [String: RuleSourceStore] = [:]

        func store(for root: URL) -> RuleSourceStore {
            lock.withLock {
                let key = root.standardizedFileURL.path
                if let store = stores[key] { return store }
                let store = RuleSourceStore(root: root)
                stores[key] = store
                return store
            }
        }
    }

    public func source(id: String) -> RuleSource? {
        sources().first { $0.id == id }
    }

    public func sources() -> [RuleSource] {
        if let cache { return cache }
        let loaded = (try? Data(contentsOf: fileURL)).flatMap { try? JSONDecoder().decode([RuleSource].self, from: $0) } ?? []
        cache = loaded
        return loaded
    }

    /// Новый источник или замена прежнего с тем же `id`.
    public func save(_ source: RuleSource) throws {
        var list = sources()
        if let index = list.firstIndex(where: { $0.id == source.id }) {
            list[index] = source
        } else {
            list.append(source)
        }
        try write(list)
    }

    /// Несколько источников разом — импорт набора: один раз на диск.
    public func save(_ sources: [RuleSource]) throws {
        var list = self.sources()
        for source in sources {
            if let index = list.firstIndex(where: { $0.id == source.id }) {
                list[index] = source
            } else {
                list.append(source)
            }
        }
        try write(list)
    }

    public func delete(id: String) throws {
        try write(sources().filter { $0.id != id })
    }

    private func write(_ list: [RuleSource]) throws {
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Self.encode(list).write(to: fileURL, options: .atomic)
        cache = list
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
