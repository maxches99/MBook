import Foundation
import MBookDomain
import MBookLibrary

/// Резервная копия всей библиотеки одним файлом `.mbookbackup` (ADR-095): ZIP64 без
/// сжатия, внутри — папка данных приложения как есть (`library/…`), переносимые
/// настройки (`settings/defaults.plist`) и манифест с SHA-256 каждого файла.
public enum BackupArchive {
    public static let fileExtension = "mbookbackup"
    public static let typeIdentifier = "com.maxchesnikov.mbook.backup"
    static let manifestName = "manifest.json"
    static let libraryPrefix = "library/"
    static let defaultsName = "settings/defaults.plist"

    public static func isBackup(_ url: URL) -> Bool { url.pathExtension.lowercased() == fileExtension }
}

public struct BackupManifest: Codable, Sendable, Equatable {
    public static let kindValue = "mbook-backup"
    public static let currentFormat = 1

    public struct Entry: Codable, Sendable, Equatable {
        public var path: String
        public var size: UInt64
        public var sha256: String
    }

    /// Что в копии — для экрана восстановления и сводки.
    public struct Counts: Codable, Sendable, Equatable {
        public var books = 0
        /// Книги, чьи файлы лежат в копии.
        public var bookFiles = 0
        /// Книги, выгруженные в iCloud (ADR-069): в копии — только запись и заметки.
        public var offloaded = 0
        public var highlights = 0
        public var bookmarks = 0
        public var inks = 0
        public var words = 0
        public var sessions = 0
        public var collections = 0
        public var smartShelves = 0
        public var wishlist = 0
        public var history = 0
        public var catalogs = 0
        public var ruleSources = 0
        public var subscriptions = 0
        public var feeds = 0
        public var presets = 0
        public var fonts = 0
        public var settings = 0
        /// Закладки с заметкой голосом и записи голоса (ADR-117). Необязательные: в копиях
        /// прежних версий их нет.
        public var voiceNotes: Int?
        public var voiceRecordings: Int?

        public init() {}
    }

    public var kind: String
    public var format: Int
    public var appVersion: String
    public var createdAt: Date
    public var deviceName: String
    public var deviceID: String
    public var includesBooks: Bool
    public var counts: Counts
    /// Названия выгруженных книг: их файлов нет ни здесь, ни в копии.
    public var offloadedTitles: [String]
    public var entries: [Entry]

    public var totalBytes: UInt64 { entries.reduce(0) { $0 + $1.size } }
}

public enum BackupError: LocalizedError, Equatable {
    case notBackup
    case damaged(String)
    case newerFormat
    case noSpace(Int64)
    case failed(String)

    public var errorDescription: String? {
        switch self {
        case .notBackup:
            String(localized: "Это не резервная копия MBook.")
        case .damaged(let detail):
            String(localized: "Резервная копия повреждена или записана не до конца: \(detail). Ничего не изменено.")
        case .newerFormat:
            String(localized: "Копия сделана более новой версией MBook — обновите приложение.")
        case .noSpace(let bytes):
            String(localized: "Не хватает места: нужно ещё \(bytes.formatted(.byteCount(style: .file))).")
        case .failed(let detail):
            String(localized: "Не получилось: \(detail). Всё осталось как было.")
        }
    }
}

/// Какие настройки приложения едут в копии. Всё из своего домена UserDefaults,
/// кроме привязанного к устройству: закладок на папки (доступ к ним выдан этому
/// устройству), id устройства и состояния синхронизации, служебных отметок и
/// системных ключей (они с большой буквы: Apple…, NS…).
public enum BackupSettings {
    static let deviceKeys: Set<String> = [
        "updates.lastCheck", "benchmark", "benchmarkTransition", "benchmarkTurns", "export.obsidianFolder",
    ]

    public static func isPortable(_ key: String) -> Bool {
        guard let first = key.unicodeScalars.first, CharacterSet.lowercaseLetters.contains(first), first.isASCII else { return false }
        if deviceKeys.contains(key) { return false }
        if key.hasPrefix("sync.") || key.hasPrefix("backup.") { return false }
        if key.lowercased().contains("bookmark") { return false }
        return true
    }

