import Foundation
import MBookDomain
import MBookLibrary

/// Проход синхронизации: для каждой книги полки собрать копии других устройств,
/// слить с локальным, записать своё. Место чтения переносится, только если на
/// другом устройстве читали позже, чем здесь.
public actor SyncEngine {
    public struct Report: Sendable, Equatable {
        public var books = 0
        /// Книги, где пришло что-то новое с других устройств.
        public var updated = 0
        public var failures: [String] = []

        public init() {}
    }

    private let store: LibraryStore
    private let transport: any SyncTransport
    private let device: SyncDevice

    public init(store: LibraryStore, transport: any SyncTransport, device: SyncDevice) {
        self.store = store
        self.transport = transport
        self.device = device
    }

    public func syncAll() async -> Report {
        var report = Report()
        for record in await store.books() {
            report.books += 1
            do {
                if try await sync(record) { report.updated += 1 }
            } catch {
                report.failures.append("\(record.title): \(error.localizedDescription)")
            }
        }
        return report
    }

    /// Одна книга. Возвращает, пришло ли что-то новое.
    @discardableResult
    public func sync(_ record: BookRecord) async throws -> Bool {
        let remote = try await transport.states(for: record.contentHash).filter { $0.deviceID != device.id }
        let local = await store.annotations(for: record.id)
        let merged = SyncMerge.annotations(remote, local: local)
        var changed = false
        if merged != local {
            try await store.save(merged, for: record.id, notify: false)
            changed = true
        }

        let localProgress = record.locator.map {
            SyncedProgress(locator: $0, updatedAt: record.progressUpdatedAt ?? record.openedAt ?? record.addedAt, deviceName: device.name)
        }
        var progress = localProgress
        if let newest = SyncMerge.newestProgress(remote),
           newest.updatedAt > (localProgress?.updatedAt ?? .distantPast),
           newest.locator != record.locator {
            await store.applySyncedProgress(bookID: record.id, locator: newest.locator, at: newest.updatedAt, from: newest.deviceName)
            progress = newest
            changed = true
        }

        // Своя копия — со слитыми цитатами: устройство, которое давно не
        // включали, получит всё сразу, даже если другие уже убрали свои файлы.
        try await transport.push(BookSyncState(
            bookHash: record.contentHash, title: record.title, deviceID: device.id,
            deviceName: device.name, progress: progress, annotations: merged
        ))
        if changed {
            let id = record.id
            await MainActor.run {
                NotificationCenter.default.post(name: .syncDidUpdateBook, object: nil, userInfo: ["bookID": id])
            }
        }
        return changed
    }
}
