import Foundation
import MBookDomain
import MBookFormats
import MBookLibrary

/// Место чтения с одного устройства: где остановились, когда и на чём.
public struct SyncedProgress: Codable, Hashable, Sendable {
    public var locator: ReadingLocator
    public var updatedAt: Date
    public var deviceName: String

    public init(locator: ReadingLocator, updatedAt: Date, deviceName: String) {
        self.locator = locator
        self.updatedAt = updatedAt
        self.deviceName = deviceName
    }
}

/// Оценка, отзыв и отметка «прочитано» — побеждает последняя правка.
public struct SyncedReview: Codable, Hashable, Sendable {
    public var finishedAt: Date?
    public var rating: Int?
    public var review: String?
    public var updatedAt: Date

    public init(finishedAt: Date?, rating: Int?, review: String?, updatedAt: Date) {
        self.finishedAt = finishedAt
        self.rating = rating
        self.review = review
        self.updatedAt = updatedAt
    }
}

/// Срок «дочитать к» (ADR-088): свежая правка побеждает, снятый срок — тоже правка
/// (`deadline == nil`), поэтому снятое на одном устройстве не возвращается с другого.
public struct SyncedDeadline: Codable, Hashable, Sendable {
    public var deadline: ReadingDeadline?
    public var updatedAt: Date

    public init(deadline: ReadingDeadline?, updatedAt: Date) {
        self.deadline = deadline
        self.updatedAt = updatedAt
    }
}

/// Прочтения книги (ADR-099): у каждого устройства свои, сливаются объединением —
/// начатое перечитывание не теряется ни на одном устройстве. `updatedAt` — когда
/// прочтения на этом устройстве меняли в последний раз.
public struct SyncedPasses: Codable, Hashable, Sendable {
    public var passes: [ReadingPass]
    public var updatedAt: Date

    public init(passes: [ReadingPass], updatedAt: Date) {
        self.passes = passes
        self.updatedAt = updatedAt
    }
}

/// «Не сейчас» и «Не интересно» из «Что почитать» (ADR-121): свежая правка побеждает,
/// снятая пометка — тоже правка (`mark == nil`), как у срока.
public struct SyncedReadNextMark: Codable, Hashable, Sendable {
    public var mark: ReadNextMark?
    public var updatedAt: Date

    public init(mark: ReadNextMark?, updatedAt: Date) {
        self.mark = mark
        self.updatedAt = updatedAt
    }
}

/// Коллекция в синхронизации: состав — хешами книг, id в библиотеках разные.
public struct SyncedCollection: Codable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var createdAt: Date
    public var updatedAt: Date
    public var bookHashes: [String]
}

/// Общее для всей библиотеки: коллекции, умные полки, «Хочу прочитать» и история
/// чтения без файлов — у каждого списка свои метки удаления. У копий старых версий новых
/// списков нет — поля пустые.
public struct LibrarySyncState: Codable, Hashable, Sendable {
    public var deviceID: String
    public var deviceName: String
    public var collections: [SyncedCollection]
    public var deleted: [UUID: Date]
    public var wishlist: [WishlistItem]?
    public var wishlistDeleted: [UUID: Date]?
    public var history: [ReadingHistoryEntry]?
    public var historyDeleted: [UUID: Date]?
    /// Файлы книг, убранные как дубликаты (хеш → когда, ADR-077): из общей папки
    /// они на полку не возвращаются ни здесь, ни на других устройствах.
    public var removedBooks: [String: Date]?
    /// Умные полки (ADR-082): правила целиком — книг в них нет, состав считается на месте.
    public var smartShelves: [SmartCollection]?
    public var smartShelvesDeleted: [UUID: Date]?
    /// Дневник чтения (ADR-094): записи по дням, свежая правка дня побеждает.
    public var dayNotes: [DayNote]?
    public var dayNotesDeleted: [UUID: Date]?
    /// Бумажные книги (ADR-119): своя сущность, по id с метками удаления; выдачи
    /// внутри книги сливаются по своему id. Старые версии поля не видят и не теряют.
    public var paperBooks: [PaperBook]?
    public var paperBooksDeleted: [UUID: Date]?

