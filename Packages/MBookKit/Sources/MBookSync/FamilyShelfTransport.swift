import Foundation
import MBookLibrary

/// Где лежит общая полка (ADR-081). Сейчас — общая папка iCloud Drive или Dropbox,
/// которую видят несколько Apple ID; интерфейс не знает, что это папка.
public protocol FamilyShelfTransport: Sendable {
    /// Участники, у которых есть `member.json`.
    func members() async -> [FamilyMember]
    func publish(_ member: FamilyMember) async throws
    /// Полки всех участников по id: что положили и что убрали.
    func shelves() async -> [String: FamilyMemberShelf]
    func publish(_ shelf: FamilyMemberShelf, for memberID: String) async throws
    /// Копии устройств участника для книги — тот же `BookSyncState`, что в ADR-027.
    func states(member memberID: String, bookHash: String) async throws -> [BookSyncState]
    /// Свои копии — как транспорт ADR-027, но с фильтром приватности на записи.
    func memberTransport(_ memberID: String, privacy: FamilyPrivacy) -> any SyncTransport
    /// Файл книги, если он уже на устройстве; заглушку iCloud заказываем на загрузку.
    func bookFile(_ book: FamilyShelfBook) async -> URL?
    /// Положить файл книги: только новый файл, существующий не трогается.
    func putBookFile(_ file: URL, named fileName: String) async throws
    func putCover(_ data: Data, hash: String) async throws
    func cover(hash: String) async -> Data?
    /// Убрать файл книги и обложку — когда книгу убирают с полки для всех.
    func removeBookFiles(hash: String) async throws
}

/// Общая полка в папке:
///
///     <папка>/books/<хеш>.<расширение>          файлы книг (и <хеш>.cover — обложки)
///     <папка>/members/<id>/member.json          имя и цвет участника
///     <папка>/members/<id>/shelf.json           что участник положил и что убрал
///     <папка>/members/<id>/<хеш>/<устройство>.json  копии устройств, как в ADR-027
///
/// Каждый пишет только в свой `members/<id>/` и новые файлы в `books/`, поэтому
/// одновременных записей одного файла нет.
public struct FolderFamilyShelfTransport: FamilyShelfTransport {
    public let root: URL

    public init(root: URL) {
        self.root = root
    }

    var booksDirectory: URL { root.appendingPathComponent("books", isDirectory: true) }
    var membersDirectory: URL { root.appendingPathComponent("members", isDirectory: true) }

    func memberDirectory(_ id: String) -> URL {
        // Id приходит из чужих файлов: имя папки — без разделителей пути.
        let safe = id.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_")
        return membersDirectory.appendingPathComponent(safe == "." || safe == ".." ? "_" : safe, isDirectory: true)
    }

