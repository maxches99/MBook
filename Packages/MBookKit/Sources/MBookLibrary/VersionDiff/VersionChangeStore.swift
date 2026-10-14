import Foundation

extension Notification.Name {
    /// У книги появилась (или ушла) сводка «Что изменилось»: userInfo["bookID"] — UUID.
    public static let bookVersionChangesUpdated = Notification.Name("MBookVersionChangesUpdated")
}

/// Что изменилось при последнем обновлении книги (ADR-111) — лежит в папке книги
/// (`Books/<id>/version-changes.json`), потому что прежнего файла уже нет и
/// пересчитать нельзя. Резервная копия ADR-095 берёт папку книги целиком.
public struct BookVersionChanges: Codable, Sendable, Equatable {
    public var diff: VersionDiff
    /// Нарезка, в которой посчитаны смещения: после ручной разметки глав (ADR-085)
    /// или новой нарезки FB2 (ADR-061) пометки уже не на своих местах.
    public var chaptersRevision: UUID?
    public var spineVersion: Int?

    public init(diff: VersionDiff, chaptersRevision: UUID?, spineVersion: Int?) {
        self.diff = diff
        self.chaptersRevision = chaptersRevision
        self.spineVersion = spineVersion
    }

    /// Пометки относятся к этому файлу книги и этой нарезке.
    public func applies(to record: BookRecord) -> Bool {
        diff.newHash == record.contentHash && chaptersRevision == record.chaptersRevision
            && spineVersion == record.spineVersion && diff.format == VersionDiff.currentFormat
    }
}

extension LibraryStore {
    func versionChangesURL(_ id: UUID) -> URL {
        bookDirectory(id).appendingPathComponent("version-changes.json")
    }

    /// Сводка последнего обновления — если она относится к нынешнему файлу книги.
    public func versionChanges(for bookID: UUID) async -> BookVersionChanges? {
        guard let record = await book(id: bookID),
              let data = try? Data(contentsOf: versionChangesURL(bookID)),
              let changes = try? VersionDiffCache.decoder.decode(BookVersionChanges.self, from: data),
              changes.applies(to: record) else { return nil }
        return changes
    }

    /// Запомнить, что изменилось (nil — забыть), для нынешнего файла книги.
    public func setVersionChanges(_ diff: VersionDiff?, for bookID: UUID) async {
        let url = versionChangesURL(bookID)
        if let diff, let record = await book(id: bookID) {
            let changes = BookVersionChanges(diff: diff, chaptersRevision: record.chaptersRevision, spineVersion: record.spineVersion)
            if let data = try? VersionDiffCache.encoder.encode(changes) { try? data.write(to: url, options: .atomic) }
        } else {
            try? FileManager.default.removeItem(at: url)
        }
        let id = bookID
        await MainActor.run {
            NotificationCenter.default.post(name: .bookVersionChangesUpdated, object: nil, userInfo: ["bookID": id])
        }
    }
}

/// Кэш сравнений по паре хешей версий (Caches/version-diffs): сравнение,
/// посчитанное для плашки обновления или листа «новая версия», при самом
/// обновлении не считается второй раз. Чистится системой — это только ускорение.
public enum VersionDiffCache {
    static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    public static func directory() -> URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("version-diffs", isDirectory: true)
    }

    static func url(old: String, new: String, in directory: URL) -> URL {
        directory.appendingPathComponent("\(old.prefix(24))-\(new.prefix(24)).json")
    }

    public static func load(old: String, new: String, in directory: URL = directory()) -> VersionDiff? {
        guard !old.isEmpty, !new.isEmpty,
              let data = try? Data(contentsOf: url(old: old, new: new, in: directory)),
              let diff = try? decoder.decode(VersionDiff.self, from: data),
              diff.format == VersionDiff.currentFormat, diff.oldHash == old, diff.newHash == new else { return nil }
        return diff
    }

    public static func save(_ diff: VersionDiff, in directory: URL = directory()) {
        guard !diff.oldHash.isEmpty, !diff.newHash.isEmpty else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if let data = try? encoder.encode(diff) {
            try? data.write(to: url(old: diff.oldHash, new: diff.newHash, in: directory), options: .atomic)
        }
    }
}

extension LibraryStore {
    /// Книги, у которых лежит сводка последнего обновления (без проверки, к тому ли
    /// она файлу: для пункта меню хватает, лист проверит сам).
    public func booksWithVersionChanges() async -> Set<UUID> {
        await load()
        return Set(records.filter { FileManager.default.fileExists(atPath: versionChangesURL($0.id).path) }.map(\.id))
    }
}