    public init(
        deviceID: String, deviceName: String, collections: [SyncedCollection], deleted: [UUID: Date],
        wishlist: [WishlistItem]? = nil, wishlistDeleted: [UUID: Date]? = nil,
        history: [ReadingHistoryEntry]? = nil, historyDeleted: [UUID: Date]? = nil,
        removedBooks: [String: Date]? = nil,
        smartShelves: [SmartCollection]? = nil, smartShelvesDeleted: [UUID: Date]? = nil,
        dayNotes: [DayNote]? = nil, dayNotesDeleted: [UUID: Date]? = nil,
        paperBooks: [PaperBook]? = nil, paperBooksDeleted: [UUID: Date]? = nil
    ) {
        self.deviceID = deviceID
        self.deviceName = deviceName
        self.collections = collections
        self.deleted = deleted
        self.wishlist = wishlist
        self.wishlistDeleted = wishlistDeleted
        self.history = history
        self.historyDeleted = historyDeleted
        self.removedBooks = removedBooks
        self.smartShelves = smartShelves
        self.smartShelvesDeleted = smartShelvesDeleted
        self.dayNotes = dayNotes
        self.dayNotesDeleted = dayNotesDeleted
        self.paperBooks = paperBooks
        self.paperBooksDeleted = paperBooksDeleted
    }
}

/// Всё, что одно устройство знает о книге. Каждое устройство пишет только свою
/// копию и читает чужие — поэтому записи не конфликтуют даже в iCloud Drive,
/// где два одновременных сохранения одного файла дают «файл (2)».
public struct BookSyncState: Codable, Hashable, Sendable {
    /// Книга опознаётся по хешу файла: у одной книги на разных устройствах
    /// разные id в библиотеке, но один и тот же файл.
    public var bookHash: String
    public var title: String
    public var deviceID: String
    public var deviceName: String
    public var progress: SyncedProgress?
    public var annotations: BookAnnotations
    /// Нет у копий старых версий — тогда поле пустое.
    public var review: SyncedReview?
    /// Нарезка на главы, в которой места этой копии (`BookRecord.spineVersion`):
    /// копии в разных нарезках места друг другу не передают (ADR-061).
    public var spineVersion: Int?
    /// Срок «дочитать к» (ADR-088); у копий старых версий — нет.
    public var deadline: SyncedDeadline?
    /// Разметка глав этого устройства (ADR-085) — правило целиком, побеждает свежая.
    public var chapters: ChapterMarkup?
    /// Ревизия нарезки, в которой места этой копии; nil — главы как в файле.
    /// Как и `spineVersion`: копии в разных нарезках местами не обмениваются.
    public var chaptersRevision: UUID?
    /// Отметки бумажных страниц (ADR-097); у копий старых версий — нет.
    public var paperEdition: PaperEdition?
    /// Прочтения книги (ADR-099); у копий старых версий и у книг, которые явно не
    /// перечитывали, — нет: тогда прочтения выводятся из дат на каждом устройстве.
    public var passes: SyncedPasses?
    /// Маршруты чтения (ADR-108): выбранный, места по маршрутам, свои маршруты.
    /// У копий старых версий — нет.
    public var routes: ReadingRoutes?

    /// Слой текста, в котором места этой копии (ADR-109): PDF своей вёрсткой, исправленный
    /// текст. Как и нарезка: копии в разных слоях местами не обмениваются. Сами тумблеры
    /// не синхронизируются.
    public var textLayer: String?
    /// Научные сведения (ADR-118): блок целиком, свежая правка побеждает. У копий старых версий — нет.
    public var scholarly: SyncedScholarly?
    /// Пометка подбора «Что почитать» (ADR-121); у копий старых версий — нет.
    public var readNext: SyncedReadNextMark?

