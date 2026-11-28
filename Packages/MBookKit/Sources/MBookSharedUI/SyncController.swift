import Foundation
import MBookDomain
import MBookLibrary
import MBookSync
import Observation
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// Синхронизация для интерфейса: папка, включено ли, когда был последний проход.
/// Запускается при открытии приложения, раз в минуту, пока оно на экране, и
/// через несколько секунд после того, как сдвинули место или добавили цитату.
/// Ежеминутный проход лёгкий (ADR-122): только книги, у которых что-то пришло с
/// других устройств; полный — не чаще раза в полчаса.
@MainActor
@Observable
public final class SyncController {
    public enum Status: Equatable {
        case off
        case idle
        case syncing
        case failed(String)
    }

    public private(set) var status: Status = .off
    public private(set) var lastSync: Date?
    public private(set) var lastReport: SyncEngine.Report?
    public private(set) var folderName: String?

    public var isEnabled: Bool {
        get { defaults.bool(forKey: Keys.enabled) && folderBookmark != nil }
        set {
            defaults.set(newValue, forKey: Keys.enabled)
            status = isEnabled ? .idle : .off
            if isEnabled { syncNow() }
        }
    }

    public let store: LibraryStore
    private let defaults: UserDefaults
    private let device: SyncDevice
    private var folderBookmark: Data? {
        get { defaults.data(forKey: Keys.folder) }
        set { defaults.set(newValue, forKey: Keys.folder) }
    }

    private var pending: Set<UUID> = []
    private var debounce: Task<Void, Never>?
    private var timer: Task<Void, Never>?
    /// Что видел прошлый проход (ADR-122); `nil` — следующий будет полным.
    private var marks: SyncEngine.Marks?
    private var lastFullPass: Date?
    /// Полный проход — не чаще: своё уезжает сразу после правки, чужое ловят отпечатки.
    static let fullPassInterval: TimeInterval = 30 * 60
    private var running: Task<Void, Never>?
    private var observer: (any NSObjectProtocol)?
    private var restoreObserver: (any NSObjectProtocol)?
    /// Хранилища профиля (ADR-074): каталоги, источники, подписки, пресеты. Нет —
    /// синхронизируются только книги.
    public private(set) var profile: ProfileStores?
    private var profileObserver: (any NSObjectProtocol)?
    private var profileDebounce: Task<Void, Never>?
    /// Правка профиля пришлась на идущий проход — пройти ещё раз после него.
    private var profilePending = false

    private enum Keys {
        static let enabled = "sync.enabled"
        static let folder = "sync.folderBookmark"
        static let files = "sync.files"
        static let autoOffload = "storage.autoOffload"
        static let autoOffloadDelay = "storage.autoOffload.delay"
        static let autoOffloadSize = "storage.autoOffload.minimumMB"
        static let autoOffloadCheckedAt = "storage.autoOffload.checkedAt"
        static let autoOffloadLast = "storage.autoOffload.last"
    }

    /// Переносить и сами файлы книг: книга, добавленная на iPhone, появится на Mac.
    public var syncFiles: Bool {
        get { defaults.bool(forKey: Keys.files) }
        set {
            defaults.set(newValue, forKey: Keys.files)
            marks = nil
            if newValue { syncNow() }
        }
    }

