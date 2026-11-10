import CryptoKit
import Foundation
import MBookDomain
import MBookLibrary
import MBookOPDS

/// Открытая резервная копия: манифест прочитан и сверен с оглавлением архива.
/// Содержимое ещё не тронуто — его сверяет `extract` по SHA-256 каждого файла.
public struct BackupFile: Sendable {
    public let url: URL
    public let manifest: BackupManifest
    let reader: BackupZipReader

    public static func open(_ url: URL) throws -> BackupFile {
        let reader = try BackupZipReader(url: url)
        guard reader.entries[BackupArchive.manifestName] != nil else { throw BackupError.notBackup }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let manifest: BackupManifest
        do {
            manifest = try decoder.decode(BackupManifest.self, from: try reader.data(BackupArchive.manifestName, limit: 64 << 20))
        } catch let error as BackupError {
            throw error
        } catch {
            throw BackupError.notBackup
        }
        guard manifest.kind == BackupManifest.kindValue else { throw BackupError.notBackup }
        guard manifest.format <= BackupManifest.currentFormat else { throw BackupError.newerFormat }
        // Оглавление и манифест — одно и то же множество файлов тех же размеров.
        var listed = Set<String>()
        for entry in manifest.entries {
            guard Self.isSafe(entry.path) else { throw BackupError.damaged(String(localized: "странный путь \(entry.path)")) }
            guard let archived = reader.entries[entry.path] else {
                throw BackupError.damaged(String(localized: "нет файла \(entry.path)"))
            }
            guard archived.size == entry.size else { throw BackupError.damaged(String(localized: "другой размер \(entry.path)")) }
            listed.insert(entry.path)
        }
        if let extra = reader.entries.keys.first(where: { $0 != BackupArchive.manifestName && !listed.contains($0) }) {
            throw BackupError.damaged(String(localized: "лишний файл \(extra)"))
        }
        return BackupFile(url: url, manifest: manifest, reader: reader)
    }

    /// Только внутри `library/` и `settings/`, без «..» и абсолютных путей.
    static func isSafe(_ path: String) -> Bool {
        guard path.hasPrefix(BackupArchive.libraryPrefix) || path == BackupArchive.defaultsName else { return false }
        return !path.split(separator: "/", omittingEmptySubsequences: false).contains { $0 == ".." || $0 == "." || $0.isEmpty }
    }

    var libraryEntries: [BackupManifest.Entry] { manifest.entries.filter { $0.path.hasPrefix(BackupArchive.libraryPrefix) } }

    /// Небольшой JSON из папки данных копии — без распаковки остального.
    func libraryJSON(_ relative: String) -> Data? {
        let path = BackupArchive.libraryPrefix + relative
        guard manifest.entries.contains(where: { $0.path == path }) else { return nil }
        return try? reader.data(path, limit: 64 << 20)
    }

    /// Папку данных копии — в `directory`, со сверкой каждого файла. Возвращает настройки.
    func extract(to directory: URL, progress: (Double) -> Void) throws -> Data? {
        let total = max(1, manifest.totalBytes)
        var done: UInt64 = 0
        for entry in libraryEntries {
            try Task.checkCancellation()
            let relative = String(entry.path.dropFirst(BackupArchive.libraryPrefix.count))
            try reader.extract(entry.path, to: directory.appendingPathComponent(relative), sha256: entry.sha256) { bytes in
                done += UInt64(bytes)
                progress(Double(done) / Double(total))
            }
        }
        guard let entry = manifest.entries.first(where: { $0.path == BackupArchive.defaultsName }) else { return nil }
        let data = try reader.data(entry.path)
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard digest == entry.sha256 else { throw BackupError.damaged(String(localized: "не сходится контрольная сумма настроек")) }
        return data
    }
}

/// Что изменит восстановление — показывается до того, как что-то тронуто.
public struct BackupPreview: Sendable, Equatable {
    /// Сейчас на полке — для «Заменить всё».
    public var currentBooks = 0
    public var currentHighlights = 0
    /// Книги копии, которые уже на полке (тот же файл по SHA-256).
    public var booksMatched = 0
    public var booksNew = 0
    /// Из новых — без файла (копия «только данные» или выгруженные).
    public var booksNewWithoutFile = 0
    /// Убраны здесь как дубликаты (ADR-077) — не вернутся.
    public var booksRemovedHere = 0
    public var highlights = 0
    public var bookmarks = 0
    public var inks = 0
    public var words = 0
    public var sessions = 0
    public var collections = 0
    public var smartShelves = 0
    public var wishlist = 0
    public var catalogs = 0