    public init(
        bookHash: String,
        title: String,
        deviceID: String,
        deviceName: String,
        progress: SyncedProgress?,
        annotations: BookAnnotations,
        review: SyncedReview? = nil,
        spineVersion: Int? = nil,
        deadline: SyncedDeadline? = nil,
        chapters: ChapterMarkup? = nil,
        chaptersRevision: UUID? = nil,
        paperEdition: PaperEdition? = nil,
        passes: SyncedPasses? = nil,
        routes: ReadingRoutes? = nil,
        textLayer: String? = nil,
        scholarly: SyncedScholarly? = nil,
        readNext: SyncedReadNextMark? = nil
    ) {
        self.scholarly = scholarly
        self.readNext = readNext
        self.routes = routes
        self.textLayer = textLayer
        self.paperEdition = paperEdition
        self.passes = passes
        self.chapters = chapters
        self.chaptersRevision = chaptersRevision
        self.bookHash = bookHash
        self.title = title
        self.deviceID = deviceID
        self.deviceName = deviceName
        self.progress = progress
        self.annotations = annotations
        self.review = review
        self.spineVersion = spineVersion
        self.deadline = deadline
    }
}

/// Это устройство: постоянный id и имя для подписи «читали на Mac».
public struct SyncDevice: Sendable, Hashable {
    public let id: String
    public let name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }

    /// Id создаётся один раз и живёт в настройках приложения.
    public static func current(name: String, defaults: UserDefaults = .standard) -> SyncDevice {
        let key = "sync.deviceID"
        if let id = defaults.string(forKey: key) { return SyncDevice(id: id, name: name) }
        let id = UUID().uuidString
        defaults.set(id, forKey: key)
        return SyncDevice(id: id, name: name)
    }
}

public enum SyncMerge {
    /// Самое свежее место чтения среди копий.
    public static func newestProgress(_ states: [BookSyncState]) -> SyncedProgress? {
        states.compactMap(\.progress).max { $0.updatedAt < $1.updatedAt }
    }

    public static func newestReview(_ states: [BookSyncState]) -> SyncedReview? {
        states.compactMap(\.review).max { $0.updatedAt < $1.updatedAt }
    }

    /// Срок книги: свежая правка побеждает; начало дня — общее у копий с тем же
    /// сроком (`createdAt`): за один день берётся место, что раньше по книге.
    public static func deadline(local: SyncedDeadline?, remote: [BookSyncState]) -> SyncedDeadline? {
        let all = [local].compactMap { $0 } + remote.compactMap(\.deadline)
        guard var newest = all.max(by: { $0.updatedAt < $1.updatedAt }) else { return nil }
        if let current = newest.deadline {
            let same = all.compactMap(\.deadline).filter { $0.createdAt == current.createdAt }
            newest.deadline?.dayStart = ReadingDeadline.mergedDayStart(same.map(\.dayStart))
        }
        return newest
    }

    /// Пометка «Что почитать» (ADR-121): свежая правка побеждает.
    public static func readNextMark(local: SyncedReadNextMark?, remote: [BookSyncState]) -> SyncedReadNextMark? {
        ([local].compactMap { $0 } + remote.compactMap(\.readNext)).max { $0.updatedAt < $1.updatedAt }
    }

    /// Коллекции всех устройств: по id, свежая правка побеждает, удалённая
    /// позже последней правки — не возвращается.
    public static func collections(_ states: [LibrarySyncState]) -> (collections: [SyncedCollection], deleted: [UUID: Date]) {
        var deleted: [UUID: Date] = [:]
        for state in states { for (id, date) in state.deleted { deleted[id] = max(date, deleted[id] ?? date) } }
        var byID: [UUID: SyncedCollection] = [:]
        for state in states {
            for collection in state.collections {
                if let current = byID[collection.id], current.updatedAt >= collection.updatedAt { continue }
                byID[collection.id] = collection
            }
        }
        let alive = byID.values.filter { collection in deleted[collection.id].map { $0 < collection.updatedAt } ?? true }
            .sorted { ($0.createdAt, $0.id.uuidString) < ($1.createdAt, $1.id.uuidString) }
        return (alive, deleted)
    }

