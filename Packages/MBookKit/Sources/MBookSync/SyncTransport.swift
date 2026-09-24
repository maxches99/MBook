import Foundation

/// Куда складываются копии состояния. Папка — сейчас; CloudKit — когда у
/// приложения будет команда разработчика и контейнер (ADR-027).
public protocol SyncTransport: Sendable {
    /// Копии всех устройств для книги, включая свою.
    func states(for bookHash: String) async throws -> [BookSyncState]
    /// Записать копию этого устройства.
    func push(_ state: BookSyncState) async throws
}

public enum SyncError: LocalizedError {
    case folderUnavailable

    public var errorDescription: String? {
        switch self {
        case .folderUnavailable: "Папка синхронизации недоступна — выберите её заново в настройках."
        }
    }
}

/// Синхронизация через общую папку: iCloud Drive, Dropbox — что угодно, что
/// доставляет файлы на другие устройства. Раскладка:
///
///     <папка>/<хеш книги>/<id устройства>.json
///
/// Файлы из iCloud, которых ещё нет на устройстве, заказываются на загрузку
/// и попадут в следующий проход.
public struct FolderSyncTransport: SyncTransport {
    public let root: URL

    public init(root: URL) {
        self.root = root
    }

    public func states(for bookHash: String) async throws -> [BookSyncState] {
        let directory = root.appendingPathComponent(bookHash, isDirectory: true)
        let manager = FileManager.default
        guard let names = try? manager.contentsOfDirectory(atPath: directory.path) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var result: [BookSyncState] = []
        for name in names {
            // Заглушка iCloud: «.<имя>.icloud» — файл ещё в облаке.
            if name.hasPrefix("."), name.hasSuffix(".icloud") {
                let real = String(name.dropFirst().dropLast(".icloud".count))
                try? manager.startDownloadingUbiquitousItem(at: directory.appendingPathComponent(real))
                continue
            }
            guard name.hasSuffix(".json") else { continue }
            let url = directory.appendingPathComponent(name)
            guard let data = Self.coordinatedRead(url),
                  let state = try? decoder.decode(BookSyncState.self, from: data) else { continue }
            result.append(state)
        }
        return result
    }

    public func push(_ state: BookSyncState) async throws {
        let directory = root.appendingPathComponent(state.bookHash, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(state)
        let url = directory.appendingPathComponent("\(state.deviceID).json")
        // Ничего не изменилось — не трогаем файл: iCloud не гоняет его по сети зря.
        if Self.coordinatedRead(url) == data { return }
        try Self.coordinatedWrite(data, to: url)
    }

    /// Чтение и запись через координатор: iCloud Drive может как раз
    /// подменять файл свежей версией с другого устройства.
    static func coordinatedRead(_ url: URL) -> Data? {
        var result: Data?
        var error: NSError?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &error) { url in
            result = try? Data(contentsOf: url)
        }
        return result
    }

    static func coordinatedWrite(_ data: Data, to url: URL) throws {
        var error: NSError?
        var writeError: Error?
        NSFileCoordinator().coordinate(writingItemAt: url, options: .forReplacing, error: &error) { url in
            do { try data.write(to: url, options: .atomic) } catch { writeError = error }
        }
        if let error { throw error }
        if let writeError { throw writeError }
    }
}
