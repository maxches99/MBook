import CryptoKit
import Foundation
import MBookDomain
import MBookFormatEPUB
import MBookFormatFB2
import MBookFormats

extension Notification.Name {
    /// Место чтения или цитаты книги изменились здесь: userInfo["bookID"] — UUID.
    public static let libraryBookStateChanged = Notification.Name("MBookLibraryBookStateChanged")
    /// Синхронизация принесла новое для книги: userInfo["bookID"] — UUID.
    /// Открытая читалка перечитывает цитаты и предлагает перейти к месту.
    public static let syncDidUpdateBook = Notification.Name("MBookSyncDidUpdateBook")
    /// Библиотеку восстановили из резервной копии (ADR-095): полке, настройкам читалки
    /// и спискам профиля пора перечитаться.
    public static let libraryDidRestore = Notification.Name("MBookLibraryDidRestore")
}

/// Хранилище библиотеки: файлы книг на диске, индекс — в JSON рядом с ними.
public actor LibraryStore {
    public enum ImportResult: Sendable {
        case imported(BookRecord)
        case duplicate(BookRecord)
    }

    let root: URL
    private let indexURL: URL
    var records: [BookRecord] = []
    private var loaded = false

    public init(root: URL? = nil) {
        let base = root ?? LibraryStore.defaultRoot()
        self.root = base
        indexURL = base.appendingPathComponent("library.json")
    }

    public static func defaultRoot() -> URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return support.appendingPathComponent("MBook", isDirectory: true)
    }

    public func books() async -> [BookRecord] {
        await load()
        return records.sorted { ($0.openedAt ?? $0.addedAt) > ($1.openedAt ?? $1.addedAt) }
    }

    public func book(id: UUID) async -> BookRecord? {
        await load()
        return records.first { $0.id == id }
    }

    // MARK: - Импорт

    /// Архив с одной книгой внутри (`.txt.zip`, `.epub.rar`, FB2.ZIP) ложится на полку
    /// распакованным: хеш — у самой книги, поэтому та же книга без архива — дубликат,
    /// «Поделиться» отдаёт читаемый файл, а синхронизация — тот же файл с тем же хешем.
    /// `unpack: false` — взять файл как есть: так приходят книги с других устройств,
    /// где записи из архивов старых версий хранятся архивом.
    /// `announce: false` — не искать прежнюю версию той же книги (ADR-048): так
    /// приходят книги с других устройств — там уже решили, что их две.
    public func importBook(from url: URL, unpack: Bool = true, announce: Bool = true) async throws -> ImportResult {
        let interval = Trace.signposter.beginInterval("Импорт книги", id: Trace.signposter.makeSignpostID())
        defer { Trace.signposter.endInterval("Импорт книги", interval) }
        await load()

        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }

        // Аудиокнига — файл на сотни мегабайт или папка: в память целиком не читаем.
        if AudiobookSource.isAudiobook(url) { return try await importAudiobook(from: url) }

        let original = try Data(contentsOf: url, options: .mappedIfSafe)
        let originalHash = Self.contentHash(of: original)
        if let existing = records.first(where: { $0.contentHash == originalHash }) {
            return try returnFile(original, to: existing)
        }
        var data = original
        var hash = originalHash
        var bookURL = url
        if unpack, let inner = try ArchivedBook.unwrap(original) {
            data = inner.data
            hash = Self.contentHash(of: data)
            bookURL = url.deletingLastPathComponent().appendingPathComponent(inner.name)
            if let existing = records.first(where: { $0.contentHash == hash }) {
                return try returnFile(data, to: existing)
            }
        }

        let format = try BookFormatDetector.detect(url: bookURL, data: data)
        if format == .audio { return try await importAudiobook(zip: data, name: bookURL.lastPathComponent) }
        let (document, cover) = try await BookOpener.open(data: data, format: format, name: bookURL.lastPathComponent)

        let id = UUID()
        let directory = bookDirectory(id)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let fileName = "original.\(format.rawValue)"
        try data.write(to: directory.appendingPathComponent(fileName))
        if let cover {
            try? cover.write(to: directory.appendingPathComponent("cover.dat"))
        }

        var record = BookRecord(
            id: id,
            title: document.metadata.title,
            authors: document.metadata.authors,
            series: document.metadata.series,
            seriesIndex: document.metadata.seriesIndex,
            language: document.metadata.language,
            format: format,
            fileName: fileName,
            fileSize: data.count,
            contentHash: hash,
            hasCover: cover != nil,
            annotation: document.metadata.annotation
        )
        record.originalFileName = url.lastPathComponent
        record.isbn = document.metadata.isbn.flatMap(BookMatching.normalizedISBN)
        record.bookIdentifier = document.metadata.identifier
        record.spineVersion = Self.spineVersion(of: document)
        if document.pageProgression == .rightToLeft { record.rightToLeft = true }
        if (document as? EPUBDocument)?.hasMediaOverlay == true { record.hasMediaOverlay = true }
        // DOI или arXiv из самого файла (ADR-118).
        record.scholarly = Self.detectedScholarly(document)
        records.append(record)
        try save()
        if announce {
            // Сами добавили файл, убранный как дубликат, — значит, он нужен (ADR-077).
            unmarkRemoved(hash: hash)
            notifyImported(id)
        }
        // Книга из «Хочу прочитать» появилась на полке — запись уходит из списка.
        reconcileWishlist()
        // Электронная копия бумажной книги (ADR-119) — связать.
        reconcilePaperLinks()
        return .imported(record)
    }

    /// Тот же файл, что у книги на полке. Если у неё файла нет (выгружена в iCloud или
    /// пришла из резервной копии «только данные», ADR-095) — файл возвращается на место,
    /// и книга снова читается с прежними заметками и местом.
    private func returnFile(_ data: Data, to existing: BookRecord) throws -> ImportResult {
        guard existing.isOffloaded, existing.format != .audio,
              let index = records.firstIndex(where: { $0.id == existing.id }) else { return .duplicate(existing) }
        let directory = bookDirectory(existing.id)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: directory.appendingPathComponent(existing.fileName), options: .atomic)
        records[index].offloadedAt = nil
        try save()
        return .imported(records[index])
    }

    /// SHA-256 файла книги — по нему дубликаты и синхронизация.
    public static func contentHash(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Места книги, сохранённые в прежней нарезке на главы, переносятся здесь же,
    /// до того как их кто-то прочтёт: запись и аннотации после `open` — в нарезке
    /// открытого документа (ADR-061).
    public func open(_ record: BookRecord) async throws -> any BookDocument {
        let document = try await openFile(record)
        return await withChapterMarkup(document, record: record)
    }

    /// Книга как в файле, без своей разметки глав (ADR-085).
    func openFile(_ record: BookRecord) async throws -> any BookDocument {
        try await ensureLocalFile(record)
        if record.format == .audio { return try await openAudiobook(record) }
        let url = bookDirectory(record.id).appendingPathComponent(record.fileName)
        // Отображение в память, а не чтение целиком: у PDF и CBZ на сотни мегабайт это чистые
        // страницы файла, которые система забирает обратно (ADR-068). Файл при замене
        // книги пишется атомарно — новый файл, старый отображается дальше.
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        let (document, _) = try await BookOpener.open(data: data, format: record.format)
        await upgradeSpine(bookID: record.id, document: document, data: data)
        noteMediaOverlay(bookID: record.id, document: document)
        // PDF своей вёрсткой и исправленный текст (ADR-109) — слой поверх файла.
        return await withTextLayer(document, record: record)
    }

    /// Книга, добавленная до озвучки (ADR-078), узнаёт о ней при первом открытии —
    /// и на полке появляется значок.
    private func noteMediaOverlay(bookID: UUID, document: any BookDocument) {
        let has = (document as? EPUBDocument)?.hasMediaOverlay == true
        guard let index = records.firstIndex(where: { $0.id == bookID }),
              (records[index].hasMediaOverlay == true) != has else { return }
        records[index].hasMediaOverlay = has ? true : nil
        try? save()
    }

    static func spineVersion(of document: any BookDocument) -> Int? {
        document.spineVersion == 1 ? nil : document.spineVersion
    }

    private var spineUpgrades: [UUID: Task<Void, Never>] = [:]

    /// Один перенос на книгу: второе окно с той же книгой ждёт первого, а не
    /// переносит уже перенесённое ещё раз.
    private func upgradeSpine(bookID: UUID, document: any BookDocument, data: Data) async {
        await load()
        if let running = spineUpgrades[bookID] { return await running.value }
        guard let record = records.first(where: { $0.id == bookID }),
              record.spineVersion != Self.spineVersion(of: document) else { return }
        let task = Task { await self.performSpineUpgrade(bookID: bookID, document: document, data: data) }
        spineUpgrades[bookID] = task
        await task.value
        spineUpgrades[bookID] = nil
    }

    private func performSpineUpgrade(bookID: UUID, document: any BookDocument, data: Data) async {
        guard let record = records.first(where: { $0.id == bookID }) else { return }
        // Перенос есть только из исходной нарезки FB2 в новую; прочее — просто отметка.
        // Слои чужих заметок (ADR-063) держат те же смещения — переносятся вместе со своими.
        let shared = layers(for: bookID)
        var everything = annotations(for: bookID)
        for layer in shared {
            everything.bookmarks += layer.bookmarks
            everything.highlights += layer.highlights
            everything.inks += layer.inks
        }
        if record.spineVersion == nil, let current = document as? FB2Document,
           case let chapters = SpineUpgrade.chapters(in: everything, locator: record.locator),
           !chapters.isEmpty, let legacy = try? FB2Document(data: data, legacySpine: true) {
            let upgrade = await SpineUpgrade.build(legacy: legacy, current: current, chapters: chapters)
            let moved = upgrade.apply(to: annotations(for: bookID), legacyChapters: current.legacyChapters)
            try? save(moved, for: bookID, notify: false)
            if !shared.isEmpty {
                var movedLayers = shared
                for index in movedLayers.indices {
                    movedLayers[index].annotations = upgrade.apply(to: movedLayers[index].annotations, legacyChapters: current.legacyChapters)
                }
                try? saveLayers(movedLayers, for: bookID)
            }
            if let index = records.firstIndex(where: { $0.id == bookID }), let locator = records[index].locator {
                let place = upgrade.map(spine: locator.spineIndex, offset: locator.characterOffset,
                                        legacyChapters: current.legacyChapters)
                records[index].locator = ReadingLocator(spineIndex: place.spine, characterOffset: place.offset,
                                                        elementID: locator.elementID, progression: locator.progression,
                                                        normalizerVersion: locator.normalizerVersion)
            }
        }
        guard let index = records.firstIndex(where: { $0.id == bookID }) else { return }
        records[index].spineVersion = Self.spineVersion(of: document)
        try? save()
    }

    public func coverData(for record: BookRecord) -> Data? {
        guard record.hasCover else { return nil }
        return try? Data(contentsOf: bookDirectory(record.id).appendingPathComponent("cover.dat"))
    }

    /// Файл обложки — без обращения к актору: полка читает его сама, вне главного потока.
    public nonisolated func coverURL(for record: BookRecord) -> URL {
        root.appendingPathComponent("Books/\(record.id.uuidString)/cover.dat")
    }

    public func fileURL(for record: BookRecord) -> URL {
        bookDirectory(record.id).appendingPathComponent(record.fileName)
    }

    // MARK: - Состояние чтения

    public func updateProgress(bookID: UUID, locator: ReadingLocator) async {
        await load()
        guard let index = records.firstIndex(where: { $0.id == bookID }) else { return }
        records[index].locator = locator
        records[index].progression = locator.progression
        records[index].openedAt = Date()
        records[index].progressUpdatedAt = Date()
        records[index].syncedFrom = nil
        try? save()
        notifyChanged(bookID)
    }

    /// Экран «Конец книги»: отметить прочитанной, оценить, записать пару слов.
    public func setFinished(bookID: UUID, rating: Int?, review: String?) async {
        await load()
        guard let index = records.firstIndex(where: { $0.id == bookID }) else { return }
        records[index].finishedAt = records[index].finishedAt ?? Date()
        records[index].rating = rating.map { min(max($0, 1), 5) }
        let text = review?.trimmingCharacters(in: .whitespacesAndNewlines)
        records[index].review = (text?.isEmpty ?? true) ? nil : text
        records[index].progression = max(records[index].progression, 1)
        records[index].reviewUpdatedAt = Date()
        // Дочитана — срок больше не нужен (ADR-088); «успели за N дней» показал конец книги.
        if records[index].deadline != nil {
            records[index].deadline = nil
            records[index].deadlineUpdatedAt = Date()
        }
        try? save()
        notifyChanged(bookID)
    }

    /// Оценка и отметка «прочитано» с другого устройства.
    public func applySyncedReview(bookID: UUID, finishedAt: Date?, rating: Int?, review: String?, at date: Date) async {
        await load()
        guard let index = records.firstIndex(where: { $0.id == bookID }) else { return }
        records[index].finishedAt = finishedAt
        records[index].rating = rating
        records[index].review = review
        records[index].reviewUpdatedAt = date
        if finishedAt != nil { records[index].progression = max(records[index].progression, 1) }
        try? save()
    }

    /// Снять отметку «прочитано» — например, чтобы перечитать.
    public func clearFinished(bookID: UUID) async {
        await load()
        guard let index = records.firstIndex(where: { $0.id == bookID }) else { return }
        records[index].finishedAt = nil
        records[index].reviewUpdatedAt = Date()
        try? save()
        notifyChanged(bookID)
    }

    /// Запомнить, откуда книга скачана.
    public func setSource(bookID: UUID, url: URL?) async {
        await load()
        guard let index = records.firstIndex(where: { $0.id == bookID }) else { return }
        records[index].sourceURL = url
        try? save()
    }

    /// Счётчик глав на странице источника — для проверки обновлений без скачивания.
    public func setSourceChapters(bookID: UUID, count: Int?) async {
        await load()
        guard let index = records.firstIndex(where: { $0.id == bookID }) else { return }
        records[index].sourceChapters = count
        try? save()
    }

    /// Отметить книгу статьёй с сайта.
    public func markArticle(bookID: UUID) async {
        await load()
        guard let index = records.firstIndex(where: { $0.id == bookID }) else { return }
        records[index].isArticle = true
        try? save()
    }

    /// Статья пришла из ленты RSS/Atom.
    public func setFeed(bookID: UUID, feedID: UUID?) async {
        await load()
        guard let index = records.firstIndex(where: { $0.id == bookID }) else { return }
        records[index].feedID = feedID
        try? save()
    }

    /// Откуда скачана книга, когда по записи этого не видно (ADR-082).
    public func setOrigin(bookID: UUID, _ origin: BookSource?) async {
        await load()
        guard let index = records.firstIndex(where: { $0.id == bookID }), records[index].origin != origin else { return }
        records[index].origin = origin
        try? save()
    }

    /// Глава серии с источника по правилам (ADR-115).
    public func setSeriesOrigin(bookID: UUID, _ origin: SeriesOrigin?) async {
        await load()
        guard let index = records.firstIndex(where: { $0.id == bookID }), records[index].seriesOrigin != origin else { return }
        records[index].seriesOrigin = origin
        try? save()
    }

    /// Серия и номер нескольким книгам разом (ADR-115): угаданные по именам файлов пачки
    /// и дозагруженные в серию. nil в номере — номер не трогать.
    public func setSeries(_ assignments: [UUID: (name: String, index: Double?)]) async {
        await load()
        var changed = false
        for (id, value) in assignments {
            guard let index = records.firstIndex(where: { $0.id == id }) else { continue }
            if records[index].series != value.name { records[index].series = value.name; changed = true }
            if let number = value.index, records[index].seriesIndex != number { records[index].seriesIndex = number; changed = true }
        }
        if changed { try? save() }
    }

    /// После пачки файлов: комиксам без серии — серия по именам файлов, если имя
    /// повторилось хотя бы у двух (ADR-115).
    public func guessSeries(for bookIDs: [UUID]) async {
        await load()
        let files = records.filter { bookIDs.contains($0.id) && $0.isComic && Shelf.seriesKey($0.series) == nil }
            .compactMap { record in record.originalFileName.map { (id: record.id, fileName: $0) } }
        let guesses = SeriesGuess.assign(files)
        guard !guesses.isEmpty else { return }
        await setSeries(guesses.mapValues { (name: $0.series, index: Optional($0.number)) })
    }

    /// Дозагрузка в серию (ADR-115): новые книги встают в серию `name`. Номер — свой из файла,
    /// если файл той же серии, иначе по имени файла; у кого номера нет — следующие за последним
    /// в серии, в порядке имён файлов.
    public func addToSeries(_ bookIDs: [UUID], name: String) async {
        await load()
        let key = Shelf.seriesKey(name)
        let added = records.filter { bookIDs.contains($0.id) }
            .sorted { ($0.originalFileName ?? $0.title).localizedStandardCompare($1.originalFileName ?? $1.title) == .orderedAscending }
        var numbers: [UUID: Double] = [:]
        for record in added {
            let own = Shelf.seriesKey(record.series) == key ? record.seriesIndex : nil
            numbers[record.id] = own ?? record.originalFileName.flatMap(SeriesGuess.parse)?.number
        }
        var last = (records.filter { Shelf.seriesKey($0.series) == key && !bookIDs.contains($0.id) }.compactMap(\.seriesIndex)
            + numbers.values).max() ?? 0
        var assignments: [UUID: (name: String, index: Double?)] = [:]
        for record in added {
            if numbers[record.id] == nil {
                last = last.rounded(.down) + 1
                numbers[record.id] = last
            }
            assignments[record.id] = (name, numbers[record.id]!)
        }
        await setSeries(assignments)
    }

    public func markSourceChecked(bookID: UUID, at date: Date = Date()) async {
        await load()
        guard let index = records.firstIndex(where: { $0.id == bookID }) else { return }
        records[index].sourceCheckedAt = date
        try? save()
    }

    /// Новая версия той же книги: файл, хеш и метаданные — новые, а id, место
    /// чтения, цитаты, коллекции и отзыв — прежние. Смещения цитат и места
    /// считаются по главам, поэтому глава, дописанная в конец, их не сдвигает.
    /// `reopen: false` — текст не прибавился (другая редакция): «прочитано» остаётся.
    @discardableResult
    public func replaceFile(bookID: UUID, with url: URL, reopen: Bool = true) async throws -> BookRecord? {
        await load()
        guard let index = records.firstIndex(where: { $0.id == bookID }) else { return nil }
        let (data, name) = try BookOpener.unpacked(Data(contentsOf: url), name: url.lastPathComponent)
        let hash = Self.contentHash(of: data)
        let format = try BookFormatDetector.detect(url: url.deletingLastPathComponent().appendingPathComponent(name), data: data)
        let (document, cover) = try await BookOpener.open(data: data, format: format)

        let directory = bookDirectory(bookID)
        let old = records[index]
        let fileName = "original.\(format.rawValue)"
        if old.fileName != fileName { try? FileManager.default.removeItem(at: directory.appendingPathComponent(old.fileName)) }
        try data.write(to: directory.appendingPathComponent(fileName), options: .atomic)
        if let cover { try? cover.write(to: directory.appendingPathComponent("cover.dat")) }

        records[index].fileName = fileName
        records[index].format = format
        records[index].fileSize = data.count
        records[index].contentHash = hash
        records[index].hasCover = cover != nil || old.hasCover
        records[index].annotation = document.metadata.annotation ?? old.annotation
        records[index].sourceCheckedAt = Date()
        // Места уже в нарезке новой версии: их переносили по тексту, открыв обе.
        records[index].spineVersion = Self.spineVersion(of: document)
        // Дописали — значит, уже не «прочитана»: новые главы ждут.
        if reopen {
            records[index].finishedAt = nil
            records[index].progression = min(records[index].progression, 0.96)
        }
        try save()
        return records[index]
    }

    /// Связать книгу с переводом (или развязать, nil). Связь взаимная: прежние
    /// пары обеих книг распадаются.
    public func pair(bookID: UUID, with other: UUID?) async {
        await load()
        let previous = [bookID, other].compactMap { $0 }.compactMap { id in records.first { $0.id == id }?.pairedBookID }
        for index in records.indices where [bookID, other].contains(records[index].id) || previous.contains(records[index].id) {
            records[index].pairedBookID = nil
        }
        if let other, other != bookID,
           let a = records.firstIndex(where: { $0.id == bookID }), let b = records.firstIndex(where: { $0.id == other }) {
            records[a].pairedBookID = other
            records[b].pairedBookID = bookID
        }
        try? save()
    }

    /// Книгу открыли — для порядка «Недавние». Место чтения не трогаем.
    public func markOpened(bookID: UUID) async {
        await load()
        guard let index = records.firstIndex(where: { $0.id == bookID }) else { return }
        records[index].openedAt = Date()
        // Срок (ADR-088): где были в начале дня — от этого места считается «прочитано сегодня».
        markDeadlineDay(at: index)
        try? save()
    }

    /// Место чтения с другого устройства. Время — того чтения, а не сейчас:
    /// иначе копия этого устройства обогнала бы оригинал.
    public func applySyncedProgress(bookID: UUID, locator: ReadingLocator, at date: Date, from device: String) async {
        await load()
        guard let index = records.firstIndex(where: { $0.id == bookID }) else { return }
        records[index].locator = locator
        records[index].progression = locator.progression
        records[index].openedAt = max(records[index].openedAt ?? date, date)
        records[index].progressUpdatedAt = date
        records[index].syncedFrom = device
        try? save()
    }

    /// Книга из файла легла на полку — пора поискать её прежнюю версию.
    nonisolated func notifyImported(_ bookID: UUID) {
        Task { @MainActor in
            NotificationCenter.default.post(name: .libraryBookImported, object: nil, userInfo: ["bookID": bookID])
        }
    }

    /// Состояние книги изменилось — синхронизации пора отправить его.
    nonisolated func notifyChanged(_ bookID: UUID) {
        Task { @MainActor in
            NotificationCenter.default.post(name: .libraryBookStateChanged, object: nil, userInfo: ["bookID": bookID])
        }
    }

    // MARK: - Статистика

    private var sessionsCache: [ReadingSession]?

    private var statsURL: URL { root.appendingPathComponent("reading-stats.json") }

    public func readingSessions() -> [ReadingSession] {
        if let sessionsCache { return sessionsCache }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let loaded = (try? Data(contentsOf: statsURL))
            .flatMap { try? decoder.decode([ReadingSession].self, from: $0) } ?? []
        sessionsCache = loaded
        return loaded
    }

    /// Сессия пишется по ходу чтения: запись с тем же id заменяется. Пустые
    /// сессии не хранятся, а записанная раньше пустой не становится.
    public func record(_ session: ReadingSession) {
        guard session.isMeaningful else { return }
        var sessions = readingSessions()
        sessions.removeAll { $0.id == session.id }
        sessions.append(session)
        sessionsCache = sessions
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try? encoder.encode(sessions).write(to: statsURL, options: .atomic)
    }

    /// Убрать сессии — бумажную, записанную задним числом по ошибке (ADR-119).
    public func removeSessions(where shouldRemove: (ReadingSession) -> Bool) {
        var sessions = readingSessions()
        let before = sessions.count
        sessions.removeAll(where: shouldRemove)
        guard sessions.count != before else { return }
        sessionsCache = sessions
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try? encoder.encode(sessions).write(to: statsURL, options: .atomic)
    }

    /// Статистика одной книги — другой: дубликат уходит с полки, а его часы
    /// чтения остаются у оставленной копии (ADR-077).
    public func reassignSessions(from oldID: UUID, to newID: UUID) {
        var sessions = readingSessions()
        guard sessions.contains(where: { $0.bookID == oldID }) else { return }
        for index in sessions.indices where sessions[index].bookID == oldID {
            let old = sessions[index]
            sessions[index] = ReadingSession(
                id: old.id, bookID: newID, startedAt: old.startedAt, endedAt: old.endedAt,
                activeSeconds: old.activeSeconds, pagesForward: old.pagesForward, charactersRead: old.charactersRead,
                startProgression: old.startProgression, endProgression: old.endProgression, spans: old.spans,
                rapidSeconds: old.rapidSeconds, aloudSeconds: old.aloudSeconds, paper: old.paper
            )
        }
        sessionsCache = sessions
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try? encoder.encode(sessions).write(to: statsURL, options: .atomic)
    }

    // MARK: - Закладки и цитаты

    /// Аннотации лежат отдельным файлом рядом с книгой: пишутся часто, а индекс
    /// библиотеки при этом трогать незачем.
    public func annotations(for bookID: UUID) -> BookAnnotations {
        let url = annotationsURL(bookID)
        guard let data = try? Data(contentsOf: url) else { return BookAnnotations() }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode(BookAnnotations.self, from: data)) ?? BookAnnotations()
    }

    public func save(_ annotations: BookAnnotations, for bookID: UUID, notify: Bool = true) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try FileManager.default.createDirectory(at: bookDirectory(bookID), withIntermediateDirectories: true)
        try encoder.encode(annotations).write(to: annotationsURL(bookID), options: .atomic)
        if notify { notifyChanged(bookID) }
    }

    private func annotationsURL(_ bookID: UUID) -> URL {
        bookDirectory(bookID).appendingPathComponent("annotations.json")
    }

    public func delete(_ record: BookRecord) async {
        await load()
        records.removeAll { $0.id == record.id }
        try? FileManager.default.removeItem(at: bookDirectory(record.id))
        try? save()
        // Удалённая книга не висит призраком в коллекциях.
        var list = collections()
        for index in list.indices { list[index].bookIDs.removeAll { $0 == record.id } }
        try? saveCollections(list)
    }

    // MARK: - Правка

    /// Название, авторы и серия, исправленные вручную: метаданные из файла бывают
    /// кривыми (royallib подписывает переводчика автором, ficbook пишет «Без названия»).
    public func update(_ record: BookRecord) async throws {
        await load()
        guard let index = records.firstIndex(where: { $0.id == record.id }) else { return }
        let old = records[index]
        records[index].title = record.title
        records[index].authors = record.authors
        records[index].series = record.series
        records[index].seriesIndex = record.seriesIndex
        records[index].annotation = record.annotation
        records[index].language = record.language
        records[index].rightToLeft = record.rightToLeft
        records[index].year = record.year
        records[index].tags = record.tags.flatMap { $0.isEmpty ? nil : $0 }
        records[index].isbn = record.isbn.flatMap(BookMatching.normalizedISBN)
        records[index].publisher = record.publisher.flatMap { $0.isEmpty ? nil : $0 }
        records[index].credits = record.credits.flatMap { $0.isEmpty ? nil : $0 }
        records[index].ageRating = record.ageRating.flatMap { $0.isEmpty ? nil : $0 }
        // Научные сведения (ADR-118): правка — с отметкой времени, по ней синхронизация.
        let scholarly = record.scholarly?.cleaned
        if scholarly != old.scholarly || records[index].year != old.year || records[index].publisher != old.publisher {
            records[index].scholarly = scholarly
            records[index].scholarlyUpdatedAt = Date()
        }
        try save()
        // Исправили название или автора — теперь книга может совпасть с записью «Хочу прочитать».
        reconcileWishlist()
        reconcilePaperLinks()
    }

    /// Новый размер файла после записи ComicInfo.xml в CBZ (ADR-092). Хеш тот же:
    /// страницы не менялись, а по хешу живут кэши кадров, обрезки и распознавания.
    public func setFileSize(bookID: UUID, _ size: Int) async {
        await load()
        guard let index = records.firstIndex(where: { $0.id == bookID }) else { return }
        records[index].fileSize = size
        try? save()
    }

    /// ComicInfo.xml из файла комикса (CBZ — один файл архива, CBR/CB7 — проход по
    /// перечню): по нему точнее ищутся сведения (ADR-092). nil — не комикс или его нет.
    public func comicInfo(for record: BookRecord) -> ComicInfo? {
        guard record.isComic, !record.isOffloaded else { return nil }
        return ComicInfo.read(url: fileURL(for: record))
    }

    /// Направление листания книги-макета, выбранное вручную (nil — как в файле).
    public func setRightToLeft(bookID: UUID, _ value: Bool?) async {
        await load()
        guard let index = records.firstIndex(where: { $0.id == bookID }) else { return }
        records[index].rightToLeft = value
        try? save()
    }

    /// Своя обложка вместо той, что в файле (или её отсутствия). nil — убрать.
    public func setCover(bookID: UUID, data: Data?) async throws {
        await load()
        guard let index = records.firstIndex(where: { $0.id == bookID }) else { return }
        let url = bookDirectory(bookID).appendingPathComponent("cover.dat")
        if let data {
            try data.write(to: url, options: .atomic)
        } else {
            try? FileManager.default.removeItem(at: url)
        }
        records[index].hasCover = data != nil
        try save()
    }

    // MARK: - Коллекции

    private var collectionsCache: [BookCollection]?

    private var collectionsURL: URL { root.appendingPathComponent("collections.json") }

    public func collections() -> [BookCollection] {
        if let collectionsCache { return collectionsCache }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let loaded = (try? Data(contentsOf: collectionsURL))
            .flatMap { try? decoder.decode([BookCollection].self, from: $0) } ?? []
        collectionsCache = loaded
        return loaded
    }

    @discardableResult
    public func createCollection(named name: String, with bookIDs: [UUID] = []) throws -> BookCollection {
        var collection = BookCollection(name: name, bookIDs: bookIDs)
        collection.updatedAt = Date()
        try saveCollections(collections() + [collection])
        return collection
    }

    public func renameCollection(_ id: UUID, to name: String) throws {
        var list = collections()
        guard let index = list.firstIndex(where: { $0.id == id }) else { return }
        list[index].name = name
        list[index].updatedAt = Date()
        try saveCollections(list)
    }

    public func deleteCollection(_ id: UUID) throws {
        var deleted = deletedCollections()
        deleted[id] = Date()
        try saveDeletedCollections(deleted)
        try saveCollections(collections().filter { $0.id != id })
    }

    public func setBook(_ bookID: UUID, in collectionID: UUID, member: Bool) throws {
        var list = collections()
        guard let index = list.firstIndex(where: { $0.id == collectionID }) else { return }
        list[index].bookIDs.removeAll { $0 == bookID }
        if member { list[index].bookIDs.append(bookID) }
        list[index].updatedAt = Date()
        try saveCollections(list)
    }

    // MARK: - Умные полки (ADR-082)

    private var smartCollectionsURL: URL { root.appendingPathComponent("smart-collections.json") }
    private var smartDeletedURL: URL { root.appendingPathComponent("smart-collections-deleted.json") }

    public func smartCollections() -> [SmartCollection] {
        (try? Data(contentsOf: smartCollectionsURL))
            .flatMap { try? JSONDecoder().decode([SmartCollection].self, from: $0) } ?? []
    }

    /// Список целиком, как есть: без отметок времени и меток удаления.
    public func saveSmartCollections(_ list: [SmartCollection]) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try encoder.encode(list).write(to: smartCollectionsURL, options: .atomic)
    }

    /// Новая полка или правка: на своё место, с отметкой правки — для синхронизации.
    @discardableResult
    public func saveSmartCollection(_ smart: SmartCollection, at date: Date = Date()) throws -> SmartCollection {
        var smart = smart
        smart.createdAt = smart.createdAt ?? date
        smart.updatedAt = date
        var list = smartCollections()
        if let index = list.firstIndex(where: { $0.id == smart.id }) {
            list[index] = smart
        } else {
            list.append(smart)
        }
        try saveSmartCollections(list)
        return smart
    }

    /// Удалить с меткой: иначе полка вернулась бы с другого устройства.
    public func deleteSmartCollection(_ id: UUID, at date: Date = Date()) throws {
        var deleted = deletedSmartCollections()
        deleted[id] = date
        try saveDeletedSmartCollections(deleted)
        try saveSmartCollections(smartCollections().filter { $0.id != id })
    }

    public func deletedSmartCollections() -> [UUID: Date] {
        readJSON([UUID: Date].self, from: smartDeletedURL) ?? [:]
    }

    /// Полки после слияния с другими устройствами — целиком.
    public func replaceSmartCollections(_ list: [SmartCollection], deleted: [UUID: Date]) throws {
        try saveDeletedSmartCollections(deleted)
        try saveSmartCollections(list)
    }

    private func saveDeletedSmartCollections(_ deleted: [UUID: Date]) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try encoder.encode(deleted).write(to: smartDeletedURL, options: .atomic)
    }

    /// Удалённые коллекции: id → когда. Иначе коллекция вернулась бы с Mac.
    public func deletedCollections() -> [UUID: Date] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? Data(contentsOf: root.appendingPathComponent("collections-deleted.json")))
            .flatMap { try? decoder.decode([UUID: Date].self, from: $0) } ?? [:]
    }

    private func saveDeletedCollections(_ deleted: [UUID: Date]) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try encoder.encode(deleted).write(to: root.appendingPathComponent("collections-deleted.json"), options: .atomic)
    }

    /// Коллекции после слияния с другими устройствами — целиком.
    public func replaceCollections(_ list: [BookCollection], deleted: [UUID: Date]) throws {
        try saveDeletedCollections(deleted)
        try saveCollections(list)
    }

    private func saveCollections(_ list: [BookCollection]) throws {
        collectionsCache = list
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try encoder.encode(list).write(to: collectionsURL, options: .atomic)
    }

    // MARK: - Резервная копия (ADR-095)

    /// Папка библиотеки: индекс, книги, статистика, профиль.
    public nonisolated var directory: URL { root }

    /// Папка книги — файл, обложка, заметки, слои.
    public nonisolated func directory(forBook id: UUID) -> URL {
        root.appendingPathComponent("Books/\(id.uuidString)", isDirectory: true)
    }

    /// Файлы под этим хранилищем подменили (восстановление копии): всё, что
    /// закэшировано в памяти, перечитать с диска при следующем обращении.
    public func reloadFromDisk() {
        loaded = false
        records = []
        sessionsCache = nil
        collectionsCache = nil
    }

    /// Книги, у которых на диске нет файла (копия «только данные»), — выгруженные:
    /// полка знает, что файла нет, а тот же файл, добавленный заново, встанет на место.
    @discardableResult
    public func markMissingFilesOffloaded(at date: Date = Date()) async throws -> Int {
        await load()
        var count = 0
        for index in records.indices where !records[index].isOffloaded {
            let file = bookDirectory(records[index].id).appendingPathComponent(records[index].fileName)
            guard !FileManager.default.fileExists(atPath: file.path) else { continue }
            records[index].offloadedAt = date
            count += 1
        }
        if count > 0 { try save() }
        return count
    }

    /// Книга из резервной копии, которой здесь нет: запись целиком (правленое название,
    /// теги, оценка, место) и папка книги — файл, обложка, заметки, слои. Id — прежний,
    /// если он свободен. Без файла книга ложится выгруженной.
    @discardableResult
    public func adoptBook(_ record: BookRecord, from source: URL, at date: Date = Date()) async throws -> BookRecord {
        await load()
        var record = record
        if records.contains(where: { $0.id == record.id }) { record.id = UUID() }
        let target = bookDirectory(record.id)
        let manager = FileManager.default
        try manager.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        if manager.fileExists(atPath: target.path) { try manager.removeItem(at: target) }
        if manager.fileExists(atPath: source.path) {
            try manager.copyItem(at: source, to: target)
        } else {
            try manager.createDirectory(at: target, withIntermediateDirectories: true)
        }
        if !manager.fileExists(atPath: target.appendingPathComponent(record.fileName).path) {
            record.offloadedAt = record.offloadedAt ?? date
        }
        record.hasCover = manager.fileExists(atPath: target.appendingPathComponent("cover.dat").path)
        record.pairedBookID = nil
        records.append(record)
        try save()
        return record
    }

    /// Сессии чтения из копии: по id, своё не затирается. Возвращает, сколько добавлено.
    @discardableResult
    public func mergeSessions(_ incoming: [ReadingSession]) -> Int {
        var sessions = readingSessions()
        let known = Set(sessions.map(\.id))
        let added = incoming.filter { !known.contains($0.id) && $0.isMeaningful }
        guard !added.isEmpty else { return 0 }
        sessions += added
        sessions.sort { $0.startedAt < $1.startedAt }
        sessionsCache = sessions
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try? encoder.encode(sessions).write(to: statsURL, options: .atomic)
        return added.count
    }

    // MARK: - Диск

    func bookDirectory(_ id: UUID) -> URL {
        root.appendingPathComponent("Books/\(id.uuidString)", isDirectory: true)
    }

    func load() async {
        guard !loaded else { return }
        loaded = true
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        guard let data = try? Data(contentsOf: indexURL) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        records = (try? decoder.decode([BookRecord].self, from: data)) ?? []
    }

    func save() throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(records).write(to: indexURL, options: .atomic)
    }
}

