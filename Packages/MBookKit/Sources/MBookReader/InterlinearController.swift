import Foundation
import MBookTypeset
import Observation

// MARK: - Чтение по методу Франка (ADR-050)

/// Перевод под абзацем для одной книги: включён ли, на какой язык, куда вставлять
/// и как выглядит. Хранится на книгу: для книги на родном языке он не нужен.
public struct InterlinearSettings: Codable, Hashable, Sendable {
    public var isEnabled: Bool
    /// Язык перевода — код BCP 47 («ru», «en», «pt-BR»).
    public var targetLanguage: String
    public var granularity: TranslationGranularity
    public var appearance: InterlinearAppearance

    public init(
        isEnabled: Bool = false,
        targetLanguage: String = InterlinearSettings.readerLanguage,
        granularity: TranslationGranularity = .paragraph,
        appearance: InterlinearAppearance = .quiet
    ) {
        self.isEnabled = isEnabled
        self.targetLanguage = targetLanguage
        self.granularity = granularity
        self.appearance = appearance
    }

    public var layout: InterlinearLayout {
        InterlinearLayout(targetLanguage: targetLanguage, granularity: granularity, appearance: appearance)
    }

    /// Язык читателя — первый язык системы.
    public static var readerLanguage: String {
        Locale.preferredLanguages.first.map { Locale(identifier: $0).language.languageCode?.identifier ?? $0 } ?? "ru"
    }

    /// Совпадают ли языки без учёта региона: «en-GB» и «en» — один язык.
    public static func sameLanguage(_ a: String?, _ b: String?) -> Bool {
        guard let a, let b else { return false }
        func base(_ code: String) -> String {
            (Locale(identifier: code).language.languageCode?.identifier ?? code).lowercased()
        }
        return base(a) == base(b)
    }

    // MARK: Хранение

    private static let lastKey = "interlinear.defaults"

    private static func key(for book: UUID) -> String { "interlinear.book.\(book.uuidString)" }

    /// Настройки книги; у новой — последние выбранные язык, место и вид, но выключено.
    public static func load(book: UUID, defaults: UserDefaults = .standard) -> InterlinearSettings {
        let decoder = JSONDecoder()
        if let data = defaults.data(forKey: key(for: book)),
           let saved = try? decoder.decode(InterlinearSettings.self, from: data) {
            return saved
        }
        var fresh = defaults.data(forKey: lastKey).flatMap { try? decoder.decode(InterlinearSettings.self, from: $0) }
            ?? InterlinearSettings()
        fresh.isEnabled = false
        return fresh
    }

    public func save(book: UUID, defaults: UserDefaults = .standard) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        defaults.set(data, forKey: Self.key(for: book))
        defaults.set(data, forKey: Self.lastKey)
    }
}

/// Кэш переводов на диске: книга → пара языков и место вставки → глава.
/// Лежит в Caches: перевод можно получить заново, система вправе его стереть.
///
///     Caches/interlinear/<книга>/<исходный>-<перевод>-<место>/<глава>.json
public struct InterlinearCache: Sendable {
    public struct Entry: Codable, Equatable, Sendable {
        /// Исходный кусок → перевод.
        public var units: [String: String] = [:]
        /// Куски, перевод которых читатель скрыл.
        public var hidden: [String] = []

        public init(units: [String: String] = [:], hidden: [String] = []) {
            self.units = units
            self.hidden = hidden
        }
    }

    public struct Key: Hashable, Sendable {
        public let book: String
        public let source: String?
        public let target: String
        public let granularity: TranslationGranularity

        public init(book: String, source: String?, target: String, granularity: TranslationGranularity) {
            self.book = book
            self.source = source
            self.target = target
            self.granularity = granularity
        }

        var directoryName: String {
            let safe = { (code: String) in code.filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" } }
            return "\(safe(source ?? "auto"))-\(safe(target))-\(granularity.rawValue)"
        }
    }

    public let root: URL

    public init(root: URL? = nil) {
        self.root = root ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("interlinear", isDirectory: true)
    }

    private func file(for key: Key, spineIndex: Int) -> URL {
        root.appendingPathComponent(key.book, isDirectory: true)
            .appendingPathComponent(key.directoryName, isDirectory: true)
            .appendingPathComponent("\(spineIndex).json")
    }

    public func load(_ key: Key, spineIndex: Int) -> Entry? {
        guard let data = try? Data(contentsOf: file(for: key, spineIndex: spineIndex)) else { return nil }
        return try? JSONDecoder().decode(Entry.self, from: data)
    }

