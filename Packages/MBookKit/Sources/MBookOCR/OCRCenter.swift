import Foundation
import MBookDomain
import MBookLibrary
import Observation

/// Распознавание сканов в фоне (ADR-062). Один на приложение: работа идёт, пока
/// приложение на экране, и видна и в карточке книги, и в читалке. Книги — по одной, в
/// задаче с приоритетом utility. Приложение ушло в фон — работа встаёт (`suspend`),
/// вернулось — продолжается с первой страницы без файла в кэше (`resume`).
@MainActor
@Observable
public final class OCRCenter {
    public static let shared = OCRCenter()

    public enum PauseReason: Sendable, Equatable {
        /// Приложение свернули: продолжится само.
        case background
        /// Остановил читатель: продолжится только по его просьбе.
        case user
        /// Памяти или прохлады не хватило: продолжится при следующем запуске очереди.
        case resources
    }

    public enum State: Sendable, Equatable {
        /// Ещё не смотрели.
        case unknown
        /// Формат без сканов или у книги свой текстовый слой.
        case notNeeded
        /// Скан, распознавание не начато; `pages` — страниц без текстового слоя.
        case available(pages: Int)
        case queued
        case running(OCRRunner.Progress)
        case paused(OCRRunner.Progress, PauseReason)
        /// Все страницы пройдены; `failed` не распознались (следующий запуск попробует снова).
        case done(pages: Int, failed: Int)
        case failed(String)

        public var isActive: Bool {
            switch self {
            case .queued, .running: true
            default: false
            }
        }

        /// Доля готового, если есть что показывать.
        public var fraction: Double? {
            switch self {
            case .running(let p), .paused(let p, _): p.total == 0 ? 0 : Double(p.done) / Double(p.total)
            case .done: 1
            default: nil
            }
        }
    }

    /// Всё, что центру нужно от мира: где лежит файл, какие книги на полке, чем читать.
    /// Подменяется в тестах.
    public struct Dependencies: Sendable {
        public var books: @Sendable () async -> [BookRecord]
        public var fileURL: @Sendable (BookRecord) async -> URL
        public var openSource: @Sendable (BookRecord, URL) -> (any ScanPageSource)?
        public var makeRunner: @Sendable (OCRPageStore) -> OCRRunner
        public var supportedLanguages: @Sendable () -> [String]?
        public var store: OCRPageStore

        public init(
            books: @escaping @Sendable () async -> [BookRecord] = { [] },
            fileURL: @escaping @Sendable (BookRecord) async -> URL = { _ in URL(fileURLWithPath: "/dev/null") },
            openSource: @escaping @Sendable (BookRecord, URL) -> (any ScanPageSource)? = { record, url in
                guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
                return ScanSources.make(format: record.format, data: data)
            },
            makeRunner: @escaping @Sendable (OCRPageStore) -> OCRRunner = { OCRRunner(store: $0) },
            supportedLanguages: @escaping @Sendable () -> [String]? = { VisionPageRecognizer.supportedLanguages() },
            store: OCRPageStore = .shared
        ) {
            self.books = books
            self.fileURL = fileURL
            self.openSource = openSource
            self.makeRunner = makeRunner
            self.supportedLanguages = supportedLanguages
            self.store = store
        }
    }

    private enum Work: Sendable {
        case unopenable
        case ran(OCRRunner.Outcome)
    }

    public private(set) var states: [UUID: State] = [:]
    /// Распознавать сканы самим, без кнопки. Выключено: работа тяжёлая для батареи.
    public var autoRecognize: Bool {
        didSet {
            UserDefaults.standard.set(autoRecognize, forKey: Self.autoKey)
            if autoRecognize { libraryChanged() }
        }
    }
    /// Текст в кэше изменился (книга готова, работа встала) — индекс поиска пересобрать.
    @ObservationIgnored public var onTextChanged: (@MainActor () -> Void)?

    static let autoKey = "ocr.autoRecognize"

    @ObservationIgnored private var dependencies: Dependencies
    @ObservationIgnored private var queue: [BookRecord] = []
    @ObservationIgnored private var records: [UUID: BookRecord] = [:]
    @ObservationIgnored private var current: (id: UUID, task: Task<Void, Never>)?
    @ObservationIgnored private var userPaused: Set<UUID> = []
    @ObservationIgnored private var isForeground = true
    @ObservationIgnored private var inspection: Task<Void, Never>?

