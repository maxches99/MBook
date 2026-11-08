import Foundation
import MBookDomain

/// Сколько места занимает приложение: книги по отдельности, служебные файлы
/// библиотеки, свои шрифты и кэши, которые можно стереть без потерь.
public struct StorageUsage: Sendable {
    public struct Book: Sendable, Identifiable {
        public var id: UUID
        public var title: String
        public var authorLine: String
        public var format: BookFormat
        /// Сам файл книги (у выгруженной — ноль).
        public var fileBytes: Int64
        /// Обложка, заметки, рукописные пометки — остаются и после выгрузки.
        public var extraBytes: Int64
        /// Размер файла по записи: у выгруженной — сколько вернётся при открытии.
        public var recordedSize: Int64
        public var isOffloaded: Bool
        public var openedAt: Date?
        public var isFinished: Bool

        public var totalBytes: Int64 { fileBytes + extraBytes }
    }

    public var books: [Book] = []
    /// Индекс полки, статистика, коллекции и прочее рядом с книгами.
    public var libraryBytes: Int64 = 0
    public var fontBytes: Int64 = 0
    public var caches: [StorageCache: Int64] = [:]
    /// Записи голосовых заметок (ADR-117) — уже внутри `extraBytes` своих книг,
    /// здесь отдельно, чтобы было видно, сколько их и что их можно стереть.
    public var voiceNoteFiles = 0
    public var voiceNoteBytes: Int64 = 0

    public init() {}

    public var bookBytes: Int64 { books.reduce(0) { $0 + $1.totalBytes } }
    public var cacheBytes: Int64 { caches.values.reduce(0, +) }
    public var totalBytes: Int64 { bookBytes + libraryBytes + fontBytes + cacheBytes }
    /// Сколько места в облаке у выгруженных книг.
    public var offloadedBytes: Int64 { books.filter(\.isOffloaded).reduce(0) { $0 + $1.recordedSize } }
}

/// Кэши: всё это приложение пересоберёт само, когда понадобится.
public enum StorageCache: String, CaseIterable, Sendable {
    case pagination
    case fulltext
    case interlinear
    case recap
    case metadata
    case pageStream
    case duplicates
    /// Распознанные реплики и переводы комиксов (ADR-091).
    case comicText

    public var title: String {
        switch self {
        case .pagination: String(localized: "Вёрстка страниц")
        case .fulltext: String(localized: "Поиск по книгам")
        case .interlinear: String(localized: "Переводы по Франку")
        case .recap: String(localized: "«Что было раньше»")
        case .metadata: String(localized: "Сведения о книгах")
        case .pageStream: String(localized: "Комиксы из каталогов")
        case .duplicates: String(localized: "Сравнение дубликатов")
        case .comicText: String(localized: "Перевод комиксов")
        }
    }

    /// Пути — те же, что у владельцев кэшей (`PaginationCache`, `LibraryTextIndex`…).
    public var url: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        switch self {
        case .pagination: return caches.appendingPathComponent("pagination", isDirectory: true)
        case .fulltext: return caches.appendingPathComponent("MBook/fulltext.sqlite")
        case .interlinear: return caches.appendingPathComponent("interlinear", isDirectory: true)
        case .recap: return caches.appendingPathComponent("recap", isDirectory: true)
        case .metadata: return caches.appendingPathComponent("MetadataLookup", isDirectory: true)
        case .pageStream: return caches.appendingPathComponent("PageStream", isDirectory: true)
        case .duplicates: return caches.appendingPathComponent("MBook/book-fingerprints.json")
        case .comicText: return caches.appendingPathComponent("MBook/ComicText", isDirectory: true)
        }
    }

    /// Файлы рядом с основным: журнал и общая память SQLite.
    var urls: [URL] {
        guard self == .fulltext else { return [url] }
        return ["", "-wal", "-shm"].map { URL(fileURLWithPath: url.path + $0) }
    }

    /// Стереть. Индекс поиска после этого строится заново, пока приложение на экране.
    public func clear() {
        for url in urls { try? FileManager.default.removeItem(at: url) }
    }
}

public enum StorageError: LocalizedError {
    case noCloud
    case stillDownloading

    public var errorDescription: String? {
        switch self {
        case .noCloud:
            String(localized: "Книга выгружена в iCloud, но папка синхронизации не выбрана — выберите её в настройках.")
        case .stillDownloading:
            String(localized: "Книга ещё загружается из iCloud — попробуйте чуть позже.")
        }
    }
}

extension LibraryStore {
    /// Возвращает файл выгруженной книги из облака: копирует его в `destination`.
    /// Ставит синхронизация — она знает, где лежит папка в iCloud Drive.
    public typealias CloudRestorer = @Sendable (_ record: BookRecord, _ destination: URL) async throws -> Void

    private static let restorer = RestorerBox()

    /// Второй источник — общая полка (ADR-081): книга с неё, убранная с устройства,
    /// возвращается из `books/` общей папки, если в папке синхронизации её нет.
    private static let familyRestorer = RestorerBox()

    public static func setCloudRestorer(_ restorer: CloudRestorer?) {
        self.restorer.set(restorer)
    }