public enum BookFormatDetector {
    /// Формат — сначала по содержимому (сигнатуры не врут), потом по расширению:
    /// TXT и Markdown узнаются только по нему.
    public static func detect(url: URL?, data: Data) throws -> BookFormat {
        let name = url?.lastPathComponent.lowercased() ?? ""
        let ext = url?.pathExtension.lowercased() ?? ""
        if ext == "fb2" || name.hasSuffix(".fb2.zip") || ext == "fbz" { return .fb2 }
        if ext == "epub" { return .epub }
        if BookFormat.audioExtensions.contains(ext) { return .audio }
        // Архив-упаковка: формат — у книги внутри.
        if let inner = try ArchivedBook.unwrap(data) {
            return try detect(url: URL(fileURLWithPath: inner.name), data: inner.data)
        }

        let head = [UInt8](data.prefix(68))
        if head.starts(with: Array("%PDF".utf8)) { return .pdf }
        if head.starts(with: Array("AT&TFORM".utf8)) { return .djvu }
        if head.count >= 68, String(decoding: head[60..<68], as: UTF8.self) == "BOOKMOBI" { return .mobi }
        if head.starts(with: [0x50, 0x4B]) {
            // ZIP: EPUB, запакованный FB2, Word, LibreOffice или комикс — решает содержимое.
            if let archive = try? ZIPArchive(data: data) {
                if archive.contains("META-INF/container.xml") { return .epub }
                if archive.contains("word/document.xml") { return .docx }
                if archive.contains("content.xml"), archive.contains("mimetype") { return .odt }
                // Архив с MP3 — аудиокнига из нескольких файлов.
                if archive.entries.keys.contains(where: { BookFormat.isAudioFile(URL(fileURLWithPath: $0)) }) { return .audio }
                if ComicDocument.isComic(archive.fileNames) { return .cbz }
            }
            if ext == "cbz" { return .cbz }
            return .epub
        }
        // Составной файл Microsoft: старый Word — если внутри поток WordDocument.
        if DOCDocument.isWordDocument(data) { return .doc }
        if let kind = ArchiveKind.detect(data) {
            // RAR, 7z, tar с книгой внутри распакованы выше — тут комиксы. Содержимое только перечисляем.
            let archive = try PackedArchive(data: data, extracting: { _ in false })
            let comic: BookFormat = switch kind {
            case .rar: .cbr
            case .sevenZip: .cb7
            case .tar, .zip: .cbt
            }
            if ComicDocument.isComic(archive.fileNames) || ["cbr", "cb7", "cbt"].contains(ext) { return comic }
            throw BookError.unsupportedFormat(String(localized: "в архиве нет книги"))
        }
        let prefix = String(decoding: data.prefix(2048), as: UTF8.self).lowercased()
        if prefix.contains("fictionbook") { return .fb2 }
        if prefix.hasPrefix("{\\rtf") { return .rtf }
        switch ext {
        case "md", "markdown": return .md
        case "txt", "text": return .txt
        case "html", "htm", "xhtml": return .html
        case "rtf": return .rtf
        default: break
        }
        if prefix.contains("<html") || prefix.contains("<!doctype html") { return .html }
        // «.doc», который не составной файл: пусть разбор скажет, что с ним не так.
        if ext == "doc" { return .doc }
        throw BookError.unsupportedFormat(ext.isEmpty ? String(localized: "неизвестный") : ext)
    }
}