    /// Переносимые настройки домена.
    public static func portable(_ defaults: UserDefaults, domain: String) -> [String: Any] {
        (defaults.persistentDomain(forName: domain) ?? [:]).filter { isPortable($0.key) }
    }

    /// Переносимые настройки домена — plist для копии.
    public static func archive(_ defaults: UserDefaults, domain: String) -> Data? {
        try? PropertyListSerialization.data(fromPropertyList: portable(defaults, domain: domain), format: .binary, options: 0)
    }

    static func decode(_ data: Data) throws -> [String: Any] {
        guard let values = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            throw BackupError.damaged(String(localized: "настройки не читаются"))
        }
        return values
    }

    /// Заменить переносимые настройки содержимым копии: лишние — убрать, из копии — поставить.
    public static func replace(in defaults: UserDefaults, domain: String, with values: [String: Any]) {
        for key in portable(defaults, domain: domain).keys where values[key] == nil { defaults.removeObject(forKey: key) }
        for (key, value) in values where isPortable(key) { defaults.set(value, forKey: key) }
    }
}

/// Что и как класть в копию.
public struct BackupOptions: Sendable {
    /// С файлами книг или «только данные».
    public var includesBooks: Bool
    public var appVersion: String
    public var device: SyncDevice
    /// Переносимые настройки — plist (`BackupSettings.archive`); nil — без настроек.
    public var settings: Data?

    public init(includesBooks: Bool, appVersion: String, device: SyncDevice, settings: Data?) {
        self.includesBooks = includesBooks
        self.appVersion = appVersion
        self.device = device
        self.settings = settings
    }
}

/// Файлы папки данных: что идёт в копию, а что нет.
enum BackupPlan {
    struct Item {
        let source: URL
        let path: String
        let size: UInt64
    }

    /// Не данные, а служебное этого устройства: недокачанное, состояние папки
    /// «Входящие» (она выбрана здесь), исправность источников (наблюдение этой сети).
    static let skippedTop: Set<String> = ["Incoming", "inbox-folder.json", "rule-source-health.json"]

    /// Кэши внутри папки книги: распознанная речь аудиокниги и сверка с текстом —
    /// пересчитываются, как OCR.
    static func isBookCache(_ name: String) -> Bool {
        name == "transcript.json" || (name.hasPrefix("sync-") && name.hasSuffix(".json"))
    }

    static func items(root: URL, records: [BookRecord], includesBooks: Bool) -> [Item] {
        let manager = FileManager.default
        let rootPath = root.standardizedFileURL.resolvingSymlinksInPath().path
        let byID = Dictionary(records.map { ($0.id.uuidString, $0) }, uniquingKeysWith: { a, _ in a })
        guard let enumerator = manager.enumerator(
            at: root, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey], options: []
        ) else { return [] }
        var items: [Item] = []
        for case let url as URL in enumerator {
            let path = url.standardizedFileURL.resolvingSymlinksInPath().path
            guard path.hasPrefix(rootPath + "/") else { continue }
            let relative = String(path.dropFirst(rootPath.count + 1))
            let parts = relative.split(separator: "/").map(String.init)
            guard let top = parts.first else { continue }
            if skippedTop.contains(top) {
                enumerator.skipDescendants()
                continue
            }
            if top == "Books", parts.count >= 2 {
                // Папка книги, которой нет в индексе (импорт оборвался), — не данные.
                guard let record = byID[parts[1]] else {
                    enumerator.skipDescendants()
                    continue
                }
                if parts.count >= 3 {
                    let inside = parts.dropFirst(2).joined(separator: "/")
                    if !includesBooks, inside == record.fileName || inside.hasPrefix(record.fileName + "/") {
                        if parts.count == 3 { enumerator.skipDescendants() }
                        continue
                    }
                    if parts.count == 3, isBookCache(parts[2]) { continue }
                }
            }
            let name = parts.last ?? ""
            if name == ".DS_Store" || name.hasSuffix(".part") || name.hasSuffix(".tmp") { continue }
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values?.isRegularFile == true else { continue }
            items.append(Item(source: url, path: BackupArchive.libraryPrefix + relative, size: UInt64(values?.fileSize ?? 0)))
        }
        return items.sorted { $0.path < $1.path }
    }
}

