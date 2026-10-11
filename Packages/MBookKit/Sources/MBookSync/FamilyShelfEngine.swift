import Foundation
import MBookDomain
import MBookLibrary

public enum FamilyShelfError: LocalizedError {
    case folderUnavailable
    case audiobook
    case notOnShelf
    case stillDownloading

    public var errorDescription: String? {
        switch self {
        case .folderUnavailable: String(localized: "Папка общей полки недоступна — выберите её заново в настройках.")
        case .audiobook: String(localized: "Аудиокниги на общую полку не кладутся.")
        case .notOnShelf: String(localized: "Этой книги на общей полке уже нет.")
        case .stillDownloading: String(localized: "Книга ещё загружается из общей папки — попробуйте чуть позже.")
        }
    }
}

/// Общая семейная полка (ADR-081): книги в `books/`, у каждого участника — свои
/// места чтения и цитаты в `members/<id>/`. Книга с полки, открытая здесь, ложится в
/// библиотеку обычной записью (локальная копия); её место и цитаты уходят в свой
/// `members/<я>/` — тем же проходом, что синхронизация ADR-027, с фильтром приватности.
public actor FamilyShelfEngine {
    /// Что видно на полке.
    public struct Snapshot: Sendable, Equatable {
        public var members: [FamilyMember]
        public var entries: [FamilyShelfEntry]
        /// Кто где читает, по хешу книги; свой — по своей библиотеке.
        public var readers: [String: [FamilyReader]]
        /// Книги полки, которые уже есть в библиотеке: хеш → id записи.
        public var local: [String: UUID]

        public init(members: [FamilyMember] = [], entries: [FamilyShelfEntry] = [],
                    readers: [String: [FamilyReader]] = [:], local: [String: UUID] = [:]) {
            self.members = members
            self.entries = entries
            self.readers = readers
            self.local = local
        }

        public func member(_ id: String) -> FamilyMember? { members.first { $0.id == id } }
    }

    public struct Report: Sendable, Equatable {
        public var books = 0
        public var updated = 0
        public var failures: [String] = []

        public init() {}
    }

    private let store: LibraryStore
    private let transport: any FamilyShelfTransport
    private let me: FamilyMember
    private let device: SyncDevice
    private let privacy: FamilyPrivacy
    /// Чья полка — для постоянных id слоёв чужих цитат.
    private let shelfID: String

    public init(store: LibraryStore, transport: any FamilyShelfTransport, me: FamilyMember, device: SyncDevice,
                privacy: FamilyPrivacy = FamilyPrivacy(), shelfID: String = "family") {
        self.store = store
        self.transport = transport
        self.me = me
        self.device = device
        self.privacy = privacy
        self.shelfID = shelfID
    }

    // MARK: - Полка

    public func snapshot() async -> Snapshot {
        var members = await transport.members()
        if !members.contains(where: { $0.id == me.id }) { members.append(me) }
        let entries = FamilyShelfMerge.entries(await transport.shelves())
        let books = await store.books()
        let byHash = Dictionary(books.map { ($0.contentHash, $0) }, uniquingKeysWith: { first, _ in first })
        var readers: [String: [FamilyReader]] = [:]
        for entry in entries {
            var list: [FamilyReader] = []
            for member in members {
                if member.id == me.id, let record = byHash[entry.book.hash] {
                    // Своё место — по своей библиотеке: оно свежее любой копии в папке.
                    if record.locator != nil {
                        list.append(FamilyReader(memberID: me.id, progression: record.progression,
                                                 updatedAt: record.progressUpdatedAt ?? record.openedAt ?? record.addedAt))
                    }
                    continue
                }
                let states = (try? await transport.states(member: member.id, bookHash: entry.book.hash)) ?? []
                if let reader = FamilyShelfMerge.reader(member.id, states: states) { list.append(reader) }
            }
            if !list.isEmpty { readers[entry.book.hash] = list.sorted { $0.updatedAt > $1.updatedAt } }
        }
        let local = Dictionary(entries.compactMap { entry in byHash[entry.book.hash].map { (entry.book.hash, $0.id) } },
                               uniquingKeysWith: { first, _ in first })
        return Snapshot(members: members.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending },
                        entries: entries, readers: readers, local: local)
    }

    /// Положить книгу на полку: копия файла в `books/`, запись — в свою полку.
    @discardableResult
    public func put(_ record: BookRecord) async throws -> FamilyShelfBook {
        guard record.format != .audio else { throw FamilyShelfError.audiobook }
        let shelves = await transport.shelves()
        if let alive = FamilyShelfMerge.entries(shelves).first(where: { $0.book.hash == record.contentHash }) {
            return alive.book
        }
        if record.isOffloaded { try await store.restoreOffloaded(bookID: record.id) }
        let file = await store.fileURL(for: record)
        let name = FolderFamilyShelfTransport.fileName(hash: record.contentHash, source: file)
        try await transport.putBookFile(file, named: name)
        if let cover = await store.coverData(for: record) { try? await transport.putCover(cover, hash: record.contentHash) }
        let book = FamilyShelfBook(hash: record.contentHash, title: record.title, authors: record.authors,
                                   fileName: name, fileSize: record.fileSize, addedAt: Date())
        var own = shelves[me.id] ?? FamilyMemberShelf()
        own.added.removeAll { $0.hash == book.hash }
        own.added.append(book)
        try await transport.publish(own, for: me.id)
        return book
    }

    /// Убрать книгу с полки для всех: метка удаления в своей полке и файл из `books/`.
    /// Своя копия в библиотеке остаётся — она ваша; слои чужих цитат к ней — уходят.
    public func remove(hash: String, at date: Date = Date()) async throws {
        var own = await transport.shelves()[me.id] ?? FamilyMemberShelf()
        own.added.removeAll { $0.hash == hash }
        own.removed[hash] = date
        try await transport.publish(own, for: me.id)
        try await transport.removeBookFiles(hash: hash)
        if let record = await store.books().first(where: { $0.contentHash == hash }) {
            try await removeFamilyLayers(bookID: record.id)
        }
    }

    /// Книга с полки — в библиотеку (если её там ещё нет): файл из `books/`, заглушку
    /// iCloud заказываем и ждём до `timeout`.
    public func open(_ entry: FamilyShelfEntry, timeout: Duration = .seconds(90)) async throws -> BookRecord {
        if let local = await store.books().first(where: { $0.contentHash == entry.book.hash }) { return local }
        let file = try await waitForFile(entry.book, timeout: timeout)
        // Как есть, без распаковки: хеш должен совпасть с тем, под которым книга на полке.
        switch try await store.importBook(from: file, unpack: false, announce: false) {
        case .imported(let record), .duplicate(let record):
            _ = try? await sync(record)
            return record
        }
    }

    /// Вернуть файл книги, убранной с устройства (ADR-069), из `books/`.
    public func restore(hash: String, to destination: URL, timeout: Duration = .seconds(90)) async throws {
        let shelves = await transport.shelves()
        // Даже убранную с полки книгу можно вернуть, пока файл ещё в папке.
        let book = FamilyShelfMerge.entries(shelves).first { $0.book.hash == hash }?.book
            ?? shelves.values.flatMap(\.added).first { $0.hash == hash }
        guard let book else { throw FamilyShelfError.notOnShelf }
        let file = try await waitForFile(book, timeout: timeout)
        var error: NSError?
        var copyError: Error?
        NSFileCoordinator().coordinate(readingItemAt: file, options: [], error: &error) { url in
            do {
                try? FileManager.default.removeItem(at: destination)
                try FileManager.default.copyItem(at: url, to: destination)
            } catch { copyError = error }
        }
        if let error { throw error }
        if let copyError { throw copyError }
    }

    private func waitForFile(_ book: FamilyShelfBook, timeout: Duration) async throws -> URL {
        let deadline = ContinuousClock.now + timeout
        while true {
            if let file = await transport.bookFile(book) { return file }
            guard ContinuousClock.now < deadline else { throw FamilyShelfError.stillDownloading }
            try await Task.sleep(for: .milliseconds(500))
        }
    }

    // MARK: - Проход

    /// Свой `member.json`, места и цитаты книг полки, которые есть в библиотеке, и
    /// слои чужих цитат — если их показ включён.
    public func syncAll() async -> Report {
        var report = Report()
        do { try await transport.publish(me) } catch {
            report.failures.append(error.localizedDescription)
        }
        let entries = FamilyShelfMerge.entries(await transport.shelves())
        let hashes = Set(entries.map(\.book.hash))
        let members = await transport.members().filter { $0.id != me.id }
        for record in await store.books() where hashes.contains(record.contentHash) {
            report.books += 1
            do {
                if try await sync(record) { report.updated += 1 }
                if privacy.showFamilyQuotes {
                    if try await updateLayers(record, members: members) { report.updated += 1 }
                } else {
                    try await removeFamilyLayers(bookID: record.id)
                }
            } catch {
                report.failures.append("\(record.title): \(error.localizedDescription)")
            }
        }
        return report
    }

    /// Одна книга: свои устройства сливаются через `members/<я>/`, как в ADR-027.
    @discardableResult
    public func sync(_ record: BookRecord) async throws -> Bool {
        let engine = SyncEngine(store: store, transport: transport.memberTransport(me.id, privacy: privacy), device: device)
        return try await engine.sync(record)
    }

    /// Слои чужих цитат: по одному на участника, который ими делится. Возвращает,
    /// изменилось ли что-то.
    func updateLayers(_ record: BookRecord, members: [FamilyMember]) async throws -> Bool {
        var layers = await store.layers(for: record.id)
        let before = layers
        for member in members {
            let states = (try? await transport.states(member: member.id, bookHash: record.contentHash)) ?? []
            let annotations = FamilyShelfMerge.annotations(states, spineVersion: record.spineVersion)
            let existing = layers.first { $0.familyMemberID == member.id }
            if annotations.highlights.isEmpty && annotations.bookmarks.isEmpty && annotations.inks.isEmpty {
                layers.removeAll { $0.familyMemberID == member.id }
                continue
            }
            var layer = FamilyShelfMerge.layer(for: member, shelfID: shelfID, annotations: annotations,
                                               at: existing?.importedAt ?? Date())
            layer.isHidden = existing?.isHidden ?? false
            layers.removeAll { $0.id == layer.id || $0.familyMemberID == member.id }
            layers.append(layer)
        }
        guard Set(layers) != Set(before) else { return false }
        try await store.saveLayers(layers, for: record.id)
        return true
    }

    /// Слои общей полки — прочь (показ выключили или книгу убрали с полки).
    public func removeFamilyLayers(bookID: UUID) async throws {
        let layers = await store.layers(for: bookID)
        guard layers.contains(where: { $0.familyMemberID != nil }) else { return }
        try await store.saveLayers(layers.filter { $0.familyMemberID == nil }, for: bookID)
    }

    /// Выключили показ цитат семьи или ушли с полки — убрать её слои у всех книг.
    public static func removeFamilyLayers(in store: LibraryStore) async {
        for record in await store.books() {
            let layers = await store.layers(for: record.id)
            guard layers.contains(where: { $0.familyMemberID != nil }) else { continue }
            try? await store.saveLayers(layers.filter { $0.familyMemberID == nil }, for: record.id)
        }
    }
}
