import Foundation
import MBookLibrary

/// Выгрузка книг в облако: файл ложится в папку синхронизации туда же, где его
/// ждёт перенос файлов между устройствами (`<хеш>/book.<расширение>`), и
/// уходит с устройства. Вернуть — скопировать обратно.
///
/// Копия в iCloud Drive сначала тоже лежит на этом устройстве; место
/// освобождается, когда iCloud её отправит: тогда её можно вытеснить
/// (`evictUbiquitousItem`) — на диске останется заглушка.
public struct BookOffloader: Sendable {
    let transport: FolderSyncTransport

    public init(root: URL) {
        transport = FolderSyncTransport(root: root)
    }

    /// Положить файл книги в облако. Тот же файл с другого устройства уже
    /// там — второй раз не копируется.
    public func upload(_ file: URL, hash: String) async throws {
        try await transport.pushBookFile(file, hash: hash)
        evictIfUploaded(hash: hash)
    }

    /// Копию в iCloud, которая уже отправлена, — убрать с устройства. Ещё не
    /// отправленные останутся до следующего раза.
    public func evictIfUploaded(hash: String) {
        guard let item = cloudItem(hash: hash) else { return }
        let values = try? item.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemIsUploadedKey])
        guard values?.isUbiquitousItem == true, values?.ubiquitousItemIsUploaded == true else { return }
        try? FileManager.default.evictUbiquitousItem(at: item)
    }

    /// Состояние копии в облаке: отправлена ли она.
    public func isUploaded(hash: String) -> Bool? {
        guard let item = cloudItem(hash: hash) else { return nil }
        let values = try? item.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemIsUploadedKey])
        // Не iCloud (Dropbox, папка на диске) — файл уже там, где его найдут.
        guard values?.isUbiquitousItem == true else { return true }
        return values?.ubiquitousItemIsUploaded
    }

    /// Скопировать файл книги из облака в `destination`. Заглушку iCloud
    /// заказываем на загрузку и ждём до `timeout`.
    public func download(hash: String, to destination: URL, timeout: Duration = .seconds(90)) async throws {
        let deadline = ContinuousClock.now + timeout
        while true {
            if let file = await transport.bookFile(for: hash), Self.isDownloaded(file) {
                try Self.coordinatedCopy(file, to: destination)
                return
            }
            if let file = await transport.bookFile(for: hash) {
                // Папка аудиокниги: внутри ещё заглушки.
                try? FileManager.default.startDownloadingUbiquitousItem(at: file)
            }
            guard ContinuousClock.now < deadline else { throw StorageError.stillDownloading }
            try await Task.sleep(for: .seconds(1))
        }
    }

    /// Файл книги в облаке — настоящий или заглушка `.book.<расширение>.icloud`.
    func cloudItem(hash: String) -> URL? {
        let directory = transport.root.appendingPathComponent(hash, isDirectory: true)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        if let name = names.first(where: { $0.hasPrefix("book.") }) { return directory.appendingPathComponent(name) }
        if let stub = names.first(where: { $0.hasPrefix(".book.") && $0.hasSuffix(".icloud") }) {
            return directory.appendingPathComponent(String(stub.dropFirst().dropLast(".icloud".count)))
        }
        return nil
    }

    /// Файл скачан целиком; у папки — каждый файл внутри.
    static func isDownloaded(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return false }
        guard isDirectory.boolValue else { return true }
        let names = FileManager.default.enumerator(atPath: url.path)?.allObjects.compactMap { $0 as? String } ?? []
        return !names.contains { ($0 as NSString).lastPathComponent.hasPrefix(".") && $0.hasSuffix(".icloud") }
    }

    static func coordinatedCopy(_ source: URL, to destination: URL) throws {
        var error: NSError?
        var copyError: Error?
        NSFileCoordinator().coordinate(readingItemAt: source, options: [], error: &error) { url in
            do {
                try? FileManager.default.removeItem(at: destination)
                try FileManager.default.copyItem(at: url, to: destination)
            } catch { copyError = error }
        }
        if let error { throw error }
        if let copyError { throw copyError }
    }
}