public enum BookOpener {
    /// Открывает книгу и заодно отдаёт обложку — она нужна библиотеке при импорте.
    /// `name` — имя файла: у TXT и Markdown название книги берётся из него.
    public static func open(data: Data, format: BookFormat, name: String? = nil) async throws -> (any BookDocument, Data?) {
        // Архив-упаковка — открываем книгу внутри: так хранились FB2.ZIP до распаковки
        // при импорте, так открывают файл в обход полки (mbook-dump, обновления).
        // Только если внутри книга того же формата: ZIP с readme под именем .epub — не EPUB.
        if ![.cbz, .cbr, .cb7, .cbt].contains(format), let inner = (try? ArchivedBook.unwrap(data)) ?? nil,
           (try? BookFormatDetector.detect(url: URL(fileURLWithPath: inner.name), data: inner.data)) == format {
            return try await open(data: inner.data, format: format, name: inner.name)
        }
        switch format {
        case .epub:
            let document = try EPUBDocument(data: data)
            return (document, document.coverData)
        case .fb2:
            let payload = try unpackIfNeeded(data)
            let document = try FB2Document(data: payload)
            return (document, document.coverData)
        case .txt: return (try TextDocument.open(data: data, name: name), nil)
        case .md: return (try MarkdownDocument.open(data: data, name: name), nil)
        case .html: return (try HTMLDocument.open(data: data, name: name), nil)
        case .rtf: return (try RTFDocument.open(data: data, name: name), nil)
        case .docx: return (try DOCXDocument.open(data: data, name: name), nil)
        case .odt: return (try ODTDocument.open(data: data, name: name), nil)
        case .doc: return (try DOCDocument.open(data: data, name: name), nil)
        case .mobi:
            let document = try MOBIDocument.open(data: data, name: name)
            return (document, document.coverData)
        case .cbz, .cbr, .cb7, .cbt:
            let document = try ComicDocument.open(data: data, name: name)
            return (document, document.coverData)
        case .pdf:
            let document = try PDFBookDocument(data: data, name: name)
            return (document, document.coverData)
        case .djvu:
            let document = try DjVuBookDocument(data: data, name: name)
            return (document, document.coverData)
        case .audio:
            // Аудиокнига открывается из папки книги (`LibraryStore.open`), не из байтов.
            throw BookError.unsupportedFormat(String(localized: "аудиокнига"))
        }
    }

    /// Книга из архива-упаковки — распакованной, остальное — как есть. Так книга
    /// хранится на полке; имя — файла внутри архива.
    public static func unpacked(_ data: Data, name: String) throws -> (data: Data, name: String) {
        guard let inner = try ArchivedBook.unwrap(data) else { return (data, name) }
        return (inner.data, inner.name)
    }

    /// FB2.ZIP, который не разобрался как архив с одной книгой (внутри файл без
    /// расширения или несколько FB2): берём первый FB2 или просто первый файл.
    private static func unpackIfNeeded(_ data: Data) throws -> Data {
        guard data.prefix(2).starts(with: [0x50, 0x4B]), let archive = try? ZIPArchive(data: data) else {
            return data
        }
        let name = archive.entries.keys.first { $0.lowercased().hasSuffix(".fb2") } ?? archive.entries.keys.first
        guard let name else { throw BookError.corrupted(String(localized: "пустой архив FB2")) }
        return try archive.data(for: name)
    }
}