    public init(dependencies: Dependencies = Dependencies(), autoRecognize: Bool? = nil) {
        self.dependencies = dependencies
        self.autoRecognize = autoRecognize ?? UserDefaults.standard.bool(forKey: Self.autoKey)
    }

    /// Подключить полку: откуда брать книги и файлы.
    public func configure(store: LibraryStore) {
        dependencies.books = { await store.books() }
        dependencies.fileURL = { await store.fileURL(for: $0) }
        // Распознанный текст — и для PDF «вашей вёрсткой» (ADR-109).
        OCRReflow.register()
    }

    public func state(for bookID: UUID) -> State {
        states[bookID] ?? .unknown
    }

    // MARK: - Что известно о книге

    /// Состояние книги по тому, что лежит в кэше. nil — про книгу в кэше ничего нет.
    /// Начатое и не законченное — «остановлено»: продолжится по кнопке или в автоматическом режиме.
    nonisolated static func state(meta: OCRPageStore.Meta?, done: Int) -> State? {
        guard let meta else { return nil }
        if meta.pagesNeeded == 0 { return .notNeeded }
        if done >= meta.pagesNeeded { return .done(pages: meta.pagesNeeded, failed: 0) }
        if done > 0 { return .paused(.init(done: done, total: meta.pagesNeeded), .user) }
        return .available(pages: meta.pagesNeeded)
    }

    /// Посмотреть книги: скан или нет, сколько распознано. Файл открывается только у тех,
    /// про которые в кэше ещё ничего нет; все книги — по очереди, не разом.
    public func inspect(_ list: [BookRecord]) {
        let candidates = list.filter { ScanSources.supports($0.format) && state(for: $0.id) == .unknown }
        guard !candidates.isEmpty else { return }
        let previous = inspection
        let dependencies = dependencies
        inspection = Task { [weak self] in
            await previous?.value
            for record in candidates {
                if Task.isCancelled { break }
                let found = await Task.detached(priority: .utility) { await Self.inspectOne(record, dependencies: dependencies) }.value
                self?.apply(found, to: record)
            }
        }
    }

    public func inspect(_ record: BookRecord) {
        inspect([record])
    }

    /// Ждёт, пока идущий осмотр книг закончится (тесты, автоматический режим).
    func waitForInspection() async {
        await inspection?.value
    }

    nonisolated static func inspectOne(_ record: BookRecord, dependencies: Dependencies) async -> State {
        let store = dependencies.store
        let hash = record.contentHash
        if let known = state(meta: store.meta(hash: hash), done: store.doneCount(hash: hash)) { return known }
        // Впервые: открыть файл и посмотреть на несколько страниц.
        let url = await dependencies.fileURL(record)
        guard let source = dependencies.openSource(record, url) else { return .unknown }
        guard ScanDetector.isScan(source) else {
            try? store.writeMeta(.init(pagesNeeded: 0, pageCount: source.pageCount, languages: []), hash: hash)
            return .notNeeded
        }
        let needed = ScanDetector.pagesNeedingOCR(source).count
        try? store.writeMeta(.init(pagesNeeded: needed, pageCount: source.pageCount, languages: []), hash: hash)
        return .available(pages: needed)
    }

    private func apply(_ state: State, to record: BookRecord) {
        // Книгу, которую читаем прямо сейчас, ярлыком «доступно» не затираем.
        guard state != .unknown, !self.state(for: record.id).isActive else { return }
        states[record.id] = state
        records[record.id] = record
    }

    private func progress(of bookID: UUID) -> OCRRunner.Progress {
        guard let record = records[bookID] else { return .init(done: 0, total: 0) }
        let store = dependencies.store
        return .init(done: store.doneCount(hash: record.contentHash), total: store.meta(hash: record.contentHash)?.pagesNeeded ?? 0)
    }

    // MARK: - Очередь

    /// Поставить книгу в очередь: если приложение на экране, работа начнётся сразу.
    public func start(_ record: BookRecord) {
        guard ScanSources.supports(record.format), !state(for: record.id).isActive else { return }
        userPaused.remove(record.id)
        records[record.id] = record
        queue.removeAll { $0.id == record.id }
        queue.append(record)
        states[record.id] = .queued
        pump()
    }