    public init() {}

    /// Строки «что добавится» при слиянии.
    public var mergeLines: [String] {
        var lines: [String] = []
        if booksNew > 0 { lines.append(String(localized: "Новые книги: \(booksNew)")) }
        if booksNewWithoutFile > 0 { lines.append(String(localized: "Из них без файла: \(booksNewWithoutFile)")) }
        if booksMatched > 0 { lines.append(String(localized: "Уже на полке: \(booksMatched)")) }
        if booksRemovedHere > 0 { lines.append(String(localized: "Убраны здесь как дубликаты, не вернутся: \(booksRemovedHere)")) }
        if highlights > 0 { lines.append(String(localized: "Новые цитаты: \(highlights)")) }
        if bookmarks > 0 { lines.append(String(localized: "Новые закладки: \(bookmarks)")) }
        if inks > 0 { lines.append(String(localized: "Новые рукописные заметки: \(inks)")) }
        if words > 0 { lines.append(String(localized: "Новые слова: \(words)")) }
        if sessions > 0 { lines.append(String(localized: "Новые сессии чтения: \(sessions)")) }
        if collections > 0 { lines.append(String(localized: "Новые коллекции: \(collections)")) }
        if smartShelves > 0 { lines.append(String(localized: "Новые умные полки: \(smartShelves)")) }
        if wishlist > 0 { lines.append(String(localized: "Новое в «Хочу прочитать»: \(wishlist)")) }
        if catalogs > 0 { lines.append(String(localized: "Новые каталоги OPDS: \(catalogs)")) }
        return lines
    }
}

/// Итог восстановления.
public struct BackupRestoreReport: Sendable {
    public var lines: [String] = []
    /// Настройки из копии (plist) — их ставит приложение: UserDefaults — его.
    /// При слиянии — nil: настройки не сливаются, а затирают друг друга.
    public var settings: Data?

    public init() {}
}

public enum BackupRestore {
    // MARK: - Предпросмотр

    public static func preview(_ file: BackupFile, library: LibraryStore, profile: ProfileStores?) async -> BackupPreview {
        var preview = BackupPreview()
        let live = await library.books()
        preview.currentBooks = live.count
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let records = file.libraryJSON("library.json").flatMap { try? decoder.decode([BookRecord].self, from: $0) } ?? []
        let liveByHash = Dictionary(live.map { ($0.contentHash, $0) }, uniquingKeysWith: { a, _ in a })
        let removed = await library.removedBookHashes()
        for record in live { preview.currentHighlights += await library.annotations(for: record.id).highlights.count }

        for record in records {
            let theirs = file.libraryJSON("Books/\(record.id.uuidString)/annotations.json")
                .flatMap { try? decoder.decode(BookAnnotations.self, from: $0) } ?? BookAnnotations()
            var mine = BookAnnotations()
            if let match = liveByHash[record.contentHash] {
                preview.booksMatched += 1
                mine = await library.annotations(for: match.id)
            } else if removed[record.contentHash] != nil {
                preview.booksRemovedHere += 1
                continue
            } else {
                preview.booksNew += 1
            }
            preview.highlights += Set(theirs.highlights.map(\.id)).subtracting(mine.highlights.map(\.id)).count
            preview.bookmarks += Set(theirs.bookmarks.map(\.id)).subtracting(mine.bookmarks.map(\.id)).count
            preview.inks += Set(theirs.inks.map(\.id)).subtracting(mine.inks.map(\.id)).count
            preview.words += Set(theirs.words.map(\.id)).subtracting(mine.words.map(\.id)).count
        }
        preview.booksNewWithoutFile = records.filter { record in
            liveByHash[record.contentHash] == nil && removed[record.contentHash] == nil && !hasBookFile(record, in: file)
        }.count

        preview.sessions = newIDs(file.libraryJSON("reading-stats.json"), known: await library.readingSessions().map(\.id))
        preview.collections = newIDs(file.libraryJSON("collections.json"), known: await library.collections().map(\.id))
        preview.smartShelves = newIDs(file.libraryJSON("smart-collections.json"), known: await library.smartCollections().map(\.id))
        preview.wishlist = newIDs(file.libraryJSON("wishlist.json"), known: await library.wishlist().map(\.id))
        if let profile {
            preview.catalogs = newIDs(file.libraryJSON("catalogs.json"), known: await profile.catalogs.catalogs().map(\.id))
        }
        return preview
    }

