import Foundation

/// Источники по правилам, добавленные пользователем, — рядом со списком каталогов.
public actor RuleSourceStore {
    private let fileURL: URL
    private var cache: [RuleSource]?

    public init(root: URL) {
        fileURL = root.appendingPathComponent("rule-sources.json")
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
