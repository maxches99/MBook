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

/// Общая семейная полка для интерфейса (ADR-081): папка, кто я на полке, что
/// публикую, что на полке сейчас и что на ней нового. Проход — при открытии
/// приложения, раз в минуту, пока оно на экране, и сразу после «положить» и «убрать».
@MainActor
@Observable
public final class FamilyShelfController {
    public enum Status: Equatable {
        case idle
        case syncing
        case failed(String)
    }

    public private(set) var folderName: String?
    public private(set) var snapshot = FamilyShelfEngine.Snapshot()
    public private(set) var status: Status = .idle
    public private(set) var lastSync: Date?
    public private(set) var me: FamilyMember
    /// Когда полку смотрели в прошлый раз: всё чужое, что новее, — «новое».
    public private(set) var seenAt: Date?
    /// Растёт после каждого прохода и правки — полке пора перечитать книги.
    public private(set) var revision = 0

    public var privacy: FamilyPrivacy {
        didSet {
            guard privacy != oldValue else { return }
            if let data = try? JSONEncoder().encode(privacy) { defaults.set(data, forKey: Keys.privacy) }
            if oldValue.showFamilyQuotes, !privacy.showFamilyQuotes { removeFamilyLayers() }
            syncNow()
        }
    }

    public let store: LibraryStore
    private let defaults: UserDefaults
    private let device: SyncDevice
    private var timer: Task<Void, Never>?
    private var running: Task<Void, Never>?
    private var needsAnotherPass = false

    private enum Keys {
        static let folder = "familyShelf.folderBookmark"
        static let member = "familyShelf.member"
        static let privacy = "familyShelf.privacy"
        static let seenAt = "familyShelf.seenAt"
    }

    public init(store: LibraryStore, defaults: UserDefaults = .standard) {
        self.store = store
        self.defaults = defaults
        device = SyncDevice.current(name: SyncController.deviceName, defaults: defaults)
        if let data = defaults.data(forKey: Keys.member), let member = try? JSONDecoder.iso8601.decode(FamilyMember.self, from: data) {
            me = member
        } else {
            me = FamilyMember(name: Self.defaultName)
        }
        privacy = defaults.data(forKey: Keys.privacy).flatMap { try? JSONDecoder().decode(FamilyPrivacy.self, from: $0) } ?? FamilyPrivacy()
        seenAt = defaults.object(forKey: Keys.seenAt) as? Date
        folderName = resolveFolder()?.lastPathComponent
        // Книга с общей полки, убранная с устройства, возвращается из её `books/`.
        LibraryStore.setFamilyRestorer { [weak self] record, destination in
            guard let self, let folder = await self.resolveFolder() else { throw FamilyShelfError.folderUnavailable }
            let engine = await self.makeEngine(folder)
            let accessed = folder.startAccessingSecurityScopedResource()
            defer { if accessed { folder.stopAccessingSecurityScopedResource() } }
            try await engine.restore(hash: record.contentHash, to: destination)
        }
    }

    /// Имя по умолчанию: на Mac — имя пользователя, на iPhone — имя из «Обмена
    /// заметками» (ADR-063), иначе название устройства.
    static var defaultName: String {
        #if os(macOS)
        let full = NSFullUserName()
        if !full.isEmpty { return full }
        #endif
        return SharingProfile.senderName() ?? SyncController.deviceName
    }

    public var isConfigured: Bool { folderName != nil }
    public var deviceName: String { device.name }

    // MARK: - Папка и участник

    public func chooseFolder(_ url: URL) {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        #if os(macOS)
        let options: URL.BookmarkCreationOptions = []
        #else
        let options: URL.BookmarkCreationOptions = .minimalBookmark
        #endif
        guard let bookmark = try? url.bookmarkData(options: options, includingResourceValuesForKeys: nil, relativeTo: nil) else {
            status = .failed(String(localized: "Не получилось запомнить папку — выберите её ещё раз."))
            return
        }
        defaults.set(bookmark, forKey: Keys.folder)
        folderName = url.lastPathComponent
        snapshot = FamilyShelfEngine.Snapshot()
        syncNow()
    }

    /// Уйти с полки на этом устройстве: папка и всё в ней остаются как есть, книги в библиотеке — тоже.
    public func leave() {
        defaults.removeObject(forKey: Keys.folder)
        folderName = nil
        snapshot = FamilyShelfEngine.Snapshot()
        status = .idle
        removeFamilyLayers()
        revision += 1
    }

    public func rename(_ name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != me.name else { return }
        me.name = trimmed
        me.updatedAt = Date()
        saveMe()
    }

    public func setColor(_ color: Int) {
        guard color != me.color else { return }
        me.color = color
        me.updatedAt = Date()
        saveMe()
    }

    /// «Это я»: второе устройство того же человека пишет в его `members/<id>/`.
    public func claim(_ member: FamilyMember) {
        me = member
        saveMe()
    }

    /// Участники, которыми можно назваться на этом устройстве.
    public var otherMembers: [FamilyMember] { snapshot.members.filter { $0.id != me.id } }

