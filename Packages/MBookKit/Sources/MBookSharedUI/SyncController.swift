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
