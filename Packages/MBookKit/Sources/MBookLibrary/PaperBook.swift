import Foundation

extension Notification.Name {
    /// Бумажные книги изменились: добавили, прочитали страницы, выдали, пришло с другого устройства.
    public static let paperBooksChanged = Notification.Name("MBookPaperBooksChanged")
}

/// Кому дал почитать бумажную книгу (ADR-119). Имя — как его написал человек или
/// взял из карточки контакта: адресная книга целиком никуда не загружается.
public struct PaperLoan: Codable, Hashable, Identifiable, Sendable {
    public let id: UUID
    public var borrower: String
    public var lentAt: Date
    /// Напомнить через столько недель; nil — не напоминать.
    public var remindAfterWeeks: Int?
    public var returnedAt: Date?
    public var note: String?
    /// Последняя правка — для слияния с другими устройствами.
    public var updatedAt: Date

    public init(id: UUID = UUID(), borrower: String, lentAt: Date = Date(), remindAfterWeeks: Int? = 4, note: String? = nil) {
        self.id = id
        self.borrower = borrower
        self.lentAt = lentAt
        self.remindAfterWeeks = remindAfterWeeks
        self.note = note
        updatedAt = lentAt
    }

    public var isOpen: Bool { returnedAt == nil }
}

/// Бумажная книга на полке (ADR-119): своя сущность рядом с файлами, «Хочу прочитать»
/// и историей прочитанного. У неё нет файла и хеша — синхронизируется по id с метками
/// удаления, как «Хочу прочитать»; прогресс — страницами, а не долей текста.
public struct PaperBook: Codable, Hashable, Identifiable, Sendable {
    public let id: UUID
    public var title: String
    public var authors: [String]
    public var series: String?
    public var seriesIndex: Double?
    /// ISBN-13 — со штрихкода, из каталога или руками.
    public var isbn: String?
    public var year: Int?
    public var publisher: String?
    public var language: String?
    public var tags: [String]?
    public var annotation: String?
    /// Обложка из каталога — адрес; картинка кэшируется на устройстве.
    public var coverURL: URL?
    /// Страница книги в каталоге (FantLab, Open Library).
    public var link: URL?
    /// Страниц в издании — из каталога или со слов человека в конце сессии.
    public var pageCount: Int?
    /// На какой странице остановился; nil — не начинал.
    public var currentPage: Int?
    /// Когда страница записана — свежая побеждает при слиянии сессий с разных устройств.
    public var pageUpdatedAt: Date?
    public var startedAt: Date?
    public var finishedAt: Date?
    public var rating: Int?
    public var review: String?
    public var note: String?
    /// Электронная копия на полке — хеш её файла (ADR-097: страница бумаги по месту в файле).
    public var ebookHash: String?
    /// «Это другая книга»: хеши файлов, с которыми связывать не надо.
    public var unlinkedHashes: [String]?
    /// Кому давал почитать — и открытые, и вернувшиеся.
    public var loans: [PaperLoan]?
    public let addedAt: Date
    public var updatedAt: Date

    public init(
        id: UUID = UUID(),
        title: String,
        authors: [String] = [],
        isbn: String? = nil,
        pageCount: Int? = nil,
        coverURL: URL? = nil,
        addedAt: Date = Date()
    ) {
        self.id = id
        self.title = title
        self.authors = authors
        self.isbn = isbn
        self.pageCount = pageCount
        self.coverURL = coverURL
        self.addedAt = addedAt
        updatedAt = addedAt
    }

    /// Хеш-заглушка для мест, где книга полки узнаётся по хешу («Хочу прочитать»):
    /// у файлов хеш — SHA-256 в hex, с ним не спутать.
    public var placeholderHash: String { PaperBook.hashPrefix + id.uuidString }
    public static let hashPrefix = "paper:"

    public var authorLine: String {
        authors.isEmpty ? String(localized: "Автор неизвестен") : authors.joined(separator: ", ")
    }

