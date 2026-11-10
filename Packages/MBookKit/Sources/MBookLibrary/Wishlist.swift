import Foundation

extension Notification.Name {
    /// Список «Хочу прочитать» изменился: добавили, книга появилась на полке, пришло с другого устройства.
    public static let wishlistChanged = Notification.Name("MBookWishlistChanged")
}

/// «Хочу прочитать»: книга, которой ещё нет в библиотеке, — название, автор,
/// почему захотелось и кто посоветовал. Живёт отдельно от книг полки: у неё нет
/// файла и хеша, синхронизируется по id с метками удаления, как коллекции.
public struct WishlistItem: Codable, Hashable, Identifiable, Sendable {
    public let id: UUID
    public var title: String
    public var authors: [String]
    public var series: String?
    public var seriesIndex: Double?
    public var isbn: String?
    /// Почему захотелось прочитать.
    public var note: String?
    /// Кто посоветовал или откуда узнал: «Лена», «подкаст», «Goodreads».
    public var recommendedBy: String?
    /// Ссылка: страница книги, запись каталога, пост.
    public var link: URL?
    /// Обложка из каталога или со страницы — адрес; сама картинка кэшируется на устройстве.
    public var coverURL: URL?
    public let addedAt: Date
    /// Последняя правка — для синхронизации.
    public var updatedAt: Date
    /// Книга с таким названием и автором появилась на полке: её хеш и когда.
    public var shelvedHash: String?
    public var shelvedAt: Date?
    /// «Это не та книга»: хеши книг полки, с которыми запись совпадать не должна.
    public var ignoredHashes: [String]?

    public init(
        id: UUID = UUID(),
        title: String,
        authors: [String] = [],
        series: String? = nil,
        seriesIndex: Double? = nil,
        isbn: String? = nil,
        note: String? = nil,
        recommendedBy: String? = nil,
        link: URL? = nil,
        coverURL: URL? = nil,
        addedAt: Date = Date()
    ) {
        self.id = id
        self.title = title
        self.authors = authors
        self.series = series
        self.seriesIndex = seriesIndex
        self.isbn = isbn
        self.note = note
        self.recommendedBy = recommendedBy
        self.link = link
        self.coverURL = coverURL
        self.addedAt = addedAt
        updatedAt = addedAt
    }

    public var isShelved: Bool { shelvedAt != nil }

    public var authorLine: String {
        authors.isEmpty ? String(localized: "Автор неизвестен") : authors.joined(separator: ", ")
    }

    public var matchKey: BookMatching.Key { BookMatching.Key(title: title, authors: authors, isbn: isbn) }

    /// Строка поиска по каталогам: название и фамилия первого автора — полные
    /// имена и серия только сужают выдачу OPDS-поиска.
    public var searchQuery: String {
        let surname = authors.first.map { author -> String in
            if let comma = author.firstIndex(of: ",") { return String(author[..<comma]) }
            return author.split(separator: " ").last.map(String.init) ?? author
        } ?? ""
        let title = BookMatching.withoutSubtitle(title).trimmingCharacters(in: .whitespaces)
        return [title, surname].filter { !$0.isEmpty }.joined(separator: " ")
    }
}

/// Чистые правила списка — проверяются тестами без диска.
public enum Wishlist {
    /// Книги, которые появились на полке недавно, показываются отдельно с «Вернуть в список».
    public static let recentlyShelvedDays = 30

    /// Отметить записи, чьи книги уже на полке. Возвращает изменённый список и
    /// id отмеченных сейчас. Отмеченные раньше не трогаются.
    public static func reconcile(_ items: [WishlistItem], with books: [BookRecord], now: Date = Date()) -> (items: [WishlistItem], shelved: [UUID]) {
        guard !books.isEmpty else { return (items, []) }
        let keys = books.map { (book: $0, key: BookMatching.key($0)) }
        var result = items
        var shelved: [UUID] = []
        for index in result.indices where !result[index].isShelved {
            let item = result[index]
            let ignored = Set(item.ignoredHashes ?? [])
            let key = item.matchKey
            guard let match = keys.first(where: { !ignored.contains($0.book.contentHash) && BookMatching.matches(key, $0.key) }) else { continue }
            result[index].shelvedHash = match.book.contentHash
            result[index].shelvedAt = now
            result[index].updatedAt = now
            shelved.append(item.id)
        }
        return (result, shelved)
    }