    public func save(_ entry: Entry, for key: Key, spineIndex: Int) {
        let url = file(for: key, spineIndex: spineIndex)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(entry).write(to: url, options: .atomic)
    }

    public func removeAll(book: String) {
        try? FileManager.default.removeItem(at: root.appendingPathComponent(book, isDirectory: true))
    }
}

public enum InterlinearError: LocalizedError, Equatable {
    /// Системного перевода нет (iOS до 18, macOS до 15) или его сессия не запущена.
    case unavailable

    public var errorDescription: String? {
        switch self {
        case .unavailable: String(localized: "Системный перевод недоступен на этом устройстве.")
        }
    }
}

/// Очередь работ для системного переводчика. Сессию `TranslationSession` даёт
/// только SwiftUI (`translationTask`), поэтому переводит вид-хост читалки:
/// он забирает работы отсюда, а контроллер ждёт ответа, не зная про сессию.
@MainActor
@Observable
public final class InterlinearBroker {
    public struct Pair: Hashable, Sendable {
        public let source: String?
        public let target: String
    }

    public final class Job {
        public let texts: [String]
        public let pair: Pair
        fileprivate var continuation: CheckedContinuation<[String: String], Error>?

        fileprivate init(texts: [String], pair: Pair, continuation: CheckedContinuation<[String: String], Error>) {
            self.texts = texts
            self.pair = pair
            self.continuation = continuation
        }
    }

    /// Пара языков последней работы — по ней хост настраивает сессию.
    public private(set) var pair: Pair?
    /// Растёт с каждой новой работой: хост перезапускает сессию, если она стоит.
    public private(set) var demand = 0
    /// Попросили скачать языки заранее — системный запрос на загрузку.
    public private(set) var wantsPreparation = false
    /// Хост сейчас переводит: перезапускать сессию не нужно, работу он заберёт сам.
    public var isDraining = false
    private var queue: [Job] = []
    private var hosts = 0

    public init() {}

    /// Есть ли вид, который переводит.
    public var isAttached: Bool { hosts > 0 }

    public func translate(_ texts: [String], from source: String?, to target: String) async throws -> [String: String] {
        guard isAttached else { throw InterlinearError.unavailable }
        guard !texts.isEmpty else { return [:] }
        let pair = Pair(source: source, target: target)
        return try await withCheckedThrowingContinuation { continuation in
            queue.append(Job(texts: texts, pair: pair, continuation: continuation))
            self.pair = pair
            demand += 1
        }
    }

    /// Скачать языки пары: система сама спросит читателя.
    public func prepare(from source: String?, to target: String) {
        pair = Pair(source: source, target: target)
        wantsPreparation = true
        demand += 1
    }

    // MARK: Для хоста

    public func attach() { hosts += 1 }

    /// Хост ушёл: ждущим работам отвечать некому.
    public func detach() {
        hosts = max(hosts - 1, 0)
        guard hosts == 0 else { return }
        let pending = queue
        queue.removeAll()
        for job in pending { fail(job, InterlinearError.unavailable) }
    }

    public func takeJob(for pair: Pair) -> Job? {
        guard let index = queue.firstIndex(where: { $0.pair == pair }) else { return nil }
        return queue.remove(at: index)
    }

    /// Хост закончил разбирать работы своей пары. Если в очереди остались работы
    /// другой пары (перевод под абзацами и подсказки над словами — на разные
    /// языки), сессию перенастраивают под неё, а не оставляют ждать вечно.
    public func drainFinished() {
        guard let next = queue.first else { return }
        pair = next.pair
        demand += 1
    }

    public func takePreparation() -> Bool {
        defer { wantsPreparation = false }
        return wantsPreparation
    }

    public func finish(_ job: Job, with result: [String: String]) {
        job.continuation?.resume(returning: result)
        job.continuation = nil
    }

    public func fail(_ job: Job, _ error: Error) {
        job.continuation?.resume(throwing: error)
        job.continuation = nil
    }
}

/// Перевод под абзацем в открытой книге: по главам, в фоне, с кэшем на диске.
/// Глава сначала верстается оригиналом, по готовности перевода — перевёрстывается;
/// место чтения — смещение в оригинале, вставки его не двигают (ADR-050).
@MainActor
@Observable
public final class InterlinearController {
    public enum Status: Equatable {
        case off
        /// Книга уже на языке перевода.
        case sameLanguage
        case translating(done: Int, total: Int)
        case ready
        case failed(String)
    }