public enum BackupWriter {
    /// Записать копию в `url`. Пишется во временный файл рядом и встаёт под своим
    /// именем, только когда дописан: оборванная копия не притворяется целой.
    /// `progress` — доля от 0 до 1.
    @discardableResult
    public static func create(
        at url: URL, library: LibraryStore, profile: ProfileStores?, options: BackupOptions, now: Date = Date(),
        progress: @Sendable (Double) -> Void = { _ in }
    ) async throws -> BackupManifest {
        let records = await library.books()
        let root = library.directory
        let items = BackupPlan.items(root: root, records: records, includesBooks: options.includesBooks)
        let settingsData = options.settings
        let settingsCount = try settingsData.map { try BackupSettings.decode($0).count } ?? 0

        let total = items.reduce(UInt64(settingsData?.count ?? 0)) { $0 + $1.size }
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if let free = try? directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage, free > 0, Int64(total) + (8 << 20) > free {
            throw BackupError.noSpace(Int64(total) + (8 << 20) - free)
        }

        var manifest = BackupManifest(
            kind: BackupManifest.kindValue, format: BackupManifest.currentFormat, appVersion: options.appVersion,
            createdAt: now, deviceName: options.device.name, deviceID: options.device.id,
            includesBooks: options.includesBooks, counts: await counts(library: library, records: records, profile: profile, items: items),
            offloadedTitles: records.filter(\.isOffloaded).map(\.title).sorted(), entries: []
        )
        manifest.counts.settings = settingsCount
        manifest.counts.bookFiles = options.includesBooks ? records.filter { !$0.isOffloaded }.count : 0

        let partial = directory.appendingPathComponent(".\(url.lastPathComponent).partial")
        let writer = try BackupZipWriter(url: partial, date: now)
        var done: UInt64 = 0
        do {
            for item in items {
                try Task.checkCancellation()
                // Файл исчез, пока копия писалась (книгу удалили), — пропускаем.
                guard FileManager.default.fileExists(atPath: item.source.path) else { continue }
                let written = try writer.add(file: item.source, name: item.path) { bytes in
                    done += UInt64(bytes)
                    progress(total > 0 ? min(1, Double(done) / Double(total)) : 1)
                }
                manifest.entries.append(.init(path: item.path, size: written.size, sha256: written.sha256))
            }
            if let settingsData {
                let written = try writer.add(data: settingsData, name: BackupArchive.defaultsName)
                manifest.entries.append(.init(path: BackupArchive.defaultsName, size: written.size, sha256: written.sha256))
            }
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            _ = try writer.add(data: try encoder.encode(manifest), name: BackupArchive.manifestName)
            try writer.finish()
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
            try FileManager.default.moveItem(at: partial, to: url)
        } catch {
            writer.abandon()
            try? FileManager.default.removeItem(at: partial)
            throw error
        }
        progress(1)
        return manifest
    }

    /// Имя файла копии: «MBook — резервная копия 2026-10-11 14-05.mbookbackup» —
    /// по имени копии сортируются по дате, и старые из автокопий удаляются по нему.
    public static func fileName(at date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH-mm"
        return namePrefix + formatter.string(from: date) + "." + BackupArchive.fileExtension
    }

    public static var namePrefix: String { String(localized: "MBook — резервная копия ") }

    /// Автокопии: оставить последние `keep`, остальные удалить. Трогаются только файлы
    /// копий MBook с нашим началом имени — чужое в папке не удаляется. Порядок — по имени
    /// (в нём дата), при равных — по дате изменения. Возвращает удалённые.
    @discardableResult
    public static func prune(in folder: URL, keep: Int) -> [URL] {
        let manager = FileManager.default
        let names = (try? manager.contentsOfDirectory(atPath: folder.path)) ?? []
        // Начало имени — на языке интерфейса; сменили язык — прежние копии всё равно наши.
        let prefixes = Set([namePrefix, "MBook — резервная копия ", "MBook — backup "])
        let ours = names.filter {
            name in prefixes.contains { name.hasPrefix($0) } && (name as NSString).pathExtension.lowercased() == BackupArchive.fileExtension
        }
        .sorted { ($0 as NSString).substring(from: prefixLength($0, prefixes)) < ($1 as NSString).substring(from: prefixLength($1, prefixes)) }
        guard ours.count > max(keep, 1) else { return [] }
        var removed: [URL] = []
        for name in ours.prefix(ours.count - max(keep, 1)) {
            let url = folder.appendingPathComponent(name)
            if (try? manager.removeItem(at: url)) != nil { removed.append(url) }
        }
        return removed
    }

