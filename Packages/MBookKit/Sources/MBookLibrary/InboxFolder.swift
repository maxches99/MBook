import Foundation
import MBookDomain

extension Notification.Name {
    /// Из папки «Входящие» на полку легли книги (ADR-058) — полке обновиться.
    public static let inboxFolderDidImport = Notification.Name("MBookInboxFolderDidImport")
}

/// Папка «Входящие» (ADR-058): что в ней считать новой книгой. Чистые функции
/// над списком файлов — сам проход по папке делает `InboxFolderScanner`.
public enum InboxFolder {
    /// Подпапка для разобранного: её содержимое не смотрим.
    public static var doneFolderName: String { String(localized: "Добавлено") }

    /// Что делать с файлом после импорта.
    public enum AfterImport: String, Sendable, CaseIterable {
        case move, keep
    }

    public struct Entry: Sendable, Equatable {
        /// Имя книги (у заглушки iCloud — без «.» в начале и «.icloud» в конце).
        public var name: String
        public var url: URL
        public var size: Int64
        public var modified: Date
        /// Файл в iCloud ещё не скачан на устройство.
        public var needsDownload: Bool

        public init(name: String, url: URL, size: Int64, modified: Date, needsDownload: Bool = false) {
            self.name = name
            self.url = url
            self.size = size
            self.modified = modified
            self.needsDownload = needsDownload
        }

        /// Отпечаток версии файла: имя то же, а содержимое сменилось — снова новый.
        public var fingerprint: String { "\(size)-\(Int64(modified.timeIntervalSince1970))" }
    }

    /// Заглушка iCloud старого образца: «.Война и мир.fb2.icloud» → «Война и мир.fb2».
    public static func placeholderName(_ name: String) -> String? {
        guard name.hasPrefix("."), name.hasSuffix(".icloud"), name.count > ".x.icloud".count - 1 else { return nil }
        let inner = String(name.dropFirst().dropLast(".icloud".count))
        return inner.isEmpty ? nil : inner
    }

    /// Файл книги верхнего уровня: не скрытый, не временный, формат читалки.
    public static func isCandidate(name: String) -> Bool {
        guard !name.hasPrefix("."), !name.hasPrefix("~$"), name != doneFolderName else { return false }
        // Недокачанное браузером и Finder'ом.
        let lower = name.lowercased()
        for suffix in [".download", ".crdownload", ".part", ".partial", ".tmp"] where lower.hasSuffix(suffix) { return false }
        return BookFormat.isBookFile(URL(fileURLWithPath: name))
    }

    /// Что лежит в папке. Подпапки не смотрим: там «Добавлено» и чужие вещи.
    public static func entries(in folder: URL, fileManager: FileManager = .default) -> [Entry] {
        let keys: [URLResourceKey] = [
            .isRegularFileKey, .fileSizeKey, .contentModificationDateKey,
            .ubiquitousItemDownloadingStatusKey, .isUbiquitousItemKey,
        ]
        guard let items = try? fileManager.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys, options: []) else { return [] }
        var result: [Entry] = []
        for item in items {
            let raw = item.lastPathComponent
            let values = try? item.resourceValues(forKeys: Set(keys))
            if let real = placeholderName(raw) {
                guard isCandidate(name: real) else { continue }
                result.append(Entry(
                    name: real, url: folder.appendingPathComponent(real), size: 0,
                    modified: values?.contentModificationDate ?? .distantPast, needsDownload: true
                ))
                continue
            }
            guard values?.isRegularFile == true, isCandidate(name: raw) else { continue }
            var needsDownload = false
            if values?.isUbiquitousItem == true, let status = values?.ubiquitousItemDownloadingStatus {
                needsDownload = status == .notDownloaded
            }
            result.append(Entry(
                name: raw, url: item, size: Int64(values?.fileSize ?? 0),
                modified: values?.contentModificationDate ?? .distantPast, needsDownload: needsDownload
            ))
        }
        // Заглушка и настоящий файл сразу (скачивается) — берём настоящий.
        var byName: [String: Entry] = [:]
        for entry in result where byName[entry.name] == nil || byName[entry.name]?.needsDownload == true {
            byName[entry.name] = entry
        }
        return byName.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// Новые: этой версии файла ещё не разбирали.
    public static func pending(_ entries: [Entry], processed: [String: String]) -> [Entry] {
        entries.filter { entry in entry.needsDownload || processed[entry.name] != entry.fingerprint }
    }

    /// Куда переложить файл в «Добавлено», не затирая уже лежащий там: «Книга 2.epub».
    public static func destination(for name: String, in folder: URL, exists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }) -> URL {
        let first = folder.appendingPathComponent(name)
        guard exists(first) else { return first }
        let url = URL(fileURLWithPath: name)
        var ext = url.pathExtension
        let inner = url.deletingPathExtension().pathExtension
        if !inner.isEmpty, BookFormat.fileExtensions.contains(inner.lowercased()) { ext = "\(inner).\(ext)" }
        let stem = ext.isEmpty ? name : String(name.dropLast(ext.count + 1))
        var index = 2
        while true {
            let candidate = folder.appendingPathComponent(ext.isEmpty ? "\(stem) \(index)" : "\(stem) \(index).\(ext)")
            if !exists(candidate) { return candidate }
            index += 1
        }
    }
}

/// Файл ещё пишется, пока его размер и дата меняются: берём только тот, что
/// не менялся `interval` секунд между двумя проверками.
public struct SizeStabilityTracker: Sendable {
    public let interval: TimeInterval
    private var seen: [String: (fingerprint: String, since: Date)] = [:]

    public init(interval: TimeInterval) {
        self.interval = interval
    }