    /// Функция перевода: по умолчанию — системный переводчик через `broker`,
    /// в тестах — подставная.
    public typealias Translate = @MainActor (_ texts: [String], _ source: String?, _ target: String) async throws -> [String: String]

    public private(set) var settings: InterlinearSettings
    /// Что с переводом текущей главы.
    public private(set) var status: Status = .off
    public let broker: InterlinearBroker
    /// Язык книги; nil — система определит по тексту.
    public let sourceLanguage: String?

    /// Режим есть только там, где есть системный перевод с сессией (iOS 18, macOS 15).
    public static var isSupported: Bool {
        #if canImport(Translation)
        if #available(iOS 18.0, macOS 15.0, *) { return true }
        #endif
        return false
    }

    /// Первая порция — небольшая: начало главы переводится быстро и сразу
    /// встаёт на страницу, остальное — порциями побольше.
    static let firstBatch = 12
    static let batch = 40

    private let bookID: UUID
    private let bookKey: String
    private let service: TypesetService
    private let cache: InterlinearCache
    private let defaults: UserDefaults
    private var translate: Translate
    /// Главы, переведённые целиком в этом макете.
    private var complete: Set<Int> = []
    private var entries: [Int: InterlinearCache.Entry] = [:]
    private var progress: [Int: (done: Int, total: Int)] = [:]
    private var failure: String?
    /// Очередь глав на перевод и её единственный исполнитель.
    private var queue: [Int] = []
    private var worker: Task<Void, Never>?
    private var currentSpine = 0

    /// Перевод главы поменялся — пересобрать её, если она на экране.
    var onChapterUpdated: ((Int) async -> Void)?
    /// Сменился макет (включили, выключили, другой язык или вид) — пересобрать всё.
    var onLayoutChanged: (() async -> Void)?

    public init(
        bookID: UUID,
        bookKey: String,
        sourceLanguage: String?,
        service: TypesetService,
        cache: InterlinearCache = InterlinearCache(),
        defaults: UserDefaults = .standard,
        broker: InterlinearBroker? = nil,
        translate: Translate? = nil
    ) {
        self.bookID = bookID
        self.bookKey = bookKey
        self.sourceLanguage = sourceLanguage
        self.service = service
        self.cache = cache
        self.defaults = defaults
        let broker = broker ?? InterlinearBroker()
        self.broker = broker
        settings = InterlinearSettings.load(book: bookID, defaults: defaults)
        translateIsInjected = translate != nil
        self.translate = translate ?? { texts, source, target in
            try await broker.translate(texts, from: source, to: target)
        }
    }

    /// Режим действует: включён, поддержан, и язык книги не совпадает с языком перевода.
    public var isActive: Bool {
        settings.isEnabled && (Self.isSupported || translateIsInjected)
            && !InterlinearSettings.sameLanguage(sourceLanguage, settings.targetLanguage)
    }

    /// Подставная функция перевода (тесты) не зависит от системы.
    private var translateIsInjected = false

    /// Для тестов: переводить своей функцией и считать режим поддержанным.
    func useTranslator(_ translate: @escaping Translate) {
        self.translate = translate
        translateIsInjected = true
    }

    private var cacheKey: InterlinearCache.Key {
        InterlinearCache.Key(book: bookKey, source: sourceLanguage, target: settings.targetLanguage,
                             granularity: settings.granularity)
    }

    // MARK: - Настройки

    /// Новые настройки: сохраняются для книги, макет пересобирается.
    public func update(_ new: InterlinearSettings) async {
        guard new != settings else { return }
        settings = new
        settings.save(book: bookID, defaults: defaults)
        await applyLayout(spine: currentSpine)
        await onLayoutChanged?()
        chapterShown(currentSpine)
    }

    /// Перед первой главой: макет и уже переведённое с диска, чтобы книга сразу
    /// открылась с переводом, без перевёрстки на глазах.
    func prepare(spine: Int) async {
        currentSpine = spine
        await applyLayout(spine: spine)
    }

    private func applyLayout(spine: Int) async {
        queue.removeAll()
        complete.removeAll()
        entries.removeAll()
        progress.removeAll()
        failure = nil
        guard isActive else {
            await service.update(interlinear: nil)
            refreshStatus()
            return
        }
        await service.update(interlinear: settings.layout)
        // Что уже переведено для этой главы — сразу в вёрстку.
        if let entry = cache.load(cacheKey, spineIndex: spine), !entry.units.isEmpty {
            entries[spine] = entry
            await service.setTranslations(entry.units, hidden: Set(entry.hidden), forChapter: spine)
        }
        refreshStatus()
    }

    // MARK: - Перевод по главам

