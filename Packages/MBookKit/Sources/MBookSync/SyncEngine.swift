import Foundation
import MBookDomain
import MBookLibrary

extension Notification.Name {
    /// Профиль пришёл с других устройств или из файла: спискам каталогов, подписок
    /// и пресетов пора перечитаться (ADR-074).
    public static let profileDidSync = Notification.Name("MBookProfileDidSync")
}

/// Проход синхронизации: для каждой книги полки собрать копии других устройств,
/// слить с локальным, записать своё. Место чтения переносится, только если на
/// другом устройстве читали позже, чем здесь.
public actor SyncEngine {
    public struct Report: Sendable, Equatable {
        public var books = 0
        /// Книги, где пришло что-то новое с других устройств.
        public var updated = 0
        public var failures: [String] = []
        /// Что пришло в профиль (ADR-074); нет — профиль не синхронизировали.
        public var profile: ProfileSummary?

        public init() {}
    }

    private let store: LibraryStore
    private let transport: any SyncTransport
    private let device: SyncDevice
    /// Класть файлы книг в общую папку и забирать чужие.
    private let syncFiles: Bool
    /// Хранилища профиля: каталоги, источники, подписки, пресеты (ADR-074).
    private let profile: ProfileStores?

    public init(store: LibraryStore, transport: any SyncTransport, device: SyncDevice, syncFiles: Bool = false, profile: ProfileStores? = nil) {
        self.store = store
        self.transport = transport
        self.device = device
        self.syncFiles = syncFiles
        self.profile = profile
    }

    /// Что видел прошлый проход (ADR-122): отпечатки папок книг и общей папки
    /// файлов. Хранит вызывающий — движок живёт один проход.
    public struct Marks: Sendable, Equatable {
        /// Хеш книги → отпечаток копий других устройств.
        public var books: [String: String] = [:]
        /// Какие книги есть здесь и в папке; `nil` — файлы не обменивали или не вышло.
        public var files: String?

        public init() {}
    }

    /// Полный проход: каждую книгу — сверить и записать.
    public func syncAll() async -> Report {
        await sync(changedSince: nil).report
    }

    /// Проход по изменившемуся (ADR-122). `previous == nil` — полный. Иначе книга
    /// сверяется, только если копии других устройств с прошлого раза поменялись:
    /// своё уже уехало сразу после правки (`sync(_:)` по уведомлению). Коллекции
    /// и профиль — всегда: это две папки, а не сотни.
    public func sync(changedSince previous: Marks?) async -> (report: Report, marks: Marks) {
        var report = Report()
        var marks = Marks()
        if syncFiles {
            let mark = await filesMark()
            if previous == nil || mark == nil || mark != previous?.files {
                do {
                    let added = try await exchangeFiles()
                    report.updated += added
                    // Пришли новые книги — следующий раз отпечаток будет другим, это верно.
                    marks.files = added > 0 ? await filesMark() : mark
                } catch {
                    report.failures.append(String(localized: "Файлы книг: \(error.localizedDescription)"))
                }
            } else {
                marks.files = mark
            }
        }
        for record in await store.books() {
            let hash = record.contentHash
            // Отпечаток — до чтения: если копия поменяется посреди прохода, следующий это заметит.
            let mark = await transport.mark(for: hash, excludingDevice: device.id)
            if let previous, let mark, previous.books[hash] == mark {
                marks.books[hash] = mark
                continue
            }
            report.books += 1
            do {
                if try await sync(record) { report.updated += 1 }
                if let mark { marks.books[hash] = mark }
            } catch {
                report.failures.append("\(record.title): \(error.localizedDescription)")
            }
        }
        do {
            if try await syncCollections() { report.updated += 1 }
        } catch {
            report.failures.append(String(localized: "Коллекции: \(error.localizedDescription)"))
        }
        if profile != nil {
            do {
                let summary = try await syncProfile()
                report.profile = summary
                if summary.changed { report.updated += 1 }
            } catch {
                report.failures.append(String(localized: "Профиль: \(error.localizedDescription)"))
            }
        }
        return (report, marks)
    }

    /// Отпечаток для обмена файлами: свои книги, книги в папке и папки тех, что
    /// здесь ещё нет, — файл, который iCloud докачал, меняет отпечаток.
    private func filesMark() async -> String? {
        let local = Set(await store.books().map(\.contentHash))
        guard let remote = try? await transport.bookHashes() else { return nil }
        var parts = ["local:" + local.sorted().joined(separator: ",")]
        for hash in remote.sorted() where !local.contains(hash) {
            guard let mark = await transport.mark(for: hash, excludingDevice: device.id) else { return nil }
            parts.append("\(hash)=\(mark)")
        }
        return parts.joined(separator: "\n")
    }

    // MARK: - Профиль

    /// Профиль: копии других устройств — слить со своим, разложить по хранилищам,
    /// записать свою копию слитой (как коллекции: давно не включавшееся устройство
    /// получит всё сразу).
    @discardableResult
    public func syncProfile() async throws -> ProfileSummary {
        guard let profile else { return ProfileSummary() }
        let own = await profile.snapshot(device: device)
        let remote = try await transport.profileStates().filter { $0.deviceID != device.id }
        let merged = ProfileMerge.merged([own] + remote, deviceID: device.id, deviceName: device.name)
        let summary = try await profile.apply(merged, over: own)
        try await transport.push(merged)
        if summary.changed {
            await MainActor.run { NotificationCenter.default.post(name: .profileDidSync, object: nil) }
        }
        return summary
    }

    // MARK: - Файлы книг

    /// Свои книги — в общую папку, чужие — на полку. Возвращает, сколько добавилось.
    func exchangeFiles() async throws -> Int {
        let books = await store.books()
        // Выгруженные уже лежат в облаке, а здесь их файла нет.
        for record in books where !record.isOffloaded {
            try await transport.pushBookFile(await store.fileURL(for: record), hash: record.contentHash)
        }
        let local = Set(books.map(\.contentHash))
        // Убранные как дубликаты (ADR-077) — не возвращаем: ни свои, ни убранные на
        // других устройствах (их метки — в общих сведениях библиотеки).
        var removed = await store.removedBookHashes()
        let remote = (try? await transport.libraryStates().filter { $0.deviceID != device.id }) ?? []
        removed.merge(SyncMerge.removedBooks(remote)) { max($0, $1) }
        var added = 0
        for hash in try await transport.bookHashes() where !local.contains(hash) && removed[hash] == nil {
            guard let file = await transport.bookFile(for: hash) else { continue }
            // Как есть, без распаковки: хеш должен совпасть с тем, под которым файл лежит в папке.
            if case .imported = try await store.importBook(from: file, unpack: false, announce: false) { added += 1 }
        }
        return added
    }

    // MARK: - Коллекции

    /// Коллекции всей библиотеки. Возвращает, пришло ли новое.
    @discardableResult
    public func syncCollections() async throws -> Bool {
        let books = await store.books()
        let idByHash = Dictionary(books.map { ($0.contentHash, $0.id) }, uniquingKeysWith: { first, _ in first })
        let local = await store.collections()
        let localDeleted = await store.deletedCollections()
        let localWishlist = await store.wishlist()
        let localWishlistDeleted = await store.deletedWishlist()
        let localHistory = await store.readingHistory()
        let localRemoved = await store.removedBookHashes()
        let localSmart = await store.smartCollections()
        let localSmartDeleted = await store.deletedSmartCollections()
        let localHistoryDeleted = await store.deletedReadingHistory()
        let localNotes = await store.dayNotes()
        let localNotesDeleted = await store.deletedDayNotes()
        let localPaper = await store.paperBooks()
        let localPaperDeleted = await store.deletedPaperBooks()
        let own = await Self.libraryState(of: store, device: device)
        let remote = try await transport.libraryStates().filter { $0.deviceID != device.id }
        let merged = SyncMerge.collections([own] + remote)
        let wishlist = SyncMerge.wishlist([own] + remote)
        let history = SyncMerge.history([own] + remote)
        let removed = SyncMerge.removedBooks([own] + remote)
        let smart = SyncMerge.smartShelves([own] + remote)
        let notes = SyncMerge.dayNotes([own] + remote)
        let paper = SyncMerge.paperBooks([own] + remote)

        let result = merged.collections.map { synced -> BookCollection in
            var collection = BookCollection(
                id: synced.id, name: synced.name,
                bookIDs: synced.bookHashes.compactMap { idByHash[$0] }, createdAt: synced.createdAt
            )
            collection.updatedAt = synced.updatedAt
            let pending = synced.bookHashes.filter { idByHash[$0] == nil }
            collection.pendingHashes = pending.isEmpty ? nil : pending
            return collection
        }
        var changed = result != local || merged.deleted != localDeleted
        if changed { try await store.replaceCollections(result, deleted: merged.deleted) }
        if Set(wishlist.items) != Set(localWishlist) || wishlist.deleted != localWishlistDeleted {
            try await store.replaceWishlist(wishlist.items, deleted: wishlist.deleted)
            changed = true
        }
        if Set(history.items) != Set(localHistory) || history.deleted != localHistoryDeleted {
            try await store.replaceReadingHistory(history.items, deleted: history.deleted)
            changed = true
        }
        if removed != localRemoved { try await store.replaceRemovedBookHashes(removed) }
        // Сравнивается состав: после слияния полки идут по дате создания.
        if Set(smart.shelves) != Set(localSmart) || smart.deleted != localSmartDeleted {
            try await store.replaceSmartCollections(smart.shelves, deleted: smart.deleted)
            changed = true
        }
        if Set(notes.notes) != Set(localNotes) || notes.deleted != localNotesDeleted {
            try await store.replaceDayNotes(notes.notes, deleted: notes.deleted)
            changed = true
        }
        if Set(paper.items) != Set(localPaper) || paper.deleted != localPaperDeleted {
            try await store.replacePaperBooks(paper.items, deleted: paper.deleted)
            changed = true
        }
        // Своя копия — со списком после сверки с полкой: книга, что появилась здесь,
        // уходит из «Хочу прочитать» и на других устройствах.
        try await transport.push(LibrarySyncState(
            deviceID: device.id, deviceName: device.name,
            collections: merged.collections, deleted: merged.deleted,
            wishlist: await store.wishlist(), wishlistDeleted: wishlist.deleted,
            history: history.items, historyDeleted: history.deleted,
            removedBooks: removed.isEmpty ? nil : removed,
            smartShelves: smart.shelves, smartShelvesDeleted: smart.deleted,
            dayNotes: notes.notes, dayNotesDeleted: notes.deleted,
            paperBooks: await store.paperBooks(), paperBooksDeleted: paper.deleted
        ))
        return changed
    }

    /// Общее для библиотеки — как его видит это хранилище: коллекции хешами книг,
    /// «Хочу прочитать», история, убранные дубликаты, умные полки. Так же копию
    /// библиотеки собирает резервная копия для слияния (ADR-095).
    public static func libraryState(of store: LibraryStore, device: SyncDevice) async -> LibrarySyncState {
        let books = await store.books()
        let hashByID = Dictionary(uniqueKeysWithValues: books.map { ($0.id, $0.contentHash) })
        return LibrarySyncState(
            deviceID: device.id, deviceName: device.name,
            collections: await store.collections().map { collection in
                SyncedCollection(
                    id: collection.id, name: collection.name, createdAt: collection.createdAt,
                    updatedAt: collection.updatedAt ?? collection.createdAt,
                    bookHashes: collection.bookIDs.compactMap { hashByID[$0] } + (collection.pendingHashes ?? [])
                )
            },
            deleted: await store.deletedCollections(),
            wishlist: await store.wishlist(), wishlistDeleted: await store.deletedWishlist(),
            history: await store.readingHistory(), historyDeleted: await store.deletedReadingHistory(),
            removedBooks: await store.removedBookHashes(),
            smartShelves: await store.smartCollections(), smartShelvesDeleted: await store.deletedSmartCollections(),
            dayNotes: await store.dayNotes(), dayNotesDeleted: await store.deletedDayNotes(),
            paperBooks: await store.paperBooks(), paperBooksDeleted: await store.deletedPaperBooks()
        )
    }

    /// Копия одной книги, как её видит это хранилище: место, заметки, оценка.
    public static func bookState(of record: BookRecord, in store: LibraryStore, device: SyncDevice) async -> BookSyncState {
        BookSyncState(
            bookHash: record.contentHash, title: record.title, deviceID: device.id, deviceName: device.name,
            progress: record.locator.map {
                SyncedProgress(locator: $0, updatedAt: record.progressUpdatedAt ?? record.openedAt ?? record.addedAt, deviceName: device.name)
            },
            annotations: await store.annotations(for: record.id),
            review: record.reviewUpdatedAt.map {
                SyncedReview(finishedAt: record.finishedAt, rating: record.rating, review: record.review, updatedAt: $0)
            },
            spineVersion: record.spineVersion,
            deadline: record.deadlineUpdatedAt.map { SyncedDeadline(deadline: record.deadline, updatedAt: $0) },
            chapters: await store.chapterMarkup(for: record.id), chaptersRevision: record.chaptersRevision,
            paperEdition: record.paperEdition,
            passes: record.readingPasses.map { SyncedPasses(passes: $0, updatedAt: record.readingPassesUpdatedAt ?? record.addedAt) },
            routes: await store.readingRoutes(for: record.id),
            textLayer: record.textLayer,
            scholarly: SyncedScholarly(record),
            readNext: record.readNextMarkUpdatedAt.map { SyncedReadNextMark(mark: record.readNextMark, updatedAt: $0) }
        )
    }

    /// Одна книга. Возвращает, пришло ли что-то новое.
    @discardableResult
    public func sync(_ record: BookRecord) async throws -> Bool {
        let states = try await transport.states(for: record.contentHash).filter { $0.deviceID != device.id }
        var record = record
        var changed = false
        // Разметка глав (ADR-085): свежая с другого устройства применяется здесь —
        // со своим переносом мест, — и только потом копии сверяются по нарезке.
        // Выгруженную книгу не трогаем: для переноса нужен её текст.
        var markup = await store.chapterMarkup(for: record.id)
        if LibraryStore.canMarkChapters(record), !record.isOffloaded,
           let newest = SyncMerge.newestChapters(states),
           newest.updatedAt > (markup?.updatedAt ?? .distantPast), newest.revision != markup?.revision {
            try await store.applyChapterMarkup(newest, bookID: record.id)
            markup = newest
            record = await store.book(id: record.id) ?? record
            changed = true
        }
        // Места копии в другой нарезке на главы (ещё не открытая после обновления
        // книга, старая версия приложения, другая разметка глав) здесь указывали бы
        // не туда — их не берём. Оценка и «прочитано» от нарезки не зависят.
        let remote = states.filter {
            $0.spineVersion == record.spineVersion && $0.chaptersRevision == record.chaptersRevision && $0.textLayer == record.textLayer
        }
        let local = await store.annotations(for: record.id)
        let merged = SyncMerge.annotations(remote, local: local)
        if merged != local {
            try await store.save(merged, for: record.id, notify: false)
            changed = true
        }

        let localProgress = record.locator.map {
            SyncedProgress(locator: $0, updatedAt: record.progressUpdatedAt ?? record.openedAt ?? record.addedAt, deviceName: device.name)
        }
        var progress = localProgress
        if let newest = SyncMerge.newestProgress(remote),
           newest.updatedAt > (localProgress?.updatedAt ?? .distantPast),
           newest.locator != record.locator {
            await store.applySyncedProgress(bookID: record.id, locator: newest.locator, at: newest.updatedAt, from: newest.deviceName)
            progress = newest
            changed = true
        }

        // Оценка и «прочитано»: свежая правка побеждает.
        var review = record.reviewUpdatedAt.map {
            SyncedReview(finishedAt: record.finishedAt, rating: record.rating, review: record.review, updatedAt: $0)
        }
        if let newest = SyncMerge.newestReview(states), newest.updatedAt > (review?.updatedAt ?? .distantPast) {
            await store.applySyncedReview(bookID: record.id, finishedAt: newest.finishedAt, rating: newest.rating,
                                          review: newest.review, at: newest.updatedAt)
            review = newest
            changed = true
        }

        // Срок «дочитать к» (ADR-088): свежая правка побеждает, начало дня сливается.
        let localDeadline = record.deadlineUpdatedAt.map { SyncedDeadline(deadline: record.deadline, updatedAt: $0) }
        let deadline = SyncMerge.deadline(local: localDeadline, remote: states)
        if let deadline, deadline != localDeadline {
            await store.applySyncedDeadline(bookID: record.id, deadline.deadline, at: deadline.updatedAt)
            if deadline.updatedAt != localDeadline?.updatedAt || deadline.deadline?.day != localDeadline?.deadline?.day {
                changed = true
            }
        }

        // Бумажные страницы (ADR-097): объединение отметок, снятые не возвращаются.
        // От нарезки на главы не зависят — оценка идёт по доле книги.
        let paper = PaperEdition.merged([record.paperEdition].compactMap { $0 } + states.compactMap(\.paperEdition))
        if let paper, paper != record.paperEdition {
            await store.applySyncedPaperEdition(bookID: record.id, paper)
            if Set(paper.calibrations.map(\.id)) != Set((record.paperEdition?.calibrations ?? []).map(\.id)) { changed = true }
        }

        // Прочтения (ADR-099): объединение копий — перечитывание, начатое на Mac,
        // появляется и на iPhone. Места в нарезке не нужны: прочтения — это даты.
        let localPasses = record.readingPasses.map {
            SyncedPasses(passes: $0, updatedAt: record.readingPassesUpdatedAt ?? record.addedAt)
        }
        let passes = SyncMerge.passes(local: localPasses, remote: states)
        if let passes, passes.passes != localPasses?.passes {
            await store.applySyncedReadingPasses(bookID: record.id, passes.passes, at: passes.updatedAt)
            changed = true
        }

        // Маршруты чтения (ADR-108): места в знаках глав — только от копий в той же нарезке.
        let localRoutes = await store.readingRoutes(for: record.id)
        let routes = ReadingRoutes.merged([localRoutes].compactMap { $0 } + remote.compactMap(\.routes))
        if let routes, routes != localRoutes {
            await store.saveReadingRoutes(routes, for: record.id)
            changed = true
        }

        // Научные сведения (ADR-118): свежая правка побеждает; от нарезки не зависят.
        let localScholarly = SyncedScholarly(record)
        let scholarly = SyncedScholarly.newest(local: localScholarly, remote: states.compactMap(\.scholarly))
        if let scholarly, scholarly.updatedAt > (localScholarly?.updatedAt ?? .distantPast) {
            await store.applySyncedScholarly(bookID: record.id, scholarly)
            changed = true
        }

        // «Не сейчас» и «Не интересно» (ADR-121): свежая правка побеждает. От нарезки не зависит.
        let localMark = record.readNextMarkUpdatedAt.map { SyncedReadNextMark(mark: record.readNextMark, updatedAt: $0) }
        let readNext = SyncMerge.readNextMark(local: localMark, remote: states)
        if let readNext, readNext != localMark {
            await store.applySyncedReadNextMark(bookID: record.id, readNext.mark, at: readNext.updatedAt)
            changed = true
        }

        // Своя копия — со слитыми цитатами: устройство, которое давно не
        // включали, получит всё сразу, даже если другие уже убрали свои файлы.
        try await transport.push(BookSyncState(
            bookHash: record.contentHash, title: record.title, deviceID: device.id,
            deviceName: device.name, progress: progress, annotations: merged, review: review,
            spineVersion: record.spineVersion, deadline: deadline,
            chapters: markup, chaptersRevision: record.chaptersRevision, paperEdition: paper, passes: passes,
            routes: routes,
            textLayer: record.textLayer,
            scholarly: scholarly,
            readNext: readNext
        ))
        if changed {
            let id = record.id
            await MainActor.run {
                NotificationCenter.default.post(name: .syncDidUpdateBook, object: nil, userInfo: ["bookID": id])
            }
        }
        return changed
    }
}