    /// Отметить наблюдение; true — файл стоит без изменений не меньше `interval`.
    public mutating func isStable(_ entry: InboxFolder.Entry, now: Date) -> Bool {
        guard !entry.needsDownload else {
            seen[entry.name] = nil
            return false
        }
        if let previous = seen[entry.name], previous.fingerprint == entry.fingerprint {
            return now.timeIntervalSince(previous.since) >= interval
        }
        seen[entry.name] = (entry.fingerprint, now)
        return interval <= 0
    }

    /// Файлы, которых в папке больше нет, забываем.
    public mutating func keep(only names: Set<String>) {
        seen = seen.filter { names.contains($0.key) }
    }

    public mutating func forget(_ name: String) {
        seen[name] = nil
    }
}

/// Проход по папке «Входящие»: новые файлы книг — в `LibraryStore.importBook`,
/// потом — в «Добавлено» или остаются, как выбрано. Что уже разобрано, помнит
/// файл состояния: имя → отпечаток версии.
public actor InboxFolderScanner {
    public struct Report: Sendable, Equatable {
        public var imported: [String] = []
        public var duplicates: [String] = []
        public var failed: [String: String] = [:]
        /// Файлы, которые ещё пишутся или качаются из iCloud: проверить позже.
        public var waiting: [String] = []

        public init() {}

        public var isEmpty: Bool { imported.isEmpty && duplicates.isEmpty && failed.isEmpty }
    }

    private let store: LibraryStore
    private let stateURL: URL
    private let now: @Sendable () -> Date
    private var tracker: SizeStabilityTracker
    private var processed: [String: String]

    public init(
        store: LibraryStore,
        stabilityInterval: TimeInterval = 5,
        stateURL: URL = LibraryStore.defaultRoot().appendingPathComponent("inbox-folder.json"),
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.store = store
        self.stateURL = stateURL
        self.now = now
        tracker = SizeStabilityTracker(interval: stabilityInterval)
        processed = (try? JSONDecoder().decode([String: String].self, from: Data(contentsOf: stateURL))) ?? [:]
    }

    /// Папку сменили — прежняя память ни к чему.
    public func reset() {
        processed = [:]
        tracker = SizeStabilityTracker(interval: tracker.interval)
        try? FileManager.default.removeItem(at: stateURL)
    }

    /// Доступ к папке (security-scoped) открывает вызывающий.
    public func scan(folder: URL, afterImport: InboxFolder.AfterImport) async -> Report {
        var report = Report()
        let entries = InboxFolder.entries(in: folder)
        let names = Set(entries.map(\.name))
        tracker.keep(only: names)
        // Разобранное и уже удалённое из папки забываем, чтобы файл не рос.
        let before = processed.count
        processed = processed.filter { names.contains($0.key) }
        var changed = processed.count != before

        for entry in InboxFolder.pending(entries, processed: processed) {
            if entry.needsDownload {
                // iCloud: заказать загрузку и подождать следующей проверки.
                try? FileManager.default.startDownloadingUbiquitousItem(at: entry.url)
                report.waiting.append(entry.name)
                continue
            }
            guard tracker.isStable(entry, now: now()) else {
                report.waiting.append(entry.name)
                continue
            }
            tracker.forget(entry.name)
            let outcome = await importEntry(entry)
            switch outcome {
            case .success(.imported): report.imported.append(entry.name)
            case .success(.duplicate): report.duplicates.append(entry.name)
            case .failure(let error): report.failed[entry.name] = error.localizedDescription
            }
            // Импортированное — в «Добавлено», если так выбрано; ошибку оставляем
            // на месте, но не повторяем, пока файл не сменится.
            if case .success = outcome, afterImport == .move, moveToDone(entry, in: folder) {
                processed[entry.name] = nil
            } else {
                processed[entry.name] = entry.fingerprint
            }
            changed = true
        }
        if changed { saveState() }
        return report
    }

    private enum Imported { case imported, duplicate }

    private func importEntry(_ entry: InboxFolder.Entry) async -> Result<Imported, Error> {
        // Читаем под координатором: iCloud не подменит файл посреди чтения.
        // Копия (на APFS — клон, мгновенно) импортируется уже без координатора.
        let temporary = FileManager.default.temporaryDirectory
            .appendingPathComponent("inbox-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temporary) }
        do {
            try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
            let copy = temporary.appendingPathComponent(entry.name)
            try Self.coordinatedCopy(from: entry.url, to: copy)
            switch try await store.importBook(from: copy) {
            case .imported: return .success(.imported)
            case .duplicate: return .success(.duplicate)
            }
        } catch {
            return .failure(error)
        }
    }

    private static func coordinatedCopy(from source: URL, to target: URL) throws {
        var coordinationError: NSError?
        var copyError: Error?
        NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: source, options: [.withoutChanges], error: &coordinationError) { url in
            do { try FileManager.default.copyItem(at: url, to: target) } catch { copyError = error }
        }
        if let error = coordinationError ?? copyError { throw error }
    }

    private func moveToDone(_ entry: InboxFolder.Entry, in folder: URL) -> Bool {
        let done = folder.appendingPathComponent(InboxFolder.doneFolderName, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: done, withIntermediateDirectories: true)
        } catch {
            return false
        }
        let target = InboxFolder.destination(for: entry.name, in: done)
        var coordinationError: NSError?
        var moveError: Error?
        NSFileCoordinator(filePresenter: nil).coordinate(
            writingItemAt: entry.url, options: .forMoving, writingItemAt: target, options: .forReplacing, error: &coordinationError
        ) { from, to in
            do { try FileManager.default.moveItem(at: from, to: to) } catch { moveError = error }
        }
        return coordinationError == nil && moveError == nil
    }

    private func saveState() {
        try? FileManager.default.createDirectory(at: stateURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(processed).write(to: stateURL, options: .atomic)
    }
}