    /// Читатель на главе `spine`: перевести её, затем следующую — чтобы переход
    /// через границу главы не ждал переводчика. Главы переводятся по одной,
    /// свежий запрос — в начало очереди.
    func chapterShown(_ spine: Int) {
        currentSpine = spine
        refreshStatus()
        guard isActive else { return }
        queue.removeAll { $0 == spine || $0 == spine + 1 }
        queue.insert(contentsOf: [spine, spine + 1], at: 0)
        guard worker == nil else { return }
        worker = Task { [weak self] in
            while let self, let next = self.queue.first {
                self.queue.removeFirst()
                await self.ensure(next)
            }
            self?.worker = nil
        }
    }

    /// Нужна ли ещё глава: читатель на ней или прямо перед ней.
    private func isWanted(_ spine: Int) -> Bool {
        spine == currentSpine || spine == currentSpine + 1
    }

    /// Перевести главу: с диска — что есть, остальное — у переводчика порциями.
    /// Читатель ушёл далеко — бросаем между порциями: переведённое уже на диске,
    /// при возвращении продолжим.
    func ensure(_ spine: Int) async {
        guard isActive, !complete.contains(spine) else { return }
        if spine == currentSpine { failure = nil }
        let key = cacheKey
        let settings = settings
        var entry = entries[spine] ?? cache.load(key, spineIndex: spine) ?? InterlinearCache.Entry()
        guard let units = try? await service.translationUnits(at: spine, granularity: settings.granularity),
              settings == self.settings else { return }
        var missing = units.filter { entry.units[$0] == nil }
        if entries[spine] == nil, !entry.units.isEmpty {
            entries[spine] = entry
            await publish(spine, entry)
        }
        var batchSize = Self.firstBatch
        while !missing.isEmpty {
            guard !Task.isCancelled, settings == self.settings, isWanted(spine) else { return }
            progress[spine] = (units.count - missing.count, units.count)
            refreshStatus()
            let batch = Array(missing.prefix(batchSize))
            missing.removeFirst(batch.count)
            let translated: [String: String]
            do {
                translated = try await translate(batch, sourceLanguage, settings.targetLanguage)
            } catch {
                guard settings == self.settings else { return }
                progress[spine] = nil
                if spine == currentSpine {
                    failure = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                }
                refreshStatus()
                return
            }
            guard settings == self.settings else { return }
            for (source, target) in translated where !target.isEmpty { entry.units[source] = target }
            cache.save(entry, for: key, spineIndex: spine)
            entries[spine] = entry
            // На страницу — первая порция (начало главы) и вся глава в конце:
            // перевёрстка на каждую порцию дёргала бы текст под глазами.
            if batchSize == Self.firstBatch || missing.isEmpty { await publish(spine, entry) }
            batchSize = Self.batch
        }
        complete.insert(spine)
        progress[spine] = nil
        refreshStatus()
    }

    private func publish(_ spine: Int, _ entry: InterlinearCache.Entry) async {
        await service.setTranslations(entry.units, hidden: Set(entry.hidden), forChapter: spine)
        if spine == currentSpine { await onChapterUpdated?(spine) }
    }

    // MARK: - Скрыть и показать

    /// Скрыть перевод куска или показать скрытый.
    public func toggleHidden(_ source: String, spine: Int) async {
        guard isActive, var entry = entries[spine] ?? cache.load(cacheKey, spineIndex: spine) else { return }
        if let index = entry.hidden.firstIndex(of: source) {
            entry.hidden.remove(at: index)
        } else {
            entry.hidden.append(source)
        }
        entries[spine] = entry
        cache.save(entry, for: cacheKey, spineIndex: spine)
        await publish(spine, entry)
    }

    /// Скачать языки заранее — системный запрос на загрузку.
    public func downloadLanguages() {
        broker.prepare(from: sourceLanguage, to: settings.targetLanguage)
    }

    private func refreshStatus() {
        let new: Status
        if !settings.isEnabled {
            new = .off
        } else if InterlinearSettings.sameLanguage(sourceLanguage, settings.targetLanguage) {
            new = .sameLanguage
        } else if !isActive {
            new = .off
        } else if let failure {
            new = .failed(failure)
        } else if let current = progress[currentSpine] {
            new = .translating(done: current.done, total: current.total)
        } else {
            new = complete.contains(currentSpine) ? .ready : .translating(done: 0, total: 0)
        }
        if new != status { status = new }
    }

    /// Книгу закрыли.
    func stop() {
        queue.removeAll()
        worker?.cancel()
        worker = nil
    }
}