    static func hasBookFile(_ record: BookRecord, in file: BackupFile) -> Bool {
        let path = BackupArchive.libraryPrefix + "Books/\(record.id.uuidString)/\(record.fileName)"
        return file.manifest.entries.contains { $0.path == path || $0.path.hasPrefix(path + "/") }
    }

    /// Сколько записей списка (массив объектов с `id`) не знает это устройство.
    static func newIDs(_ data: Data?, known: [UUID]) -> Int {
        guard let data, let list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return 0 }
        let knownIDs = Set(known.map { $0.uuidString.uppercased() })
        return list.compactMap { ($0["id"] as? String)?.uppercased() }.filter { !knownIDs.contains($0) }.count
    }

    // MARK: - Заменить всё

    /// Копия становится библиотекой: распаковка и сверка — в соседнюю папку, потом
    /// подмена папок. Сломалось или отменили до подмены — прежняя библиотека не
    /// тронута; не встала новая — прежняя возвращается на место.
    public static func replaceAll(
        from file: BackupFile, library: LibraryStore, profile: ProfileStores?, now: Date = Date(),
        progress: @Sendable (Double) -> Void = { _ in }
    ) async throws -> BackupRestoreReport {
        let root = library.directory
        let parent = root.deletingLastPathComponent()
        let staging = parent.appendingPathComponent("MBook-restore-\(UUID().uuidString)", isDirectory: true)
        let manager = FileManager.default
        try checkSpace(for: file.manifest.totalBytes, at: parent)
        var report = BackupRestoreReport()
        do {
            try manager.createDirectory(at: staging, withIntermediateDirectories: true)
            report.settings = try file.extract(to: staging) { progress($0 * 0.95) }
            try Task.checkCancellation()
            let offloaded = try await LibraryStore(root: staging).markMissingFilesOffloaded(at: now)
            // Служебное этого устройства остаётся своим.
            for name in BackupPlan.skippedTop where name != "Incoming" {
                let source = root.appendingPathComponent(name)
                guard manager.fileExists(atPath: source.path) else { continue }
                try? manager.copyItem(at: source, to: staging.appendingPathComponent(name))
            }
            try Task.checkCancellation()
            try swap(root: root, with: staging)
            report.lines = file.manifest.counts.lines
            if offloaded > 0 {
                report.lines.append(String(localized: "Книги без файла: \(offloaded) — откроются, когда их файл вернётся (из iCloud или добавленный заново)."))
            }
        } catch {
            try? manager.removeItem(at: staging)
            throw error
        }
        if let profile { await profile.dropCaches() } else { await library.reloadFromDisk() }
        progress(1)
        return report
    }

    /// Подмена папок. Прежняя уходит в сторону и удаляется, только когда новая встала.
    static func swap(root: URL, with staging: URL) throws {
        let manager = FileManager.default
        let aside = root.deletingLastPathComponent().appendingPathComponent("MBook-replaced-\(UUID().uuidString)", isDirectory: true)
        let hadRoot = manager.fileExists(atPath: root.path)
        if hadRoot { try manager.moveItem(at: root, to: aside) }
        do {
            // Что-то успело записать файл в пустое место (сессия чтения) — не мешает.
            if manager.fileExists(atPath: root.path) { try manager.removeItem(at: root) }
            try manager.moveItem(at: staging, to: root)
        } catch {
            if hadRoot {
                try? manager.removeItem(at: root)
                try? manager.moveItem(at: aside, to: root)
            }
            throw BackupError.failed(error.localizedDescription)
        }
        try? manager.removeItem(at: aside)
    }

    // MARK: - Объединить

    /// Копия как ещё одно устройство синхронизации (ADR-027, ADR-074): книги — по SHA-256
    /// файла, заметки, место, оценки, коллекции, «Хочу прочитать», профиль — тем же
    /// слиянием с метками удаления. Перед слиянием — снимок папки (клон на APFS): что-то
    /// сломалось или отменили — снимок возвращается на место.
    public static func merge(
        from file: BackupFile, library: LibraryStore, profile: ProfileStores?, device: SyncDevice, now: Date = Date(),
        progress: @Sendable (Double) -> Void = { _ in }
    ) async throws -> BackupRestoreReport {
        let root = library.directory
        let parent = root.deletingLastPathComponent()
        let manager = FileManager.default
        try checkSpace(for: file.manifest.totalBytes, at: parent)
        let staging = parent.appendingPathComponent("MBook-restore-\(UUID().uuidString)", isDirectory: true)
        let snapshot = parent.appendingPathComponent("MBook-before-merge-\(UUID().uuidString)", isDirectory: true)
        defer { try? manager.removeItem(at: staging) }
        try manager.createDirectory(at: staging, withIntermediateDirectories: true)
        _ = try file.extract(to: staging) { progress($0 * 0.7) }
        try Task.checkCancellation()

        if manager.fileExists(atPath: root.path) { try manager.copyItem(at: root, to: snapshot) }
        do {
            let report = try await performMerge(staging: staging, file: file, library: library, profile: profile, device: device, now: now)
            try? manager.removeItem(at: snapshot)
            progress(1)
            return report
        } catch {
            if manager.fileExists(atPath: snapshot.path) {
                try? manager.removeItem(at: root)
                try? manager.moveItem(at: snapshot, to: root)
            }
            if let profile { await profile.dropCaches() } else { await library.reloadFromDisk() }
            if error is CancellationError { throw error }
            if let error = error as? BackupError { throw error }
            throw BackupError.failed(error.localizedDescription)
        }
    }

    private static func performMerge(
        staging: URL, file: BackupFile, library: LibraryStore, profile: ProfileStores?, device: SyncDevice, now: Date
    ) async throws -> BackupRestoreReport {
        let staged = LibraryStore(root: staging)
        let stagedBooks = await staged.books()
        let removed = await library.removedBookHashes()
        var liveByHash = Dictionary(await library.books().map { ($0.contentHash, $0) }, uniquingKeysWith: { a, _ in a })
        var report = BackupRestoreReport()
        var added = 0, addedWithoutFile = 0, matched = 0, recordingsAdded = 0

        // Книги, которых здесь нет, — записью целиком, с папкой.
        for record in stagedBooks {
            try Task.checkCancellation()
            if let live = liveByHash[record.contentHash] {
                matched += 1
                // Слои чужих заметок (ADR-063) не синхронизируются — из копии берутся недостающие.
                let theirs = await staged.layers(for: record.id)
                if !theirs.isEmpty {
                    let mine = await library.layers(for: live.id)
                    let missing = theirs.filter { layer in !mine.contains { $0.id == layer.id } }
                    if !missing.isEmpty { try await library.saveLayers(mine + missing, for: live.id) }
                }
                // Собранное оглавление скана (ADR-113) — из копии, если здесь его нет: с ним
                // приходят и ручные правки, а собрать заново можно, только распознав книгу.
                if await library.autoTOC(for: live.id) == nil, let toc = await staged.autoTOC(for: record.id) {
                    await library.saveAutoTOC(toc, for: live.id)
                }
                // Своя обложка из копии — если здесь обложки нет.
                if !live.hasCover, record.hasCover, let cover = await staged.coverData(for: record) {
                    try await library.setCover(bookID: live.id, data: cover)
                }
                // Записи голосовых заметок (ADR-117) — недостающие по имени файла.
                recordingsAdded += await library.adoptVoiceRecordings(from: staged.voiceNotesFolder(record.id), bookID: live.id)
                continue
            }
            guard removed[record.contentHash] == nil else { continue }
            let adopted = try await library.adoptBook(record, from: staged.directory(forBook: record.id), at: now)
            liveByHash[adopted.contentHash] = adopted
            added += 1
            if adopted.isOffloaded { addedWithoutFile += 1 }
        }

        // Статистика: сессии по id, книга — по хешу.
        let stagedHash = Dictionary(stagedBooks.map { ($0.id, $0.contentHash) }, uniquingKeysWith: { a, _ in a })
        let sessions = await staged.readingSessions().compactMap { session -> ReadingSession? in
            // Бумажная сессия (ADR-119) — у бумажной книги, а та приходит слиянием по id ниже.
            if session.paper != nil { return session }
            guard let hash = stagedHash[session.bookID], let live = liveByHash[hash] else { return nil }
            guard live.id != session.bookID else { return session }
            return ReadingSession(
                id: session.id, bookID: live.id, startedAt: session.startedAt, endedAt: session.endedAt,
                activeSeconds: session.activeSeconds, pagesForward: session.pagesForward, charactersRead: session.charactersRead,
                startProgression: session.startProgression, endProgression: session.endProgression, spans: session.spans,
                rapidSeconds: session.rapidSeconds, aloudSeconds: session.aloudSeconds
            )
        }
        let sessionsAdded = await library.mergeSessions(sessions)

        // Заметки, место, оценки, коллекции, «Хочу прочитать», профиль — слиянием синхронизации.
        let backupDevice = SyncDevice(id: "backup-\(UUID().uuidString)", name: file.manifest.deviceName)
        var bookStates: [String: BookSyncState] = [:]
        for record in stagedBooks {
            bookStates[record.contentHash] = await SyncEngine.bookState(of: record, in: staged, device: backupDevice)
        }
        let libraryState = await SyncEngine.libraryState(of: staged, device: backupDevice)
        var profileState: ProfileState?
        if profile != nil {
            let stagedProfile = ProfileStores(root: staging, library: staged, keychain: KeychainStore(service: "MBook.Backup"))
            profileState = await stagedProfile.snapshot(device: backupDevice)
        }
        let transport = BackupSyncTransport(books: bookStates, library: libraryState, profile: profileState)
        let engine = SyncEngine(store: library, transport: transport, device: device, syncFiles: false, profile: profile)
        var updated = 0
        for record in await library.books() {
            try Task.checkCancellation()
            if try await engine.sync(record) { updated += 1 }
        }
        let collectionsChanged = try await engine.syncCollections()
        let summary = try await engine.syncProfile()
        if summary.changed { ProfileFiles.announce() }

        // Свои шрифты: недостающие по имени файла.
        let fonts = staging.appendingPathComponent("Fonts", isDirectory: true)
        let liveFonts = root(of: library).appendingPathComponent("Fonts", isDirectory: true)
        var fontsAdded = 0
        for name in (try? FileManager.default.contentsOfDirectory(atPath: fonts.path)) ?? [] {
            let target = liveFonts.appendingPathComponent(name)
            guard !FileManager.default.fileExists(atPath: target.path) else { continue }
            try FileManager.default.createDirectory(at: liveFonts, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: fonts.appendingPathComponent(name), to: target)
            fontsAdded += 1
        }

        if added > 0 { report.lines.append(String(localized: "Новые книги: \(added)")) }
        if addedWithoutFile > 0 { report.lines.append(String(localized: "Из них без файла: \(addedWithoutFile)")) }
        if matched > 0 { report.lines.append(String(localized: "Уже были на полке: \(matched)")) }
        if updated > 0 { report.lines.append(String(localized: "Книги с новыми заметками, местом или оценкой: \(updated)")) }
        if sessionsAdded > 0 { report.lines.append(String(localized: "Новые сессии чтения: \(sessionsAdded)")) }
        if collectionsChanged { report.lines.append(String(localized: "Коллекции, полки и «Хочу прочитать» обновлены")) }
        report.lines += summary.lines
        if fontsAdded > 0 { report.lines.append(String(localized: "Свои шрифты: \(fontsAdded)")) }
        if recordingsAdded > 0 { report.lines.append(String(localized: "Записи голоса: \(recordingsAdded)")) }
        return report
    }

    private static func root(of library: LibraryStore) -> URL { library.directory }

    static func checkSpace(for bytes: UInt64, at directory: URL) throws {
        let needed = Int64(bytes) + (32 << 20)
        guard let free = try? directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage, free > 0 else { return }
        if needed > free { throw BackupError.noSpace(needed - free) }
    }
}

/// Копия как устройство синхронизации: отдаёт свои копии, ничего не принимает.
struct BackupSyncTransport: SyncTransport {
    let books: [String: BookSyncState]
    let library: LibrarySyncState
    let profile: ProfileState?

    func states(for bookHash: String) async throws -> [BookSyncState] { books[bookHash].map { [$0] } ?? [] }
    func push(_ state: BookSyncState) async throws {}
    func libraryStates() async throws -> [LibrarySyncState] { [library] }
    func push(_ state: LibrarySyncState) async throws {}
    func profileStates() async throws -> [ProfileState] { profile.map { [$0] } ?? [] }
    func push(_ state: ProfileState) async throws {}
    func bookHashes() async throws -> [String] { Array(books.keys) }
    func bookFile(for hash: String) async -> URL? { nil }
    func pushBookFile(_ file: URL, hash: String) async throws {}
}