    public init(store: LibraryStore, defaults: UserDefaults = .standard) {
        self.store = store
        self.defaults = defaults
        device = SyncDevice.current(name: Self.deviceName, defaults: defaults)
        folderName = resolveFolder()?.lastPathComponent
        status = isEnabled ? .idle : .off
        autoOffloadEnabled = defaults.bool(forKey: Keys.autoOffload)
        // Ключа ещё нет — `integer` вернёт ноль, а ноль у порога значит «любые»: смотрим сам ключ.
        autoOffload = AutoOffload(
            delay: (defaults.object(forKey: Keys.autoOffloadDelay) as? Int).flatMap(AutoOffload.Delay.init) ?? .week,
            minimumSize: (defaults.object(forKey: Keys.autoOffloadSize) as? Int).flatMap(AutoOffload.MinimumSize.init) ?? .medium
        )
        if let last = defaults.dictionary(forKey: Keys.autoOffloadLast), let date = last["date"] as? Date,
           let count = last["count"] as? Int, let bytes = last["bytes"] as? Int {
            lastAutoOffload = AutoOffloadResult(date: date, count: count, bytes: Int64(bytes))
        }
        observer = NotificationCenter.default.addObserver(forName: .libraryBookStateChanged, object: nil, queue: .main) { [weak self] note in
            guard let id = note.userInfo?["bookID"] as? UUID else { return }
            Task { @MainActor in self?.scheduleBook(id) }
        }
        // Библиотеку вернули из резервной копии — своё поменялось помимо уведомлений
        // о книгах: следующий проход полный (ADR-122).
        restoreObserver = NotificationCenter.default.addObserver(forName: .libraryDidRestore, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.marks = nil }
        }
        // Выгруженная книга открывается — файл возвращается из папки синхронизации.
        LibraryStore.setCloudRestorer { [weak self] record, destination in
            guard let folder = await self?.resolveFolder() else { throw StorageError.noCloud }
            let accessed = folder.startAccessingSecurityScopedResource()
            defer { if accessed { folder.stopAccessingSecurityScopedResource() } }
            try await BookOffloader(root: folder).download(hash: record.contentHash, to: destination)
        }
    }

    public var deviceName: String { device.name }
    public var currentDevice: SyncDevice { device }

    /// Профиль синхронизируется в те же моменты, что и книги, и через несколько
    /// секунд после правки каталога, подписки, пресета или места в комиксе.
    public func attachProfile(_ stores: ProfileStores) {
        profile = stores
        profileObserver = NotificationCenter.default.addObserver(forName: .profileStoreChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleProfile() }
        }
    }

    private func scheduleProfile() {
        guard isEnabled, profile != nil else { return }
        profileDebounce?.cancel()
        profileDebounce = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled, let self else { return }
            guard self.running == nil else {
                self.profilePending = true
                return
            }
            self.run { engine in
                var report = SyncEngine.Report()
                do { report.profile = try await engine.syncProfile() } catch {
                    report.failures.append(String(localized: "Профиль: \(error.localizedDescription)"))
                }
                if report.profile?.changed == true { report.updated += 1 }
                return report
            }
        }
    }

    static var deviceName: String {
        #if os(iOS)
        UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone"
        #else
        Host.current().localizedName ?? "Mac"
        #endif
    }

    // MARK: - Папка

    /// Папка выбрана в «Файлах» или в Finder. Доступ к ней после перезапуска
    /// держится закладкой с правом доступа.
    public func chooseFolder(_ url: URL) {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        #if os(macOS)
        let options: URL.BookmarkCreationOptions = []
        #else
        let options: URL.BookmarkCreationOptions = .minimalBookmark
        #endif
        folderBookmark = try? url.bookmarkData(options: options, includingResourceValuesForKeys: nil, relativeTo: nil)
        folderName = url.lastPathComponent
        marks = nil
        isEnabled = folderBookmark != nil
    }

    /// Папка в iCloud Drive по умолчанию — на Mac её можно взять без диалога.
    public static var suggestedFolder: URL? {
        #if os(macOS)
        let drive = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs", isDirectory: true)
        guard FileManager.default.fileExists(atPath: drive.path) else { return nil }
        return drive.appendingPathComponent("MBook Sync", isDirectory: true)
        #else
        return nil
        #endif
    }

    private func resolveFolder() -> URL? {
        guard let data = folderBookmark else { return nil }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &stale) else { return nil }
        if stale { folderBookmark = try? url.bookmarkData() }
        return url
    }

    // MARK: - Выгрузка в облако

    /// Выгружать есть куда: папка синхронизации выбрана.
    public var canOffload: Bool { folderName != nil }

    /// Папка синхронизации лежит в iCloud Drive (а не в Dropbox или на диске).
    public var isFolderInICloud: Bool {
        guard let folder = resolveFolder() else { return false }
        let accessed = folder.startAccessingSecurityScopedResource()
        defer { if accessed { folder.stopAccessingSecurityScopedResource() } }
        return (try? folder.resourceValues(forKeys: [.isUbiquitousItemKey]))?.isUbiquitousItem == true
    }

    /// Файлы книг — в папку синхронизации, с устройства — прочь. Возвращает
    /// ошибки по книгам; выгруженные остаются на полке.
    public func offload(_ records: [BookRecord]) async -> [String] {
        guard let folder = resolveFolder() else { return [SyncError.folderUnavailable.localizedDescription] }
        let store = store
        let failures = await Task.detached {
            let accessed = folder.startAccessingSecurityScopedResource()
            defer { if accessed { folder.stopAccessingSecurityScopedResource() } }
            let offloader = BookOffloader(root: folder)
            var failures: [String] = []
            for record in records where !record.isOffloaded {
                do {
                    try await offloader.upload(await store.fileURL(for: record), hash: record.contentHash)
                    try await store.markOffloaded(bookID: record.id)
                } catch {
                    failures.append("\(record.title): \(error.localizedDescription)")
                }
            }
            return failures
        }.value
        NotificationCenter.default.post(name: .syncDidUpdateBook, object: nil)
        return failures
    }

    /// Вернуть файлы книг на устройство.
    public func restore(_ records: [BookRecord]) async -> [String] {
        var failures: [String] = []
        for record in records where record.isOffloaded {
            do { try await store.restoreOffloaded(bookID: record.id) } catch {
                failures.append("\(record.title): \(error.localizedDescription)")
            }
        }
        NotificationCenter.default.post(name: .syncDidUpdateBook, object: nil)
        return failures
    }

    /// Сколько выгруженных книг iCloud ещё не отправил — и вытеснить уже
    /// отправленные: место на устройстве освобождается только тогда.
    public func settleOffloaded(_ records: [BookRecord]) async -> Int {
        guard let folder = resolveFolder() else { return 0 }
        let hashes = records.filter(\.isOffloaded).map(\.contentHash)
        return await Task.detached {
            let accessed = folder.startAccessingSecurityScopedResource()
            defer { if accessed { folder.stopAccessingSecurityScopedResource() } }
            let offloader = BookOffloader(root: folder)
            var pending = 0
            for hash in hashes {
                offloader.evictIfUploaded(hash: hash)
                if offloader.isUploaded(hash: hash) == false { pending += 1 }
            }
            return pending
        }.value
    }

    // MARK: - Автовыгрузка прочитанного (ADR-129)

    /// Что автовыгрузка убрала в последний раз, когда ей было что убирать.
    public struct AutoOffloadResult: Equatable, Sendable {
        public var date: Date
        public var count: Int
        public var bytes: Int64
    }

    /// Дочитанные книги сами уходят в облако, когда полежат нетронутыми. Настройка
    /// своя у каждого устройства: на iPhone тесно, на Mac — нет.
    public private(set) var autoOffloadEnabled = false
    public private(set) var autoOffload = AutoOffload()
    public private(set) var lastAutoOffload: AutoOffloadResult?
    /// Последняя попытка не удалась (папка недоступна, файл не скопировался) — книги остались на месте.
    public private(set) var autoOffloadFailure: String?
    private var autoOffloading: Task<Void, Never>?
    /// Проверять — не чаще: за шесть часов «неделя после прочтения» не наступит дважды.
    static let autoOffloadInterval: TimeInterval = 6 * 3600

    public func setAutoOffload(enabled: Bool) {
        autoOffloadEnabled = enabled
        defaults.set(enabled, forKey: Keys.autoOffload)
        autoOffloadFailure = nil
        if enabled { autoOffloadIfNeeded(force: true) }
    }

    public func setAutoOffload(_ policy: AutoOffload) {
        autoOffload = policy
        defaults.set(policy.delay.rawValue, forKey: Keys.autoOffloadDelay)
        defaults.set(policy.minimumSize.rawValue, forKey: Keys.autoOffloadSize)
        // Сразу не запускаем: промах в меню не должен стоить выгрузки полки — новое
        // правило сработает на следующей проверке.
    }

    /// Книги, которые автовыгрузка убрала бы сейчас, — для подписи в настройках.
    public func autoOffloadCandidates(now: Date = Date()) async -> [BookRecord] {
        autoOffload.candidates(await store.books(), now: now)
    }

    /// Проверка идёт вместе с периодическим проходом, пока приложение на экране, но
    /// от самой синхронизации не зависит: хватает выбранной папки. При экономии
    /// энергии ждёт (ADR-122) — выгрузка копирует файлы целиком.
    /// - Returns: задача проверки, если она началась.
    @discardableResult
    func autoOffloadIfNeeded(force: Bool = false, now: Date = Date()) -> Task<Void, Never>? {
        guard autoOffloadEnabled, canOffload, autoOffloading == nil else { return nil }
        if !force {
            guard !EnergySaver.isConstrained else { return nil }
            if let checked = defaults.object(forKey: Keys.autoOffloadCheckedAt) as? Date,
               now.timeIntervalSince(checked) < Self.autoOffloadInterval, now >= checked { return nil }
        }
        defaults.set(now, forKey: Keys.autoOffloadCheckedAt)
        let policy = autoOffload
        let task = Task { [weak self] in
            guard let self else { return }
            let due = policy.candidates(await self.store.books(), now: now)
            if !due.isEmpty {
                let failures = await self.offload(due)
                let gone = Set(await self.store.books().filter(\.isOffloaded).map(\.id))
                let done = due.filter { gone.contains($0.id) }
                if !done.isEmpty {
                    let result = AutoOffloadResult(date: now, count: done.count, bytes: done.reduce(0) { $0 + Int64($1.fileSize) })
                    self.lastAutoOffload = result
                    self.defaults.set(["date": result.date, "count": result.count, "bytes": Int(result.bytes)],
                                      forKey: Keys.autoOffloadLast)
                }
                self.autoOffloadFailure = failures.first
            } else {
                self.autoOffloadFailure = nil
            }
            // Копии, которые iCloud уже отправил, — вытеснить: без этого место не освободится,
            // пока не откроют экран «Хранилище».
            _ = await self.settleOffloaded(await self.store.books())
            self.autoOffloading = nil
        }
        autoOffloading = task
        return task
    }

    // MARK: - Проходы

    /// Полный проход: включили синхронизацию, сменили папку, нажали «Синхронизировать».
    public func syncNow() {
        pass(full: true)
    }

    /// Пока приложение на экране — проход раз в минуту (при экономии энергии — раз
    /// в пять): так место с другого устройства приезжает и в открытую книгу.
    /// Вернулись в приложение — тоже проход; полный, если давно не было.
    public func startPeriodic() {
        passIfNeeded()
        timer?.cancel()
        timer = Task { [weak self] in
            while !Task.isCancelled {
                try? await EnergySaver.sleep(.seconds(60))
                guard !Task.isCancelled else { return }
                self?.passIfNeeded()
            }
        }
    }

    private func passIfNeeded() {
        autoOffloadIfNeeded()
        let stale = lastFullPass.map { Date().timeIntervalSince($0) >= Self.fullPassInterval } ?? true
        pass(full: stale || marks == nil)
    }

    private func pass(full: Bool) {
        guard isEnabled, running == nil else { return }
        let previous = full ? nil : marks
        if full { lastFullPass = Date() }
        run { [weak self] engine in
            let result = await engine.sync(changedSince: previous)
            await MainActor.run { self?.marks = result.marks }
            return result.report
        }
    }

    public func stopPeriodic() {
        timer?.cancel()
        timer = nil
    }

    private func scheduleBook(_ id: UUID) {
        guard isEnabled else { return }
        pending.insert(id)
        debounce?.cancel()
        debounce = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled, let self else { return }
            let ids = self.pending
            self.pending = []
            let store = self.store
            self.run { engine in
                var report = SyncEngine.Report()
                for id in ids {
                    guard let record = await store.book(id: id) else { continue }
                    report.books += 1
                    do { if try await engine.sync(record) { report.updated += 1 } } catch {
                        report.failures.append(error.localizedDescription)
                    }
                }
                return report
            }
        }
    }

    private func run(_ work: @escaping @Sendable (SyncEngine) async -> SyncEngine.Report) {
        guard let folder = resolveFolder() else {
            status = .failed(SyncError.folderUnavailable.localizedDescription)
            return
        }
        status = .syncing
        let engine = SyncEngine(store: store, transport: FolderSyncTransport(root: folder), device: device, syncFiles: syncFiles,
                                profile: profile)
        running = Task { [weak self] in
            let accessed = folder.startAccessingSecurityScopedResource()
            let report = await work(engine)
            if accessed { folder.stopAccessingSecurityScopedResource() }
            guard let self else { return }
            self.running = nil
            self.lastReport = report
            self.lastSync = Date()
            self.status = report.failures.isEmpty ? .idle : .failed(report.failures.first ?? "")
            // Новые книги или коллекции с других устройств — полке пора обновиться.
            if report.updated > 0 { NotificationCenter.default.post(name: .syncDidUpdateBook, object: nil) }
            if self.profilePending {
                self.profilePending = false
                self.scheduleProfile()
            }
        }
    }
}
