import Foundation
import MBookDomain

/// Распознанный текст и переводы страниц комиксов (ADR-091):
///
///     Caches/MBook/ComicText/v1/<ключ книги>/text-<язык>-<ltr|rtl>/<страница>.json
///     Caches/MBook/ComicText/v1/<ключ книги>/<язык>-<перевод>/<страница>.json
///
/// Ключ книги — хеш файла или «pse-…» у комикса из каталога, как у кадров (ADR-071).
/// Распознанное не зависит от языка перевода: сменили язык — страница не распознаётся
/// заново, переводятся только реплики. Пустая страница (реплик нет) тоже запоминается.
///
/// Распознавание — по одной странице за раз, в фоне; если системе почти нечего отдать
/// (iOS, меньше `minimumFreeMemory`), страница не распознаётся (nil, спросим снова).
/// В памяти — последние результаты, сброс по `MemoryPressure`.
public actor ComicTranslationCache {
    public static let shared = ComicTranslationCache()
    static let formatVersion = 1

    public typealias Translate = @Sendable (_ texts: [String], _ source: String?, _ target: String) async throws -> [String: String]

    public nonisolated let root: URL
    private let recognizer: any ComicTextRecognizer
    private let available: @Sendable () -> UInt64?
    private let minimumFreeMemory: UInt64
    private var texts: [String: ComicPageText] = [:]
    private var translations: [String: ComicPageTranslation] = [:]
    private var order: [String] = []
    private let memoryLimit: Int
    private var inFlight: [String: Task<ComicPageText?, Never>] = [:]
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var pressureToken: MemoryPressure.Token?

    public init(root: URL? = nil, recognizer: any ComicTextRecognizer = VisionComicRecognizer(),
                minimumFreeMemory: UInt64 = 150 << 20, memoryLimit: Int = 80,
                available: @escaping @Sendable () -> UInt64? = ComicPanelCache.systemAvailable) {
        self.root = (root ?? Self.defaultRoot()).appendingPathComponent("v\(Self.formatVersion)", isDirectory: true)
        self.recognizer = recognizer
        self.minimumFreeMemory = minimumFreeMemory
        self.memoryLimit = memoryLimit
        self.available = available
    }

    public static func defaultRoot() -> URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("MBook/ComicText")
    }

    // MARK: - Распознанное

    /// Реплики страницы: из памяти, с диска или распознаванием картинки, которую даст `load`.
    public func text(book: String, page: Int, source: String?, rightToLeft: Bool,
                     load: @escaping @Sendable () async -> Data?) async -> ComicPageText? {
        observePressure()
        let folder = textFolder(source: source, rightToLeft: rightToLeft)
        let key = "\(book)/\(folder)/\(page)"
        if let known = texts[key] { return known }
        if let running = inFlight[key] { return await running.value }
        if let stored: ComicPageText = read(book: book, folder: folder, page: page) {
            remember(text: stored, key)
            return stored
        }
        let recognizer = recognizer
        let task = Task<ComicPageText?, Never> {
            await self.acquire()
            defer { self.release() }
            if let free = self.available(), free < self.minimumFreeMemory { return nil }
            guard !Task.isCancelled, let data = await load() else { return nil }
            return await Task.detached(priority: .utility) {
                await ComicPageReader.read(data: data, source: source, rightToLeft: rightToLeft, recognizer: recognizer)
            }.value
        }
        inFlight[key] = task
        // Ушли со страницы — распознавание, которое ещё ждёт очереди, не начнётся.
        let result = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        inFlight[key] = nil
        if let result {
            remember(text: result, key)
            write(result, book: book, folder: folder, page: page)
        }
        return result
    }

    /// Уже распознанное — без распознавания (для показа сразу).
    public func cachedText(book: String, page: Int, source: String?, rightToLeft: Bool) -> ComicPageText? {
        let folder = textFolder(source: source, rightToLeft: rightToLeft)
        let key = "\(book)/\(folder)/\(page)"
        if let known = texts[key] { return known }
        guard let stored: ComicPageText = read(book: book, folder: folder, page: page) else { return nil }
        remember(text: stored, key)
        return stored
    }

    // MARK: - Перевод

    /// Перевод реплик страницы: из памяти, с диска или переводчиком. Переводятся только
    /// реплики, которых нет в сохранённом (переводчик вернул не всё — допросим в другой раз).
    public func translation(book: String, page: Int, text: ComicPageText, source: String?, target: String,
                            translate: Translate) async throws -> ComicPageTranslation {
        observePressure()
        let folder = pairFolder(source: source, target: target)
        let key = "\(book)/\(folder)/\(page)"
        var known = translations[key] ?? read(book: book, folder: folder, page: page)
            ?? ComicPageTranslation(source: source, target: target, texts: [:])
        let missing = text.blocks.filter { known.texts[$0.id] == nil }
        if !missing.isEmpty {
            let result = try await translate(Array(Set(missing.map(\.text))), source, target)
            for block in missing {
                if let translated = result[block.text]?.trimmingCharacters(in: .whitespacesAndNewlines), !translated.isEmpty {
                    known.texts[block.id] = translated
                }
            }
            write(known, book: book, folder: folder, page: page)
        }
        remember(translation: known, key)
        return known
    }

    public func cachedTranslation(book: String, page: Int, source: String?, target: String) -> ComicPageTranslation? {
        let folder = pairFolder(source: source, target: target)
        let key = "\(book)/\(folder)/\(page)"
        if let known = translations[key] { return known }
        guard let stored: ComicPageTranslation = read(book: book, folder: folder, page: page) else { return nil }
        remember(translation: stored, key)
        return stored
    }

    // MARK: - Память

    public func purgeMemory() {
        texts.removeAll()
        translations.removeAll()
        order.removeAll()
    }

    public func clear() {
        purgeMemory()
        try? FileManager.default.removeItem(at: root)
    }

    /// Сколько записей в памяти — для тестов.
    public var memoryCount: Int { texts.count + translations.count }

    private func remember(text: ComicPageText, _ key: String) {
        if texts.updateValue(text, forKey: key) == nil { order.append("t|" + key) }
        trim()
    }

    private func remember(translation: ComicPageTranslation, _ key: String) {
        if translations.updateValue(translation, forKey: key) == nil { order.append("p|" + key) }
        trim()
    }

    private func trim() {
        while order.count > memoryLimit {
            let oldest = order.removeFirst()
            let key = String(oldest.dropFirst(2))
            if oldest.hasPrefix("t|") { texts[key] = nil } else { translations[key] = nil }
        }
    }

    private func observePressure() {
        guard pressureToken == nil else { return }
        pressureToken = MemoryPressure.shared.observe { [weak self] _ in
            Task { await self?.purgeMemory() }
        }
    }

    /// Распознавание — по одной странице: соседние ждут своей очереди.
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

    // MARK: - Диск

    nonisolated func textFolder(source: String?, rightToLeft: Bool) -> String {
        "text-\(ComicTranslationLanguages.key(source))-\(rightToLeft ? "rtl" : "ltr")"
    }

    nonisolated func pairFolder(source: String?, target: String) -> String {
        "\(ComicTranslationLanguages.key(source))-\(ComicTranslationLanguages.key(target))"
    }

    public nonisolated func directory(book: String) -> URL {
        root.appendingPathComponent(ComicPanelCache.safe(book), isDirectory: true)
    }

    private nonisolated func file(book: String, folder: String, page: Int) -> URL {
        directory(book: book).appendingPathComponent(folder, isDirectory: true).appendingPathComponent("\(page).json")
    }

    private func read<T: Decodable>(book: String, folder: String, page: Int) -> T? {
        guard let data = try? Data(contentsOf: file(book: book, folder: folder, page: page)) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    private func write<T: Encodable>(_ value: T, book: String, folder: String, page: Int) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        let url = file(book: book, folder: folder, page: page)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }
}
