import Foundation
import MBookDomain
import MBookLibrary

/// Место чтения с одного устройства: где остановились, когда и на чём.
public struct SyncedProgress: Codable, Hashable, Sendable {
    public var locator: ReadingLocator
    public var updatedAt: Date
    public var deviceName: String

    public init(locator: ReadingLocator, updatedAt: Date, deviceName: String) {
        self.locator = locator
        self.updatedAt = updatedAt
        self.deviceName = deviceName
    }
}

/// Всё, что одно устройство знает о книге. Каждое устройство пишет только свою
/// копию и читает чужие — поэтому записи не конфликтуют даже в iCloud Drive,
/// где два одновременных сохранения одного файла дают «файл (2)».
public struct BookSyncState: Codable, Hashable, Sendable {
    /// Книга опознаётся по хешу файла: у одной книги на разных устройствах
    /// разные id в библиотеке, но один и тот же файл.
    public var bookHash: String
    public var title: String
    public var deviceID: String
    public var deviceName: String
    public var progress: SyncedProgress?
    public var annotations: BookAnnotations

    public init(
        bookHash: String,
        title: String,
        deviceID: String,
        deviceName: String,
        progress: SyncedProgress?,
        annotations: BookAnnotations
    ) {
        self.bookHash = bookHash
        self.title = title
        self.deviceID = deviceID
        self.deviceName = deviceName
        self.progress = progress
        self.annotations = annotations
    }
}

/// Это устройство: постоянный id и имя для подписи «читали на Mac».
public struct SyncDevice: Sendable, Hashable {
    public let id: String
    public let name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }

    /// Id создаётся один раз и живёт в настройках приложения.
    public static func current(name: String, defaults: UserDefaults = .standard) -> SyncDevice {
        let key = "sync.deviceID"
        if let id = defaults.string(forKey: key) { return SyncDevice(id: id, name: name) }
        let id = UUID().uuidString
        defaults.set(id, forKey: key)
        return SyncDevice(id: id, name: name)
    }
}

public enum SyncMerge {
    /// Самое свежее место чтения среди копий.
    public static func newestProgress(_ states: [BookSyncState]) -> SyncedProgress? {
        states.compactMap(\.progress).max { $0.updatedAt < $1.updatedAt }
    }

    public static func annotations(_ states: [BookSyncState], local: BookAnnotations) -> BookAnnotations {
        states.map(\.annotations).reduce(local, BookAnnotations.merged)
    }
}
