import CryptoKit
import Foundation
import MBookDomain
#if os(iOS)
import os
#endif

/// Найденные кадры страниц комиксов (ADR-071):
///
///     Caches/MBook/Panels/v1/<ключ книги>/<страница>.json
///
/// Ключ — хеш файла книги с полки или «pse-…» по шаблону адреса комикса из каталога:
/// та же книга, добавленная заново, не разбирается второй раз. Страница без кадров
/// тоже запоминается (`layout == nil`) — её не разбираем снова. Кэш расходный: стёрла
/// система — посчитается заново; смена алгоритма — новая папка версии.
///
/// Разбор — в фоне (utility), по одной странице за раз: уменьшенная до 600 точек
/// серая картинка — около полумегабайта, полная страница в память не раскодируется.
/// Если системе почти нечего отдать (iOS, меньше `minimumFreeMemory`), страница не
/// разбирается и показывается целиком. В памяти — только последние результаты;
/// при предупреждении о памяти и уходе в фон они сбрасываются.
public actor ComicPanelCache {
    public static let shared = ComicPanelCache()
    static let formatVersion = 1

    public nonisolated let root: URL
    private let options: PanelDetector.Options
    private let available: @Sendable () -> UInt64?
    private let minimumFreeMemory: UInt64
    private var memory: [String: PagePanels] = [:]
    private var memoryOrder: [String] = []
    private let memoryLimit = 200
    private var inFlight: [String: Task<PagePanels?, Never>] = [:]
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var pressureToken: MemoryPressure.Token?

    public init(
        root: URL? = nil, options: PanelDetector.Options = PanelDetector.Options(),
        minimumFreeMemory: UInt64 = 120 << 20,
        available: @escaping @Sendable () -> UInt64? = ComicPanelCache.systemAvailable
    ) {
        self.root = (root ?? Self.defaultRoot()).appendingPathComponent("v\(Self.formatVersion)", isDirectory: true)
        self.options = options
        self.minimumFreeMemory = minimumFreeMemory
        self.available = available
    }

    public static func defaultRoot() -> URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("MBook/Panels")
    }

    /// Ключ комикса из каталога: по папке его страниц (она уже — хеш шаблона адреса).
    public static func streamKey(_ directory: URL) -> String {
        "pse-" + directory.lastPathComponent
    }

    /// Кадры страницы: из памяти, с диска или разбором картинки, которую даст `load`.
    /// nil — картинки нет или сейчас не хватает памяти (в кэш не пишется, спросим снова).
    public func panels(book: String, page: Int, load: @escaping @Sendable () async -> Data?) async -> PagePanels? {
        observePressure()
        let key = "\(book)/\(page)"
        if let known = memory[key] { return known }
        if let running = inFlight[key] { return await running.value }
        if let stored = read(book: book, page: page) {
            remember(stored, for: key)
            return stored
        }
        let task = Task<PagePanels?, Never> { await self.compute(book: book, page: page, load: load) }
        inFlight[key] = task
        let result = await task.value
        inFlight[key] = nil
        if let result { remember(result, for: key) }
        return result
    }

    /// Уже известные кадры — без разбора (для синхронного показа).
    public func cached(book: String, page: Int) -> PagePanels? {
        let key = "\(book)/\(page)"
        if let known = memory[key] { return known }
        guard let stored = read(book: book, page: page) else { return nil }
        remember(stored, for: key)
        return stored
    }

    /// Забыть всё, что в памяти (диск остаётся).
    public func purgeMemory() {
        memory.removeAll()
        memoryOrder.removeAll()
    }

    /// Стереть кэш целиком.
    public func clear() {
        purgeMemory()
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - Разбор

    private func compute(book: String, page: Int, load: @Sendable () async -> Data?) async -> PagePanels? {
        await acquire()
        defer { release() }
        if let free = available(), free < minimumFreeMemory { return nil }
        guard let data = await load() else { return nil }
        let options = options
        let result = await Task.detached(priority: .utility) { PanelDetector.detect(data: data, options: options) }.value
        if let result { write(result, book: book, page: page) }
        return result
    }

    /// Разбор — по одной странице: соседние ждут своей очереди.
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

    private func remember(_ panels: PagePanels, for key: String) {
        if memory.updateValue(panels, forKey: key) == nil { memoryOrder.append(key) }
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

    // MARK: - Диск

    public nonisolated func directory(book: String) -> URL {
        root.appendingPathComponent(Self.safe(book), isDirectory: true)
    }

    private nonisolated func file(book: String, page: Int) -> URL {
        directory(book: book).appendingPathComponent("\(page).json")
    }

    private func read(book: String, page: Int) -> PagePanels? {
        guard let data = try? Data(contentsOf: file(book: book, page: page)) else { return nil }
        return try? JSONDecoder().decode(PagePanels.self, from: data)
    }

    private func write(_ panels: PagePanels, book: String, page: Int) {
        guard let data = try? JSONEncoder().encode(panels) else { return }
        try? FileManager.default.createDirectory(at: directory(book: book), withIntermediateDirectories: true)
        try? data.write(to: file(book: book, page: page), options: .atomic)
    }

    /// Ключ — имя папки: лишнее из него не должно вывести за пределы кэша.
    static func safe(_ key: String) -> String {
        let cleaned = key.filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
        if !cleaned.isEmpty, cleaned.count == key.count, cleaned.count <= 128 { return cleaned }
        // Чужие знаки или слишком длинно — хеш от исходного, чтобы разные ключи не слились.
        let digest = SHA256.hash(data: Data(key.utf8))
        return "k" + digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    @Sendable
    public static func systemAvailable() -> UInt64? {
        #if os(iOS)
        // В симуляторе (и вне ограничений jetsam) функция отвечает нулём — это «не знаю»,
        // а не «памяти нет»: иначе в симуляторе не разбиралась бы ни одна страница.
        let free = os_proc_available_memory()
        return free > 0 ? UInt64(free) : nil
        #else
        return nil
        #endif
    }
}