    public var matchKey: BookMatching.Key { BookMatching.Key(title: title, authors: authors, isbn: isbn) }

    /// Доля прочитанного по страницам.
    public var progression: Double {
        if finishedAt != nil { return 1 }
        guard let currentPage, let pageCount, pageCount > 0 else { return 0 }
        return min(max(Double(currentPage) / Double(pageCount), 0), 1)
    }

    public var isFinished: Bool { finishedAt != nil }
    public var isReading: Bool { !isFinished && (currentPage ?? 0) > 0 }
    /// Книга сейчас у кого-то.
    public var openLoan: PaperLoan? { (loans ?? []).filter(\.isOpen).max { $0.lentAt < $1.lentAt } }

    /// Запись в виде книги полки — для экранов, которые умеют только `BookRecord`:
    /// статистика, дневник, итоги года. Без файла, формат — заглушка.
    public var placeholderRecord: BookRecord {
        var record = BookRecord(
            id: id, title: title, authors: authors, series: series, seriesIndex: seriesIndex, language: language,
            format: .epub, fileName: "", fileSize: 0, contentHash: placeholderHash, hasCover: false,
            annotation: annotation, addedAt: addedAt, progression: progression
        )
        record.finishedAt = finishedAt
        record.rating = rating
        record.review = review
        record.isbn = isbn
        record.year = year
        record.publisher = publisher
        record.tags = tags
        return record
    }
}

/// Чистые правила бумажной полки — проверяются тестами без диска.
public enum PaperBooks {
    /// Слияние с другими устройствами: по id свежая правка побеждает, удалённое позже
    /// последней правки не возвращается; выдачи объединяются по своему id — запись
    /// «дал Лене» с телефона и «вернули» с Mac не теряют друг друга.
    public static func merged(_ lists: [[PaperBook]], deleted: [[UUID: Date]]) -> (items: [PaperBook], deleted: [UUID: Date]) {
        var loans: [UUID: [UUID: PaperLoan]] = [:]
        var pages: [UUID: (page: Int?, at: Date)] = [:]
        for list in lists {
            for book in list {
                for loan in book.loans ?? [] {
                    if let current = loans[book.id]?[loan.id], current.updatedAt >= loan.updatedAt { continue }
                    loans[book.id, default: [:]][loan.id] = loan
                }
                if let at = book.pageUpdatedAt, at > (pages[book.id]?.at ?? .distantPast) {
                    pages[book.id] = (book.currentPage, at)
                }
            }
        }
        var result = ListMerge.merged(lists, deleted: deleted, updatedAt: \.updatedAt)
        for index in result.items.indices {
            let id = result.items[index].id
            if let list = loans[id]?.values, !list.isEmpty {
                result.items[index].loans = list.sorted { ($0.lentAt, $0.id.uuidString) < ($1.lentAt, $1.id.uuidString) }
            }
            // Страница — по времени записи, а не по правке книги: прочитал на телефоне,
            // поправил название на Mac — страница с телефона остаётся.
            if let page = pages[id], page.at > (result.items[index].pageUpdatedAt ?? .distantPast) {
                result.items[index].currentPage = page.page
                result.items[index].pageUpdatedAt = page.at
            }
        }
        return result
    }

    /// Связать бумажные книги с электронными копиями на полке. Связь, которая уже
    /// есть, не трогается, пока её файл на этой полке; связь с файлом, которого здесь
    /// нет (он на другом устройстве), не стирается. Возвращает изменённый список и
    /// id связанных сейчас.
    public static func linked(_ items: [PaperBook], with books: [BookRecord], now: Date = Date()) -> (items: [PaperBook], linked: [UUID]) {
        let candidates = books.filter { !$0.contentHash.isEmpty && !$0.contentHash.hasPrefix(PaperBook.hashPrefix) }
        guard !candidates.isEmpty else { return (items, []) }
        let hashes = Set(candidates.map(\.contentHash))
        let keys = candidates.map { (book: $0, key: BookMatching.key($0)) }
        var result = items
        var linked: [UUID] = []
        for index in result.indices {
            let item = result[index]
            if let hash = item.ebookHash, hashes.contains(hash) { continue }
            let ignored = Set(item.unlinkedHashes ?? [])
            let key = item.matchKey
            guard let match = keys.first(where: { !ignored.contains($0.book.contentHash) && BookMatching.matches(key, $0.key) }),
                  match.book.contentHash != item.ebookHash else { continue }
            // Связь с файлом другого устройства не меняем на здешний двойник: обе — та же книга.
            if item.ebookHash != nil { continue }
            result[index].ebookHash = match.book.contentHash
            result[index].updatedAt = now
            linked.append(item.id)
        }
        return (result, linked)
    }