    /// «Хочу прочитать» всех устройств: по id, свежая правка побеждает.
    public static func wishlist(_ states: [LibrarySyncState]) -> (items: [WishlistItem], deleted: [UUID: Date]) {
        ListMerge.merged(states.map { $0.wishlist ?? [] }, deleted: states.map { $0.wishlistDeleted ?? [:] }, updatedAt: \.updatedAt)
    }

    /// История чтения без файлов всех устройств.
    /// Метки убранных файлов всех устройств: по хешу — самая поздняя.
    public static func removedBooks(_ states: [LibrarySyncState]) -> [String: Date] {
        var removed: [String: Date] = [:]
        for state in states { for (hash, date) in state.removedBooks ?? [:] { removed[hash] = max(date, removed[hash] ?? date) } }
        return removed
    }

    public static func history(_ states: [LibrarySyncState]) -> (items: [ReadingHistoryEntry], deleted: [UUID: Date]) {
        ListMerge.merged(states.map { $0.history ?? [] }, deleted: states.map { $0.historyDeleted ?? [:] }, updatedAt: \.updatedAt)
    }

    /// Умные полки всех устройств — как коллекции: по id, свежая правка побеждает,
    /// удалённая позже последней правки не возвращается. Порядок — по созданию.
    public static func smartShelves(_ states: [LibrarySyncState]) -> (shelves: [SmartCollection], deleted: [UUID: Date]) {
        let merged = ListMerge.merged(
            states.map { $0.smartShelves ?? [] }, deleted: states.map { $0.smartShelvesDeleted ?? [:] },
            updatedAt: { $0.updatedAt ?? $0.createdAt ?? .distantPast }
        )
        let ordered = merged.items.sorted {
            ($0.createdAt ?? .distantPast, $0.id.uuidString) < ($1.createdAt ?? .distantPast, $1.id.uuidString)
        }
        return (ordered, merged.deleted)
    }

    /// Дневник чтения всех устройств: по дню, свежая правка побеждает, удалённая позже
    /// последней правки не возвращается (ADR-094).
    public static func dayNotes(_ states: [LibrarySyncState]) -> (notes: [DayNote], deleted: [UUID: Date]) {
        ReadingDiary.merged(states.map { $0.dayNotes ?? [] }, deleted: states.map { $0.dayNotesDeleted ?? [:] })
    }

    /// Бумажные книги всех устройств (ADR-119): по id, свежая правка побеждает, выдачи
    /// и страница — по своему времени.
    public static func paperBooks(_ states: [LibrarySyncState]) -> (items: [PaperBook], deleted: [UUID: Date]) {
        PaperBooks.merged(states.map { $0.paperBooks ?? [] }, deleted: states.map { $0.paperBooksDeleted ?? [:] })
    }

    /// Прочтения всех копий (ADR-099): объединение, время правки — самое позднее.
    /// nil — прочтений не сохранял никто.
    public static func passes(local: SyncedPasses?, remote: [BookSyncState]) -> SyncedPasses? {
        let all = [local].compactMap { $0 } + remote.compactMap(\.passes)
        guard let newest = all.map(\.updatedAt).max() else { return nil }
        let merged = all.map(\.passes).reduce([], ReadingPasses.merged)
        return SyncedPasses(passes: merged, updatedAt: newest)
    }

    /// Самая свежая разметка глав среди копий (ADR-085).
    public static func newestChapters(_ states: [BookSyncState]) -> ChapterMarkup? {
        states.compactMap(\.chapters).max { $0.updatedAt < $1.updatedAt }
    }

    public static func annotations(_ states: [BookSyncState], local: BookAnnotations) -> BookAnnotations {
        states.map(\.annotations).reduce(local, BookAnnotations.merged)
    }
}
