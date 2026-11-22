import Foundation

/// Куда складываются копии состояния. Папка — сейчас; CloudKit — когда у
/// приложения будет команда разработчика и контейнер (ADR-027).
public protocol SyncTransport: Sendable {
    /// Копии всех устройств для книги, включая свою.
    func states(for bookHash: String) async throws -> [BookSyncState]
    /// Записать копию этого устройства.
    func push(_ state: BookSyncState) async throws
    /// Копии библиотеки (коллекции) всех устройств и запись своей.
    func libraryStates() async throws -> [LibrarySyncState]
    func push(_ state: LibrarySyncState) async throws
    /// Профили всех устройств (ADR-074) и запись своего.
    func profileStates() async throws -> [ProfileState]
    func push(_ state: ProfileState) async throws
    /// Книги, о которых кто-то знает, — по хешу.
    func bookHashes() async throws -> [String]
    /// Файл книги в общей папке, если его туда положили.
    func bookFile(for hash: String) async -> URL?
    func pushBookFile(_ file: URL, hash: String) async throws
    /// Отпечаток копий других устройств для книги (ADR-122): имена, даты и размеры
    /// их файлов, без чтения. Совпал с прошлым — у книги с той стороны ничего не
    /// поменялось. `nil` — транспорт не умеет, книгу проходим всегда.
    func mark(for bookHash: String, excludingDevice deviceID: String) async -> String?
}

extension SyncTransport {
    public func mark(for bookHash: String, excludingDevice deviceID: String) async -> String? { nil }
}

public enum SyncError: LocalizedError {
    case folderUnavailable

    public var errorDescription: String? {
        switch self {
        case .folderUnavailable: String(localized: "Папка синхронизации недоступна — выберите её заново в настройках.")
        }
    }
}

/// Синхронизация через общую папку: iCloud Drive, Dropbox — что угодно, что
/// доставляет файлы на другие устройства. Раскладка:
///
///     <папка>/<хеш книги>/<id устройства>.json
///     <папка>/_library/<id устройства>.json     — коллекции, «Хочу прочитать», история
///     <папка>/_profile/<id устройства>.json     — профиль: каталоги, источники, подписки…
///
/// Файлы из iCloud, которых ещё нет на устройстве, заказываются на загрузку
/// и попадут в следующий проход.
public struct FolderSyncTransport: SyncTransport {
    public let root: URL

    public init(root: URL) {
        self.root = root
    }

    public func states(for bookHash: String) async throws -> [BookSyncState] {
        Self.read(BookSyncState.self, in: root.appendingPathComponent(bookHash, isDirectory: true))
    }

    public func push(_ state: BookSyncState) async throws {
        try Self.write(state, deviceID: state.deviceID, in: root.appendingPathComponent(state.bookHash, isDirectory: true))
    }

    public func libraryStates() async throws -> [LibrarySyncState] {
        Self.read(LibrarySyncState.self, in: root.appendingPathComponent("_library", isDirectory: true))
    }

    public func push(_ state: LibrarySyncState) async throws {
        try Self.write(state, deviceID: state.deviceID, in: root.appendingPathComponent("_library", isDirectory: true))
    }

    public func profileStates() async throws -> [ProfileState] {
        Self.read(ProfileState.self, in: root.appendingPathComponent("_profile", isDirectory: true))
    }

    public func push(_ state: ProfileState) async throws {
        try Self.write(state, deviceID: state.deviceID, in: root.appendingPathComponent("_profile", isDirectory: true))
    }

    /// Отпечаток папки книги — по метаданным, без координатора и без чтения
    /// файлов: проверка сотни книг стоит сотню `stat`, а не сотню чтений из iCloud.
    /// Своя копия не в счёт — её пишет сам проход. Папки нет — пустой отпечаток.
    public func mark(for bookHash: String, excludingDevice deviceID: String) async -> String? {
        Self.mark(of: root.appendingPathComponent(bookHash, isDirectory: true), excluding: ["\(deviceID).json", ".\(deviceID).json.icloud"])
    }

    static func mark(of directory: URL, excluding: Set<String>) -> String? {
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey]
        let items: [URL]
        do {
            items = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys, options: [])
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return ""
        } catch {
            return nil
        }
        var parts: [String] = []
        for item in items where !excluding.contains(item.lastPathComponent) {
            let values = try? item.resourceValues(forKeys: Set(keys))
            let date = values?.contentModificationDate?.timeIntervalSinceReferenceDate ?? 0
            parts.append("\(item.lastPathComponent):\(date):\(values?.fileSize ?? -1)")
        }
        return parts.sorted().joined(separator: "|")
    }

    /// Копии всех устройств в папке. Заглушка iCloud «.<имя>.icloud» — файл ещё в
    /// облаке: заказываем загрузку, копия попадёт в следующий проход.
    static func read<T: Decodable>(_ type: T.Type, in directory: URL) -> [T] {
        let manager = FileManager.default
        guard let names = try? manager.contentsOfDirectory(atPath: directory.path) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var result: [T] = []
        for name in names {
            if name.hasPrefix("."), name.hasSuffix(".icloud") {
                let real = String(name.dropFirst().dropLast(".icloud".count))
                try? manager.startDownloadingUbiquitousItem(at: directory.appendingPathComponent(real))
                continue
            }
            guard name.hasSuffix(".json") else { continue }
            guard let data = coordinatedRead(directory.appendingPathComponent(name)),
                  let state = try? decoder.decode(type, from: data) else { continue }
            result.append(state)
        }
        return result
    }

    /// Своя копия — `<id устройства>.json`. Ничего не изменилось — файл не трогаем:
    /// iCloud не гоняет его по сети зря.
    static func write<T: Encodable>(_ state: T, deviceID: String, in directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(state)
        let url = directory.appendingPathComponent("\(deviceID).json")
        if coordinatedRead(url) == data { return }
        try coordinatedWrite(data, to: url)
    }

    public func bookHashes() async throws -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        return names.filter { $0.count == 64 && $0.allSatisfy(\.isHexDigit) }
    }

    /// Файл книги — `<хеш>/book.<расширение>`; заглушку iCloud заказываем.
    public func bookFile(for hash: String) async -> URL? {
        let directory = root.appendingPathComponent(hash, isDirectory: true)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        if let name = names.first(where: { $0.hasPrefix("book.") }) { return directory.appendingPathComponent(name) }
        if let stub = names.first(where: { $0.hasPrefix(".book.") && $0.hasSuffix(".icloud") }) {
            let real = String(stub.dropFirst().dropLast(".icloud".count))
            try? FileManager.default.startDownloadingUbiquitousItem(at: directory.appendingPathComponent(real))
        }
        return nil
    }

    public func pushBookFile(_ file: URL, hash: String) async throws {
        let directory = root.appendingPathComponent(hash, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        guard !names.contains(where: { $0.hasPrefix("book.") || $0.hasPrefix(".book.") }) else { return }
        let ext = file.lastPathComponent.lowercased().hasSuffix(".fb2.zip") ? "fb2.zip" : file.pathExtension
        let target = directory.appendingPathComponent("book.\(ext)")
        var error: NSError?
        var copyError: Error?
        NSFileCoordinator().coordinate(writingItemAt: target, options: .forReplacing, error: &error) { url in
            do { try FileManager.default.copyItem(at: file, to: url) } catch { copyError = error }
        }
        if let error { throw error }
        if let copyError { throw copyError }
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