    /// Остановить: то, что распознано, остаётся в кэше.
    public func pause(bookID: UUID) {
        userPaused.insert(bookID)
        queue.removeAll { $0.id == bookID }
        if current?.id == bookID {
            current?.task.cancel()
        } else if state(for: bookID).isActive {
            states[bookID] = .paused(progress(of: bookID), .user)
        }
    }

    /// Стереть распознанный текст всех книг (настройки). Идущая работа продолжится с нуля.
    public func clearCache() {
        dependencies.store.prune(keeping: [])
        for (id, state) in states where !state.isActive { states[id] = .unknown }
        onTextChanged?()
        libraryChanged()
    }

    /// Приложение ушло в фон: идущая страница доводится, дальше работа встаёт.
    public func suspend() {
        isForeground = false
        inspection?.cancel()
        current?.task.cancel()
    }

    /// Приложение на экране: остановленное фоном или нехваткой памяти продолжается.
    public func resume() {
        isForeground = true
        for (id, state) in states {
            guard case .paused(_, let reason) = state, reason != .user, let record = records[id],
                  !queue.contains(where: { $0.id == id }) else { continue }
            queue.append(record)
            states[id] = .queued
        }
        pump()
        libraryChanged()
    }

    /// Полка изменилась или приложение вернулось: осмотреть новые книги, убрать кэш
    /// удалённых и — в автоматическом режиме — поставить сканы в очередь.
    public func libraryChanged() {
        let dependencies = dependencies
        Task { [weak self] in
            let books = await dependencies.books()
            guard let self, self.isForeground else { return }
            if !books.isEmpty {
                let hashes = Set(books.map(\.contentHash))
                Task.detached(priority: .utility) { dependencies.store.prune(keeping: hashes) }
            }
            self.inspect(books)
            guard self.autoRecognize else { return }
            await self.waitForInspection()
            for record in books where ScanSources.supports(record.format) && !self.userPaused.contains(record.id) {
                switch self.state(for: record.id) {
                case .available, .paused(_, .user): self.start(record)
                default: break
                }
            }
        }
    }

    private func pump() {
        guard isForeground, current == nil, !queue.isEmpty else { return }
        let record = queue.removeFirst()
        let id = record.id
        let dependencies = dependencies
        let task = Task.detached(priority: .utility) { [weak self] in
            let work = await Self.work(record, dependencies: dependencies) { progress in
                Task { @MainActor in self?.report(id, progress) }
            }
            await self?.finished(record, work)
        }
        current = (id, task)
        states[id] = .running(progress(of: id))
    }

    nonisolated private static func work(
        _ record: BookRecord, dependencies: Dependencies, progress: @escaping @Sendable (OCRRunner.Progress) -> Void
    ) async -> Work {
        let url = await dependencies.fileURL(record)
        guard let source = dependencies.openSource(record, url) else { return .unopenable }
        let languages = OCRLanguages.languages(forBookLanguage: record.language, supported: dependencies.supportedLanguages())
        let runner = dependencies.makeRunner(dependencies.store)
        return .ran(await runner.run(source: source, hash: record.contentHash, languages: languages, progress: progress))
    }

    private func report(_ id: UUID, _ progress: OCRRunner.Progress) {
        guard case .running(let shown) = state(for: id), progress.done >= shown.done else { return }
        states[id] = .running(progress)
    }

    private func finished(_ record: BookRecord, _ work: Work) {
        let id = record.id
        current = nil
        let progress = progress(of: id)
        switch work {
        case .unopenable:
            states[id] = .failed(String(localized: "Файл не открылся"))
        case .ran(.finished(let failed)):
            states[id] = .done(pages: progress.total, failed: failed)
            onTextChanged?()
        case .ran(.interrupted):
            if userPaused.contains(id) {
                states[id] = .paused(progress, .user)
            } else if isForeground {
                // Свернули и тут же вернулись, пока страница доводилась: продолжаем.
                queue.insert(record, at: 0)
                states[id] = .queued
            } else {
                states[id] = .paused(progress, .background)
            }
            if progress.done > 0 { onTextChanged?() }
        case .ran(.lowMemory):
            states[id] = .paused(progress, .resources)
            if progress.done > 0 { onTextChanged?() }
        }
        pump()
    }
}