    /// Ждут чтения — по дате добавления, свежие сверху.
    public static func pending(_ items: [WishlistItem]) -> [WishlistItem] {
        items.filter { !$0.isShelved }.sorted { $0.addedAt > $1.addedAt }
    }

    /// Появились на полке за последний месяц — их ещё можно вернуть в список.
    public static func recentlyShelved(_ items: [WishlistItem], now: Date = Date()) -> [WishlistItem] {
        items.filter { item in
            guard let date = item.shelvedAt else { return false }
            return now.timeIntervalSince(date) <= Double(recentlyShelvedDays) * 86400
        }
        .sorted { ($0.shelvedAt ?? .distantPast) > ($1.shelvedAt ?? .distantPast) }
    }

    /// «Это не та книга»: запись возвращается в список и больше не совпадает с этой книгой.
    public static func unshelve(_ item: WishlistItem, now: Date = Date()) -> WishlistItem {
        var item = item
        if let hash = item.shelvedHash {
            item.ignoredHashes = Array(Set((item.ignoredHashes ?? []) + [hash])).sorted()
        }
        item.shelvedHash = nil
        item.shelvedAt = nil
        item.updatedAt = now
        return item
    }
}

/// Слияние списков с разных устройств: по id, свежая правка побеждает,
/// удалённое позже последней правки не возвращается (как коллекции, ADR-027).
public enum ListMerge {
    public static func merged<Item: Identifiable & Sendable>(
        _ lists: [[Item]], deleted: [[UUID: Date]], updatedAt: (Item) -> Date
    ) -> (items: [Item], deleted: [UUID: Date]) where Item.ID == UUID {
        var tombstones: [UUID: Date] = [:]
        for list in deleted { for (id, date) in list { tombstones[id] = max(date, tombstones[id] ?? date) } }
        var byID: [UUID: Item] = [:]
        for list in lists {
            for item in list {
                if let current = byID[item.id], updatedAt(current) >= updatedAt(item) { continue }
                byID[item.id] = item
            }
        }
        let alive = byID.values.filter { item in tombstones[item.id].map { $0 < updatedAt(item) } ?? true }
            .sorted { $0.id.uuidString < $1.id.uuidString }
        return (alive, tombstones)
    }
}

// MARK: - Хранилище

extension LibraryStore {
    private var wishlistURL: URL { root.appendingPathComponent("wishlist.json") }
    private var wishlistDeletedURL: URL { root.appendingPathComponent("wishlist-deleted.json") }

    public func wishlist() -> [WishlistItem] {
        readJSON([WishlistItem].self, from: wishlistURL) ?? []
    }

    /// Удалённые записи: id → когда. Иначе запись вернулась бы с другого устройства.
    public func deletedWishlist() -> [UUID: Date] {
        readJSON([UUID: Date].self, from: wishlistDeletedURL) ?? [:]
    }

    /// Новая запись или правка существующей. Если книга уже на полке, запись
    /// сразу отмечается — возвращается как сохранилась.
    @discardableResult
    public func saveWishlistItem(_ item: WishlistItem) async throws -> WishlistItem {
        await load()
        var list = wishlist()
        var item = item
        item.updatedAt = max(Date(), item.updatedAt)
        if let index = list.firstIndex(where: { $0.id == item.id }) {
            list[index] = item
        } else {
            list.append(item)
        }
        let reconciled = Wishlist.reconcile(list, with: wishlistShelf)
        try writeWishlist(reconciled.items)
        return reconciled.items.first { $0.id == item.id } ?? item
    }