    private func saveMe() {
        if let data = try? JSONEncoder.iso8601.encode(me) { defaults.set(data, forKey: Keys.member) }
        syncNow()
    }

    private func resolveFolder() -> URL? {
        guard let data = defaults.data(forKey: Keys.folder) else { return nil }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &stale) else { return nil }
        if stale { defaults.set(try? url.bookmarkData(), forKey: Keys.folder) }
        return url
    }

    // MARK: - Полка

    public var entries: [FamilyShelfEntry] { snapshot.entries }

    public func entry(hash: String) -> FamilyShelfEntry? { snapshot.entries.first { $0.book.hash == hash } }

    public var newEntries: [FamilyShelfEntry] { FamilyShelfMerge.newEntries(snapshot.entries, me: me.id, seenAt: seenAt) }
    public var newCount: Int { newEntries.count }

    public func isNew(_ entry: FamilyShelfEntry, since date: Date?) -> Bool {
        entry.addedBy != me.id && entry.book.addedAt > (date ?? .distantPast)
    }

    /// Полку посмотрели: «новое» гаснет до следующей чужой книги.
    public func markSeen() {
        let now = Date()
        seenAt = now
        defaults.set(now, forKey: Keys.seenAt)
    }

    public func member(_ id: String) -> FamilyMember? {
        id == me.id ? me : snapshot.member(id)
    }

    public func readers(of entry: FamilyShelfEntry) -> [FamilyReader] { snapshot.readers[entry.book.hash] ?? [] }

    // MARK: - Действия

    /// Положить книгу на полку. Возвращает ошибку для показа или nil.
    public func put(_ record: BookRecord) async -> String? {
        do {
            _ = try await withEngine { engine in try await engine.put(record) }
            syncNow()
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    public func remove(_ entry: FamilyShelfEntry) async -> String? {
        do {
            try await withEngine { engine in try await engine.remove(hash: entry.book.hash) }
            snapshot.entries.removeAll { $0.id == entry.id }
            syncNow()
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// Книгу — в библиотеку, если её там ещё нет; файл из общей папки.
    public func open(_ entry: FamilyShelfEntry) async throws -> BookRecord {
        let record = try await withEngine { engine in try await engine.open(entry) }
        snapshot.local[entry.book.hash] = record.id
        revision += 1
        return record
    }

    public func cover(for entry: FamilyShelfEntry) async -> Data? {
        guard let folder = resolveFolder() else { return nil }
        let hash = entry.book.hash
        return await Task.detached {
            let accessed = folder.startAccessingSecurityScopedResource()
            defer { if accessed { folder.stopAccessingSecurityScopedResource() } }
            return await FolderFamilyShelfTransport(root: folder).cover(hash: hash)
        }.value
    }

    private func withEngine<T: Sendable>(_ work: @escaping @Sendable (FamilyShelfEngine) async throws -> T) async throws -> T {
        guard let folder = resolveFolder() else { throw FamilyShelfError.folderUnavailable }
        let engine = makeEngine(folder)
        return try await Task.detached {
            let accessed = folder.startAccessingSecurityScopedResource()
            defer { if accessed { folder.stopAccessingSecurityScopedResource() } }
            return try await work(engine)
        }.value
    }

    private func makeEngine(_ folder: URL) -> FamilyShelfEngine {
        FamilyShelfEngine(store: store, transport: FolderFamilyShelfTransport(root: folder), me: me, device: device,
                          privacy: privacy, shelfID: folder.lastPathComponent)
    }

    private func removeFamilyLayers() {
        let store = store
        Task { await FamilyShelfEngine.removeFamilyLayers(in: store) }
    }

    // MARK: - Проходы

    public func syncNow() {
        guard let folder = resolveFolder() else { return }
        guard running == nil else {
            needsAnotherPass = true
            return
        }
        status = .syncing
        let engine = makeEngine(folder)
        running = Task { [weak self] in
            let result = await Task.detached {
                let accessed = folder.startAccessingSecurityScopedResource()
                defer { if accessed { folder.stopAccessingSecurityScopedResource() } }
                let report = await engine.syncAll()
                return (report, await engine.snapshot())
            }.value
            guard let self else { return }
            self.running = nil
            self.snapshot = result.1
            self.lastSync = Date()
            self.status = result.0.failures.isEmpty ? .idle : .failed(result.0.failures.first ?? "")
            self.revision += 1
            if result.0.updated > 0 { NotificationCenter.default.post(name: .syncDidUpdateBook, object: nil) }
            if self.needsAnotherPass {
                self.needsAnotherPass = false
                self.syncNow()
            }
        }
    }

    public func startPeriodic() {
        syncNow()
        timer?.cancel()
        timer = Task { [weak self] in
            while !Task.isCancelled {
                // При экономии энергии — раз в пять минут (ADR-122).
                try? await EnergySaver.sleep(.seconds(60))
                guard !Task.isCancelled else { return }
                self?.syncNow()
            }
        }
    }

    public func stopPeriodic() {
        timer?.cancel()
        timer = nil
    }
}

private extension JSONDecoder {
    static var iso8601: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

private extension JSONEncoder {
    static var iso8601: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }
}