    /// «Это другая книга»: связь снимается и больше не ставится с этим файлом.
    public static func unlink(_ book: PaperBook, now: Date = Date()) -> PaperBook {
        var book = book
        if let hash = book.ebookHash {
            book.unlinkedHashes = Array(Set((book.unlinkedHashes ?? []) + [hash])).sorted()
        }
        book.ebookHash = nil
        book.updatedAt = now
        return book
    }

    /// Есть ли бумажная книга на полке: по ISBN, а без него — по названию и автору.
    public static func firstMatch(_ key: BookMatching.Key, in items: [PaperBook]) -> PaperBook? {
        items.first { BookMatching.matches(key, $0.matchKey) }
    }

    /// Разделы бумажной полки: читаю, выданы, не начатые, прочитанные.
    public struct Sections: Sendable {
        public var reading: [PaperBook] = []
        public var lent: [PaperBook] = []
        public var unread: [PaperBook] = []
        public var finished: [PaperBook] = []
    }

    public static func sections(_ items: [PaperBook], query: String = "") -> Sections {
        let query = query.trimmingCharacters(in: .whitespaces)
        let visible = query.isEmpty ? items : items.filter { book in
            ([book.title, book.series ?? "", book.note ?? "", book.isbn ?? "", book.openLoan?.borrower ?? ""] + book.authors)
                .contains { $0.localizedStandardContains(query) }
        }
        var sections = Sections()
        for book in visible {
            if book.openLoan != nil { sections.lent.append(book) }
            else if book.isFinished { sections.finished.append(book) }
            else if book.isReading { sections.reading.append(book) }
            else { sections.unread.append(book) }
        }
        sections.reading.sort { ($0.pageUpdatedAt ?? $0.updatedAt) > ($1.pageUpdatedAt ?? $1.updatedAt) }
        sections.lent.sort { ($0.openLoan?.lentAt ?? .distantPast) < ($1.openLoan?.lentAt ?? .distantPast) }
        sections.unread.sort { $0.addedAt > $1.addedAt }
        sections.finished.sort { ($0.finishedAt ?? .distantPast) > ($1.finishedAt ?? .distantPast) }
        return sections
    }

    /// Новая бумажная книга из карточки каталога: название, авторы, ISBN, обложка, страницы.
    public static func make(from card: PaperCatalog.Card, now: Date = Date()) -> PaperBook {
        var book = PaperBook(
            title: card.title, authors: card.authors, isbn: card.isbn, pageCount: card.pageCount,
            coverURL: card.coverURL, addedAt: now
        )
        book.series = card.series
        book.seriesIndex = card.seriesIndex
        book.year = card.year
        book.publisher = card.publisher
        book.language = card.language
        book.annotation = card.annotation
        book.tags = card.tags.isEmpty ? nil : Array(card.tags.prefix(8))
        book.link = card.link
        return book
    }
}

// MARK: - Хранилище

extension LibraryStore {
    private var paperBooksURL: URL { root.appendingPathComponent("paper-books.json") }
    private var paperBooksDeletedURL: URL { root.appendingPathComponent("paper-books-deleted.json") }

    public func paperBooks() -> [PaperBook] {
        readJSON([PaperBook].self, from: paperBooksURL) ?? []
    }

    public func paperBook(_ id: UUID) -> PaperBook? {
        paperBooks().first { $0.id == id }
    }