    /// Пачка новых записей (импорт истории): уже известные по id пропускаются.
    func addWishlistItems(_ items: [WishlistItem]) throws {
        var list = wishlist()
        let known = Set(list.map(\.id))
        list += items.filter { !known.contains($0.id) }
        try writeWishlist(Wishlist.reconcile(list, with: wishlistShelf).items)
    }

    /// Недостающие книги цикла (ADR-059): записи, которых ещё нет в списке ни по
    /// id, ни по названию с автором. Возвращает, сколько добавилось.
    @discardableResult
    public func addToWishlist(_ items: [WishlistItem]) async throws -> Int {
        await load()
        let list = wishlist()
        let known = Set(list.map(\.id))
        let keys = list.map(\.matchKey)
        let fresh = items.filter { item in
            !known.contains(item.id) && !keys.contains { BookMatching.matches(item.matchKey, $0) }
        }
        guard !fresh.isEmpty else { return 0 }
        try addWishlistItems(fresh)
        return fresh.count
    }

    public func deleteWishlistItems(_ ids: Set<UUID>) throws {
        var deleted = deletedWishlist()
        let now = Date()
        for id in ids { deleted[id] = now }
        try writeJSON(deleted, to: wishlistDeletedURL)
        try writeWishlist(wishlist().filter { !ids.contains($0.id) })
        for id in ids { try? FileManager.default.removeItem(at: wishlistCoverURL(id)) }
    }

    /// «Вернуть в список»: книга на полке оказалась не той.
    public func unshelveWishlistItem(_ id: UUID) throws {
        var list = wishlist()
        guard let index = list.firstIndex(where: { $0.id == id }) else { return }
        list[index] = Wishlist.unshelve(list[index])
        try writeWishlist(list)
    }

    /// Список после слияния с другими устройствами — целиком.
    public func replaceWishlist(_ items: [WishlistItem], deleted: [UUID: Date]) async throws {
        await load()
        try writeJSON(deleted, to: wishlistDeletedURL)
        try writeWishlist(Wishlist.reconcile(items, with: wishlistShelf).items)
    }

    /// С чем сверяется список: книги полки и бумажные книги (ADR-119) — купил бумажную,
    /// значит, она уже есть. У бумажной в записи вместо хеша файла `paper:<id>`.
    private var wishlistShelf: [BookRecord] { records + paperPlaceholders() }

    /// Сверить список с полкой: книги, которые на ней появились, уходят из списка.
    func reconcileWishlist() {
        let list = wishlist()
        guard list.contains(where: { !$0.isShelved }) else { return }
        let result = Wishlist.reconcile(list, with: wishlistShelf)
        guard !result.shelved.isEmpty else { return }
        try? writeWishlist(result.items)
    }

    // MARK: Обложки

    /// Обложка записи — на этом устройстве, по адресу из записи.
    public func wishlistCover(_ id: UUID) -> Data? {
        try? Data(contentsOf: wishlistCoverURL(id))
    }

    public func setWishlistCover(_ id: UUID, data: Data?) {
        let url = wishlistCoverURL(id)
        if let data {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
        } else {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private func wishlistCoverURL(_ id: UUID) -> URL {
        root.appendingPathComponent("Wishlist/\(id.uuidString).cover", isDirectory: false)
    }

    private func writeWishlist(_ list: [WishlistItem]) throws {
        try writeJSON(list.sorted { $0.addedAt < $1.addedAt }, to: wishlistURL)
        LibraryStore.post(.wishlistChanged)
    }

    // MARK: Общие JSON-файлы

    func readJSON<T: Decodable>(_ type: T.Type, from url: URL) -> T? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? Data(contentsOf: url)).flatMap { try? decoder.decode(type, from: $0) }
    }

    func writeJSON<T: Encodable>(_ value: T, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoder.encode(value).write(to: url, options: .atomic)
    }

    nonisolated static func post(_ name: Notification.Name) {
        Task { @MainActor in NotificationCenter.default.post(name: name, object: nil) }
    }
}
