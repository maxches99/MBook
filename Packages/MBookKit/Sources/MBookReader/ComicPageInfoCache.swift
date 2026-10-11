import Foundation
import MBookDomain

/// Маленький расходный кэш сведений о странице комикса (ADR-076), устроенный как кэш
/// кадров (ADR-071):
///
///     Caches/MBook/<имя>/v<версия>/<ключ книги>/<страница>.json
///
/// Ключ книги — хеш файла (`contentHash`, как у распознавания, ADR-062) или «pse-…» у
/// комикса из каталога. Разбор — в фоне, по одной странице за раз, одновременные просьбы
/// о странице сливаются; если системе почти нечего отдать, страница не разбирается и не
/// запоминается. В памяти — последние результаты, сброс по `MemoryPressure`.
public actor ComicPageInfoCache<Value: Codable & Sendable> {
    public nonisolated let root: URL
    private let compute: @Sendable (Data) -> Value?
    private let available: @Sendable () -> UInt64?
    private let minimumFreeMemory: UInt64
    private var memory: [String: Value] = [:]
    private var memoryOrder: [String] = []
    private let memoryLimit = 300
    private var inFlight: [String: Task<Value?, Never>] = [:]
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var pressureToken: MemoryPressure.Token?

    /// `compute` — разбор картинки страницы (вызывается вне актора, с пониженным приоритетом).
    public init(
        name: String, version: Int, root: URL? = nil, minimumFreeMemory: UInt64 = 120 << 20,
        available: @escaping @Sendable () -> UInt64? = ComicPanelCache.systemAvailable,
        compute: @escaping @Sendable (Data) -> Value?
    ) {
        let base = root ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MBook/\(name)", isDirectory: true)
        self.root = base.appendingPathComponent("v\(version)", isDirectory: true)
        self.compute = compute
        self.minimumFreeMemory = minimumFreeMemory
        self.available = available
    }

    /// Сведения о странице: из памяти, с диска или разбором картинки, которую даст `load`.
    /// nil — картинки нет или сейчас не хватает памяти (не запоминается, спросим снова).
    public func value(book: String, page: Int, load: @escaping @Sendable () async -> Data?) async -> Value? {
        observePressure()
        let key = "\(book)/\(page)"
        if let known = memory[key] { return known }
        if let running = inFlight[key] { return await running.value }
        if let stored = read(book: book, page: page) {
            remember(stored, for: key)
            return stored
        }
        let task = Task<Value?, Never> { await self.run(book: book, page: page, load: load) }
        inFlight[key] = task
        let result = await task.value
        inFlight[key] = nil
        if let result { remember(result, for: key) }
        return result
    }

    /// Уже известное — без разбора.
    public func cached(book: String, page: Int) -> Value? {
        let key = "\(book)/\(page)"
        if let known = memory[key] { return known }
        guard let stored = read(book: book, page: page) else { return nil }
        remember(stored, for: key)
        return stored
    }

    public func purgeMemory() {
        memory.removeAll()
        memoryOrder.removeAll()
    }

    public func clear() {
        purgeMemory()
        try? FileManager.default.removeItem(at: root)
    }

    private func run(book: String, page: Int, load: @Sendable () async -> Data?) async -> Value? {
        await acquire()
        defer { release() }
        if let free = available(), free < minimumFreeMemory { return nil }
        guard let data = await load() else { return nil }
        let compute = compute
        let result = await Task.detached(priority: .utility) { compute(data) }.value
        if let result { write(result, book: book, page: page) }
        return result
    }

    private func acquire() async {
        if !busy {
            busy = true
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    private func release() {
        if waiters.isEmpty {
            busy = false
        } else {
            waiters.removeFirst().resume()
        }
    }

    private func remember(_ value: Value, for key: String) {
        if memory.updateValue(value, forKey: key) == nil { memoryOrder.append(key) }
        while memoryOrder.count > memoryLimit {
            memory[memoryOrder.removeFirst()] = nil
        }
    }

    private func observePressure() {
        guard pressureToken == nil else { return }
        pressureToken = MemoryPressure.shared.observe { [weak self] _ in
            Task { await self?.purgeMemory() }
        }
    }

    public nonisolated func directory(book: String) -> URL {
        root.appendingPathComponent(ComicPanelCache.safe(book), isDirectory: true)
    }

    private nonisolated func file(book: String, page: Int) -> URL {
        directory(book: book).appendingPathComponent("\(page).json")
    }

    private func read(book: String, page: Int) -> Value? {
        guard let data = try? Data(contentsOf: file(book: book, page: page)) else { return nil }
        return try? JSONDecoder().decode(Value.self, from: data)
    }

    private func write(_ value: Value, book: String, page: Int) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        try? FileManager.default.createDirectory(at: directory(book: book), withIntermediateDirectories: true)
        try? data.write(to: file(book: book, page: page), options: .atomic)
    }
}

/// Общие кэши сведений о страницах комиксов.
public enum ComicCaches {
    /// Поля страниц для обрезки (ADR-076).
    public static let margins = ComicPageInfoCache<PageMargins>(name: "Margins", version: 1) { data in
        MarginDetector.detect(data: data)
    }
}