    private var memberIDs: [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: membersDirectory.path)) ?? []
        return names.filter { !$0.hasPrefix(".") }.sorted()
    }

    public func members() async -> [FamilyMember] {
        memberIDs.compactMap { id in
            let url = memberDirectory(id).appendingPathComponent("member.json")
            FamilyFiles.requestDownloadIfStub(url)
            guard let data = FamilyFiles.read(url), let member = try? FamilyFiles.decoder.decode(FamilyMember.self, from: data) else {
                return nil
            }
            // Хозяин — имя папки: полки и копии ищутся по нему же.
            return member.id == id ? member : FamilyMember(id: id, name: member.name, color: member.color, updatedAt: member.updatedAt)
        }
    }

    public func publish(_ member: FamilyMember) async throws {
        try FamilyFiles.write(member, to: memberDirectory(member.id).appendingPathComponent("member.json"))
    }

    public func shelves() async -> [String: FamilyMemberShelf] {
        var result: [String: FamilyMemberShelf] = [:]
        for id in memberIDs {
            let url = memberDirectory(id).appendingPathComponent("shelf.json")
            FamilyFiles.requestDownloadIfStub(url)
            if let data = FamilyFiles.read(url), let shelf = try? FamilyFiles.decoder.decode(FamilyMemberShelf.self, from: data) {
                result[id] = shelf
            }
        }
        return result
    }

    public func publish(_ shelf: FamilyMemberShelf, for memberID: String) async throws {
        try FamilyFiles.write(shelf, to: memberDirectory(memberID).appendingPathComponent("shelf.json"))
    }

    public func states(member memberID: String, bookHash: String) async throws -> [BookSyncState] {
        try await FolderSyncTransport(root: memberDirectory(memberID)).states(for: bookHash)
    }

    public func memberTransport(_ memberID: String, privacy: FamilyPrivacy) -> any SyncTransport {
        FamilyMemberSyncTransport(base: FolderSyncTransport(root: memberDirectory(memberID)), privacy: privacy)
    }

    public func bookFile(_ book: FamilyShelfBook) async -> URL? {
        let url = booksDirectory.appendingPathComponent(book.fileName)
        if FileManager.default.fileExists(atPath: url.path) { return url }
        FamilyFiles.requestDownloadIfStub(url)
        return nil
    }

    public func putBookFile(_ file: URL, named fileName: String) async throws {
        try FileManager.default.createDirectory(at: booksDirectory, withIntermediateDirectories: true)
        let target = booksDirectory.appendingPathComponent(fileName)
        let stub = booksDirectory.appendingPathComponent(".\(fileName).icloud")
        // Тот же файл уже положили (тот же хеш — те же байты): второй раз не копируем.
        if FileManager.default.fileExists(atPath: target.path) || FileManager.default.fileExists(atPath: stub.path) { return }
        var error: NSError?
        var copyError: Error?
        NSFileCoordinator().coordinate(writingItemAt: target, options: .forReplacing, error: &error) { url in
            do { try FileManager.default.copyItem(at: file, to: url) } catch { copyError = error }
        }
        if let error { throw error }
        if let copyError { throw copyError }
    }

    public func putCover(_ data: Data, hash: String) async throws {
        try FileManager.default.createDirectory(at: booksDirectory, withIntermediateDirectories: true)
        let url = booksDirectory.appendingPathComponent("\(hash).cover")
        guard !FileManager.default.fileExists(atPath: url.path) else { return }
        try FamilyFiles.coordinatedWrite(data, to: url)
    }

    public func cover(hash: String) async -> Data? {
        let url = booksDirectory.appendingPathComponent("\(hash).cover")
        FamilyFiles.requestDownloadIfStub(url)
        return FamilyFiles.read(url)
    }

    public func removeBookFiles(hash: String) async throws {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: booksDirectory.path)) ?? []
        for name in names where name.hasPrefix("\(hash).") || name.hasPrefix(".\(hash).") {
            let url = booksDirectory.appendingPathComponent(name)
            var error: NSError?
            NSFileCoordinator().coordinate(writingItemAt: url, options: .forDeleting, error: &error) { url in
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    /// Имя файла книги в `books/`: хеш и расширение исходного файла.
    public static func fileName(hash: String, source: URL) -> String {
        let name = source.lastPathComponent.lowercased()
        let ext = name.hasSuffix(".fb2.zip") ? "fb2.zip" : source.pathExtension.lowercased()
        return ext.isEmpty ? hash : "\(hash).\(ext)"
    }
}

/// Свои копии в `members/<я>/`: как транспорт ADR-027, но в общую папку уходит
/// только то, чем решили делиться (`FamilyShelfMerge.published`).
struct FamilyMemberSyncTransport: SyncTransport {
    let base: FolderSyncTransport
    let privacy: FamilyPrivacy

    func states(for bookHash: String) async throws -> [BookSyncState] {
        try await base.states(for: bookHash)
    }

    func push(_ state: BookSyncState) async throws {
        try await base.push(FamilyShelfMerge.published(state, privacy: privacy))
    }

    // Коллекции, профиль и файлы книг у общей полки свои — через этот транспорт не ходят.
    func libraryStates() async throws -> [LibrarySyncState] { [] }
    func push(_ state: LibrarySyncState) async throws {}
    func profileStates() async throws -> [ProfileState] { [] }
    func push(_ state: ProfileState) async throws {}
    func bookHashes() async throws -> [String] { [] }
    func bookFile(for hash: String) async -> URL? { nil }
    func pushBookFile(_ file: URL, hash: String) async throws {}
}

/// Чтение и запись файлов полки через координатор — как у синхронизации ADR-027,
/// но своими функциями: транспорт синхронизации живёт своей жизнью.
enum FamilyFiles {
    /// Даты — с долями секунды: «убрали» и «положили заново» в одну секунду
    /// должны сравниваться честно. Читаются и даты без долей.
    static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let text = try decoder.singleValueContainer().decode(String.self)
            let precise = ISO8601DateFormatter()
            precise.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = precise.date(from: text) ?? ISO8601DateFormatter().date(from: text) { return date }
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Дата не по ISO 8601: \(text)"))
        }
        return decoder
    }

    static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .custom { date, encoder in
            let precise = ISO8601DateFormatter()
            precise.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            var container = encoder.singleValueContainer()
            try container.encode(precise.string(from: date))
        }
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        return encoder
    }

    static func read(_ url: URL) -> Data? {
        var result: Data?
        var error: NSError?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &error) { url in
            result = try? Data(contentsOf: url)
        }
        return result
    }

    /// Не изменилось — не пишем: iCloud не гоняет файл по сети зря.
    static func write(_ value: some Encodable, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try encoder.encode(value)
        if read(url) == data { return }
        try coordinatedWrite(data, to: url)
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

    /// Файла нет, а заглушка iCloud «.<имя>.icloud» есть — заказать загрузку.
    static func requestDownloadIfStub(_ url: URL) {
        let manager = FileManager.default
        guard !manager.fileExists(atPath: url.path) else { return }
        let stub = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).icloud")
        if manager.fileExists(atPath: stub.path) { try? manager.startDownloadingUbiquitousItem(at: url) }
    }
}