    private static func prefixLength(_ name: String, _ prefixes: Set<String>) -> Int {
        (prefixes.first { name.hasPrefix($0) } as NSString?)?.length ?? 0
    }

    static func counts(library: LibraryStore, records: [BookRecord], profile: ProfileStores?, items: [BackupPlan.Item]) async -> BackupManifest.Counts {
        var counts = BackupManifest.Counts()
        counts.books = records.count
        counts.offloaded = records.filter(\.isOffloaded).count
        for record in records {
            let annotations = await library.annotations(for: record.id)
            counts.highlights += annotations.highlights.count
            counts.bookmarks += annotations.bookmarks.count
            let voiced = annotations.bookmarks.filter { $0.voice != nil }.count
            if voiced > 0 { counts.voiceNotes = (counts.voiceNotes ?? 0) + voiced }
            counts.inks += annotations.inks.count
            counts.words += annotations.words.count
        }
        counts.sessions = await library.readingSessions().count
        counts.collections = await library.collections().count
        counts.smartShelves = await library.smartCollections().count
        counts.wishlist = await library.wishlist().count
        counts.history = await library.readingHistory().count
        if let profile {
            counts.catalogs = await profile.catalogs.catalogs().count
            counts.ruleSources = await profile.ruleSources.sources().count
            counts.subscriptions = await profile.subscriptions.all().count
            counts.feeds = await profile.articleFeeds.all().count
            counts.presets = await profile.presets.presets().count
        }
        counts.fonts = items.filter { $0.path.hasPrefix(BackupArchive.libraryPrefix + "Fonts/") }.count
        let recordings = items.filter { $0.path.contains("/voice-notes/") && $0.path.hasSuffix(".m4a") }.count
        if recordings > 0 { counts.voiceRecordings = recordings }
        return counts
    }
}

extension BackupManifest.Counts {
    /// Строки «что в копии» — пустые разделы не показываются.
    public var lines: [String] {
        var lines: [String] = []
        if books > 0 { lines.append(String(localized: "Книги: \(books)")) }
        if bookFiles > 0 { lines.append(String(localized: "Из них с файлами: \(bookFiles)")) }
        if highlights > 0 { lines.append(String(localized: "Цитаты: \(highlights)")) }
        if bookmarks > 0 { lines.append(String(localized: "Закладки: \(bookmarks)")) }
        if let voiceNotes, voiceNotes > 0 { lines.append(String(localized: "Из них с заметкой голосом: \(voiceNotes)")) }
        if let voiceRecordings, voiceRecordings > 0 { lines.append(String(localized: "Записи голоса: \(voiceRecordings)")) }
        if inks > 0 { lines.append(String(localized: "Рукописные заметки: \(inks)")) }
        if words > 0 { lines.append(String(localized: "Слова в словарике: \(words)")) }
        if sessions > 0 { lines.append(String(localized: "Сессии чтения: \(sessions)")) }
        if collections > 0 { lines.append(String(localized: "Коллекции: \(collections)")) }
        if smartShelves > 0 { lines.append(String(localized: "Умные полки: \(smartShelves)")) }
        if wishlist > 0 { lines.append(String(localized: "«Хочу прочитать»: \(wishlist)")) }
        if history > 0 { lines.append(String(localized: "История без файлов: \(history)")) }
        if catalogs > 0 { lines.append(String(localized: "Каталоги OPDS: \(catalogs)")) }
        if ruleSources > 0 { lines.append(String(localized: "Источники по правилам: \(ruleSources)")) }
        if subscriptions > 0 { lines.append(String(localized: "Подписки на разделы: \(subscriptions)")) }
        if feeds > 0 { lines.append(String(localized: "Ленты RSS: \(feeds)")) }
        if presets > 0 { lines.append(String(localized: "Пресеты оформления: \(presets)")) }
        if fonts > 0 { lines.append(String(localized: "Свои шрифты: \(fonts)")) }
        if settings > 0 { lines.append(String(localized: "Настройки: \(settings)")) }
        return lines
    }
}