    /// Удалённые бумажные книги: id → когда. Иначе книга вернулась бы с другого устройства.
    public func deletedPaperBooks() -> [UUID: Date] {
        readJSON([UUID: Date].self, from: paperBooksDeletedURL) ?? [:]
    }

    /// Новая книга или правка. Связь с электронной копией ставится сразу; запись
    /// «Хочу прочитать» об этой книге уходит из списка — книга теперь есть.
    @discardableResult
    public func savePaperBook(_ book: PaperBook) async throws -> PaperBook {
        await load()
        var list = paperBooks()
        var book = book
        book.updatedAt = max(Date(), book.updatedAt)
        if let index = list.firstIndex(where: { $0.id == book.id }) {
            list[index] = book
        } else {
            list.append(book)
        }
        let linked = PaperBooks.linked(list, with: records)
        try writePaperBooks(linked.items)
        reconcileWishlist()
        return linked.items.first { $0.id == book.id } ?? book
    }

    /// Пачка новых книг — со снимка шкафа. Возвращает, сколько добавилось.
    @discardableResult
    public func addPaperBooks(_ books: [PaperBook]) async throws -> Int {
        await load()
        var list = paperBooks()
        let known = Set(list.map(\.id))
        let fresh = books.filter { !known.contains($0.id) }
        guard !fresh.isEmpty else { return 0 }
        list += fresh
        try writePaperBooks(PaperBooks.linked(list, with: records).items)
        reconcileWishlist()
        return fresh.count
    }

    public func deletePaperBooks(_ ids: Set<UUID>) throws {
        var deleted = deletedPaperBooks()
        let now = Date()
        for id in ids { deleted[id] = now }
        try writeJSON(deleted, to: paperBooksDeletedURL)
        try writePaperBooks(paperBooks().filter { !ids.contains($0.id) })
        for id in ids { try? FileManager.default.removeItem(at: paperCoverURL(id)) }
    }

    /// Изменить одну книгу на месте: страницы после сессии, выдача, связь.
    @discardableResult
    public func updatePaperBook(_ id: UUID, _ change: (inout PaperBook) -> Void) throws -> PaperBook? {
        var list = paperBooks()
        guard let index = list.firstIndex(where: { $0.id == id }) else { return nil }
        change(&list[index])
        list[index].updatedAt = max(Date(), list[index].updatedAt)
        try writePaperBooks(list)
        return list[index]
    }

    /// Книги после слияния с другими устройствами — целиком.
    public func replacePaperBooks(_ items: [PaperBook], deleted: [UUID: Date]) async throws {
        await load()
        try writeJSON(deleted, to: paperBooksDeletedURL)
        try writePaperBooks(PaperBooks.linked(items, with: records).items)
    }

    /// Сверить связи с полкой: на ней появилась электронная копия бумажной книги.
    func reconcilePaperLinks() {
        let list = paperBooks()
        guard !list.isEmpty else { return }
        let result = PaperBooks.linked(list, with: records)
        guard !result.linked.isEmpty else { return }
        try? writePaperBooks(result.items)
    }

    /// Бумажные книги в виде записей полки — для «Хочу прочитать» и экранов статистики.
    func paperPlaceholders() -> [BookRecord] {
        paperBooks().map(\.placeholderRecord)
    }

    // MARK: Обложки

    public func paperCover(_ id: UUID) -> Data? {
        try? Data(contentsOf: paperCoverURL(id))
    }

    public func setPaperCover(_ id: UUID, data: Data?) {
        let url = paperCoverURL(id)
        if let data {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
        } else {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private func paperCoverURL(_ id: UUID) -> URL {
        root.appendingPathComponent("PaperBooks/\(id.uuidString).cover", isDirectory: false)
    }

    private func writePaperBooks(_ list: [PaperBook]) throws {
        try writeJSON(list.sorted { $0.addedAt < $1.addedAt }, to: paperBooksURL)
        LibraryStore.post(.paperBooksChanged)
    }
}
