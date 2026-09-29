import Foundation

/// Связи и события на диске, файл на книгу:
///
///     Caches/relations/<книга>.json — { "версия|глава|отпечаток куска": {связи, события} }
///
/// Как и у конспектов, ключ — отпечаток ровно того текста, который читала
/// модель: правка книги или парсера — просто промах, а кусок, которого читатель
/// не дочитал, в кэше появиться не может. Записей не больше `maxEntries`:
/// самые старые вытесняются — файл остаётся в мегабайтах даже у «Войны и мира».
/// Кэш расходный: потерялся — посчитаем заново.
public actor RelationsCache {
    /// Сменились подсказки или формат — старые ответы не годятся.
    static let version = 1
    public static let defaultMaxEntries = 6000

    public nonisolated let fileURL: URL
    private let maxEntries: Int
    private var entries: [String: ExtractedChunk]?
    /// Порядок записи — для вытеснения.
    private var order: [String] = []
    private var isDirty = false

    private struct Stored: Codable {
        var order: [String]
        var entries: [String: ExtractedChunk]
    }

    public init(book: String, root: URL? = nil, maxEntries: Int = RelationsCache.defaultMaxEntries) {
        let base = root ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("relations", isDirectory: true)
        fileURL = base.appendingPathComponent("\(book.replacingOccurrences(of: "/", with: "_")).json")
        self.maxEntries = max(maxEntries, 1)
    }

    public static func key(spine: Int, text: String) -> String {
        "\(version)|\(spine)|\(RecapText.hash(text))"
    }

    public func chunk(_ key: String) -> ExtractedChunk? {
        load()[key]
    }

    /// В памяти; на диск — `flush()`: писать файл после каждого куска — квадрат.
    public func store(_ chunk: ExtractedChunk, for key: String) {
        var all = load()
        if all[key] == nil { order.append(key) } else { order.removeAll { $0 == key }; order.append(key) }
        all[key] = chunk
        while all.count > maxEntries, let oldest = order.first {
            order.removeFirst()
            all[oldest] = nil
        }
        entries = all
        isDirty = true
    }

    public func flush() {
        guard isDirty, let entries else { return }
        isDirty = false
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(Stored(order: order, entries: entries)).write(to: fileURL, options: .atomic)
        } catch {
            // Кэш расходный: не записался — посчитаем в следующий раз.
        }
    }

    /// Книгу уже разбирали — по ходу чтения стоит доразбирать главы.
    public var isStarted: Bool { !load().isEmpty }

    public var count: Int { load().count }

    public func clear() {
        entries = [:]
        order = []
        isDirty = false
        try? FileManager.default.removeItem(at: fileURL)
    }

    private func load() -> [String: ExtractedChunk] {
        if let entries { return entries }
        let stored = (try? Data(contentsOf: fileURL)).flatMap { try? JSONDecoder().decode(Stored.self, from: $0) }
        let loaded = stored?.entries ?? [:]
        order = (stored?.order ?? []).filter { loaded[$0] != nil }
        entries = loaded
        return loaded
    }
}