    public static func setFamilyRestorer(_ restorer: CloudRestorer?) {
        familyRestorer.set(restorer)
    }

    // MARK: - Место

    public func storageUsage() async -> StorageUsage {
        await load()
        var usage = StorageUsage()
        let manager = FileManager.default
        for record in records {
            let directory = bookDirectory(record.id)
            let all = Self.allocatedSize(of: directory)
            let file = record.isOffloaded ? 0 : Self.allocatedSize(of: directory.appendingPathComponent(record.fileName))
            usage.books.append(StorageUsage.Book(
                id: record.id, title: record.title, authorLine: record.authorLine, format: record.format,
                fileBytes: file, extraBytes: max(0, all - file), recordedSize: Int64(record.fileSize),
                isOffloaded: record.isOffloaded, openedAt: record.openedAt, isFinished: record.isFinished
            ))
        }
        let names = (try? manager.contentsOfDirectory(atPath: root.path)) ?? []
        for name in names where name != "Books" && name != "Fonts" {
            usage.libraryBytes += Self.allocatedSize(of: root.appendingPathComponent(name))
        }
        // Книги, которых нет в индексе (импорт оборвался), — тоже место.
        let known = Set(records.map(\.id.uuidString))
        let books = root.appendingPathComponent("Books", isDirectory: true)
        for name in (try? manager.contentsOfDirectory(atPath: books.path)) ?? [] where !known.contains(name) {
            usage.libraryBytes += Self.allocatedSize(of: books.appendingPathComponent(name))
        }
        usage.fontBytes = Self.allocatedSize(of: root.appendingPathComponent("Fonts", isDirectory: true))
        (usage.voiceNoteFiles, usage.voiceNoteBytes) = await voiceRecordingUsage()
        for cache in StorageCache.allCases {
            usage.caches[cache] = cache.urls.reduce(0) { $0 + Self.allocatedSize(of: $1) }
        }
        return usage
    }

    /// Сколько места освободит удаление книги: её папка — файл, обложка, заметки.
    /// У выгруженной файла на устройстве нет.
    public func allocatedBytes(of record: BookRecord) -> Int64 {
        Self.allocatedSize(of: bookDirectory(record.id))
    }

    /// Место на диске: файл или папка целиком.
    public static func allocatedSize(of url: URL) -> Int64 {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .totalFileAllocatedSizeKey, .fileAllocatedSizeKey]
        func size(_ url: URL) -> Int64 {
            guard let values = try? url.resourceValues(forKeys: keys), values.isRegularFile == true else { return 0 }
            return Int64(values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? 0)
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return 0 }
        guard isDirectory.boolValue else { return size(url) }
        guard let enumerator = FileManager.default.enumerator(at: url, includingPropertiesForKeys: Array(keys)) else { return 0 }
        var total: Int64 = 0
        for case let item as URL in enumerator { total += size(item) }
        return total
    }

    // MARK: - Выгрузка

    /// Файл уже лежит в облаке — убрать его с устройства. Запись, обложка,
    /// заметки и место чтения остаются.
    public func markOffloaded(bookID: UUID, at date: Date = Date()) async throws {
        await load()
        guard let index = records.firstIndex(where: { $0.id == bookID }), !records[index].isOffloaded else { return }
        let file = bookDirectory(bookID).appendingPathComponent(records[index].fileName)
        try FileManager.default.removeItem(at: file)
        records[index].offloadedAt = date
        try save()
    }

    /// Вернуть файл выгруженной книги на устройство.
    public func restoreOffloaded(bookID: UUID) async throws {
        await load()
        guard let record = records.first(where: { $0.id == bookID }), record.isOffloaded else { return }
        try await ensureLocalFile(record)
    }

    /// Файл книги на месте; у выгруженной — сначала скачать его из облака.
    func ensureLocalFile(_ record: BookRecord) async throws {
        let file = bookDirectory(record.id).appendingPathComponent(record.fileName)
        guard !FileManager.default.fileExists(atPath: file.path) else { return }
        await load()
        // Запись могла устареть: смотрим свежую.
        guard let current = records.first(where: { $0.id == record.id }), current.isOffloaded else { return }
        let restorers = [Self.restorer.get(), Self.familyRestorer.get()].compactMap { $0 }
        guard !restorers.isEmpty else { throw StorageError.noCloud }
        try FileManager.default.createDirectory(at: bookDirectory(record.id), withIntermediateDirectories: true)
        var lastError: Error = StorageError.noCloud
        var restored = false
        for restorer in restorers where !restored {
            do {
                try await restorer(current, file)
                restored = true
            } catch {
                lastError = error
            }
        }
        guard restored else { throw lastError }
        guard let index = records.firstIndex(where: { $0.id == record.id }) else { return }
        records[index].offloadedAt = nil
        try save()
    }
}

private final class RestorerBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: LibraryStore.CloudRestorer?

    func set(_ value: LibraryStore.CloudRestorer?) {
        lock.withLock { self.value = value }
    }

    func get() -> LibraryStore.CloudRestorer? {
        lock.withLock { value }
    }
}
