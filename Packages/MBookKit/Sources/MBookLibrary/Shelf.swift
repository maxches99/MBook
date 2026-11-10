import Foundation

/// Своя полка: набор книг, собранный читателем («Отпуск», «Перечитать»). Хранится
/// отдельно от индекса книг — старый `library.json` читается без миграции.
public struct BookCollection: Sendable, Codable, Identifiable, Hashable {
    public let id: UUID
    public var name: String
    public var bookIDs: [UUID]
    public let createdAt: Date
    /// Последняя правка (имя, состав) — для синхронизации между устройствами.
    public var updatedAt: Date?
    /// Книги коллекции, которых на этом устройстве нет, — хешами файлов:
    /// синхронизация не должна их терять, а когда книга появится, она встанет на место.
    public var pendingHashes: [String]?

    public init(id: UUID = UUID(), name: String, bookIDs: [UUID] = [], createdAt: Date = Date()) {
        self.id = id
        self.name = name
        self.bookIDs = bookIDs
        self.createdAt = createdAt
    }
}

/// Как показывать полку: порядок, отбор и поиск. Чистые функции — проверяются
/// тестами без интерфейса.
public enum Shelf {
    public enum Sort: String, CaseIterable, Codable, Sendable, Identifiable {
        case recent, added, title, author, progress

        public var id: String { rawValue }

        public var title: String {
            switch self {
            case .recent: String(localized: "Недавние")
            case .added: String(localized: "Дата добавления")
            case .title: String(localized: "Название")
            case .author: String(localized: "Автор")
            case .progress: String(localized: "Прогресс")
            }
        }
    }

    public enum Filter: Hashable, Sendable {
        case all
        case reading
        case finished
        case unread
        case collection(UUID)
        case series(String)
        case smart(UUID)
        /// «Хочу прочитать» — не книги полки, а список записей без файлов: на iPhone
        /// это отбор полки, на iPad и Mac — раздел боковой панели.
        case wishlist
        /// Общая семейная полка (ADR-081): тоже не книги полки, а книги общей папки;
        /// на iPhone — отбор, на iPad и Mac — раздел боковой панели.
        case familyShelf
        /// Бумажные книги (ADR-119): своя сущность без файлов — на iPhone отбор полки,
        /// на iPad и Mac — раздел боковой панели, как «Хочу прочитать».
        case paper
    }

    /// Прочитанной считаем книгу, дочитанную почти до конца: последние страницы —
    /// благодарности и реклама, до них доходят не все.
    public static let finishedThreshold = 0.97

    public static func arrange(
        _ books: [BookRecord],
        sort: Sort,
        filter: Filter = .all,
        query: String = "",
        collections: [BookCollection] = [],
        smart: [SmartCollection] = [],
        now: Date = Date(),
        context: SmartShelfContext = SmartShelfContext()
    ) -> [BookRecord] {
        var result: [BookRecord]
        var sort = sort
        if case .smart(let id) = filter {
            let rule = smart.first { $0.id == id }
            result = books.filter { rule?.matches($0, now: now, context: context) ?? false }
            // У умной полки может быть свой порядок (ADR-082).
            if let own = rule?.sort { sort = own }
        } else {
            result = books.filter { matches($0, filter: filter, collections: collections) }
        }
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !query.isEmpty {
            result = result.filter { book in
                ([book.title, book.series ?? ""] + book.authors).contains { $0.localizedStandardContains(query) }
            }
        }
        return result.sorted(by: order(sort))
    }

    /// Полка в выбранном порядке, запомненная до следующего изменения: `body` полки вызывается
    /// на каждый чих, а сортировка трёх тысяч книг по названию — 35 мс, по автору — 70 (ADR-068).
    /// Хранится в модели полки; `revision` растёт, когда меняются книги, коллекции, умные полки
    /// или сведения для них (`SmartShelfContext`).
    public struct Arrangement {
        private var key: Key?
        private var result: [BookRecord] = []

        private struct Key: Equatable {
            let revision: Int
            let sort: Sort
            let filter: Filter
            let query: String
            let focus: FocusFilter?
        }

        public init() {}

        public mutating func books(
            _ books: [BookRecord], revision: Int, sort: Sort, filter: Filter, query: String,
            collections: [BookCollection], smart: [SmartCollection], focus: FocusFilter? = nil,
            context: SmartShelfContext = SmartShelfContext()
        ) -> [BookRecord] {
            let current = Key(revision: revision, sort: sort, filter: filter, query: query, focus: focus)
            if key == current { return result }
            // Режим фокусировки только меняет представление: книги на месте.
            result = (focus ?? FocusFilter()).arrange(
                books, sort: sort, filter: filter, query: query, collections: collections, smart: smart, context: context
            )
            key = current
            return result
        }

        private var stackKey: Key?
        private var stackMode: SeriesStacking?
        private var stacked: [ShelfItem] = []

        /// Те же книги ячейками: серии стопками (ADR-115). Внутри отбора по серии и в
        /// поиске — каждая книга отдельно: там ищут конкретный выпуск.
        public mutating func items(
            _ books: [BookRecord], revision: Int, sort: Sort, filter: Filter, query: String,
            collections: [BookCollection], smart: [SmartCollection], focus: FocusFilter? = nil,
            context: SmartShelfContext = SmartShelfContext(), stacking: SeriesStacking
        ) -> [ShelfItem] {
            let arranged = self.books(books, revision: revision, sort: sort, filter: filter, query: query,
                                      collections: collections, smart: smart, focus: focus, context: context)
            if stackKey == key, stackMode == stacking { return stacked }
            var mode = stacking
            if case .series = filter { mode = .off }
            if !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { mode = .off }
            stacked = Shelf.stack(arranged, mode: mode)
            stackKey = key
            stackMode = stacking
            return stacked
        }
    }

    /// Серии полки по алфавиту — для фильтра.
    public static func series(in books: [BookRecord]) -> [String] {
        Set(books.compactMap { $0.series?.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty })
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    /// Книги той же серии по порядку: по номеру, без номера — по названию.
    public static func seriesBooks(of book: BookRecord, in books: [BookRecord]) -> [BookRecord] {
        guard let name = book.series?.trimmingCharacters(in: .whitespaces), !name.isEmpty else { return [] }
        return books
            .filter { $0.series?.trimmingCharacters(in: .whitespaces).localizedCaseInsensitiveCompare(name) == .orderedSame }
            .sorted { a, b in
                switch (a.seriesIndex, b.seriesIndex) {
                case let (x?, y?) where x != y: return x < y
                case (_?, nil): return true
                case (nil, _?): return false
                default: return a.sortTitle.localizedStandardCompare(b.sortTitle) == .orderedAscending
                }
            }
    }

    /// Что читать дальше: следующая по порядку книга серии, которую ещё не
    /// дочитали. Если номера неизвестны — следующая по названию.
    public static func nextInSeries(after book: BookRecord, in books: [BookRecord]) -> BookRecord? {
        let series = seriesBooks(of: book, in: books)
        guard let position = series.firstIndex(where: { $0.id == book.id }) else { return nil }
        return series[(position + 1)...].first { !$0.isFinished }
    }

    private static func matches(_ book: BookRecord, filter: Filter, collections: [BookCollection]) -> Bool {
        switch filter {
        case .all: true
        case .reading: book.progression > 0.001 && !book.isFinished
        case .finished: book.isFinished
        case .unread: book.progression <= 0.001
        case .collection(let id): collections.first { $0.id == id }?.bookIDs.contains(book.id) ?? false
        // Без учёта регистра и лишних пробелов — как собирается стопка серии (ADR-115).
        case .series(let name): seriesKey(book.series) == seriesKey(name)
        case .smart, .wishlist, .familyShelf, .paper: false
        }
    }

    private static func order(_ sort: Sort) -> (BookRecord, BookRecord) -> Bool {
        switch sort {
        case .recent:
            return { ($0.openedAt ?? $0.addedAt) > ($1.openedAt ?? $1.addedAt) }
        case .added:
            return { $0.addedAt > $1.addedAt }
        case .title:
            return { $0.sortTitle.localizedStandardCompare($1.sortTitle) == .orderedAscending }
        case .author:
            // По фамилии первого автора, внутри автора — серия по номеру, затем название.
            return { a, b in
                let left = surname(a), right = surname(b)
                if left != right { return left.localizedStandardCompare(right) == .orderedAscending }
                if a.series == b.series, let x = a.seriesIndex, let y = b.seriesIndex, x != y { return x < y }
                return a.sortTitle.localizedStandardCompare(b.sortTitle) == .orderedAscending
            }
        case .progress:
            return { $0.progression != $1.progression ? $0.progression > $1.progression
                : ($0.openedAt ?? $0.addedAt) > ($1.openedAt ?? $1.addedAt) }
        }
    }

    /// «Александр Сергеевич Пушкин» → «пушкин»; книги без автора — в конец.
    static func surname(_ book: BookRecord) -> String {
        guard let author = book.authors.first?.trimmingCharacters(in: .whitespaces), !author.isEmpty else {
            return "\u{10FFFF}"
        }
        if author.contains(",") { return String(author.split(separator: ",")[0]).lowercased() }
        return (author.split(separator: " ").last.map(String.init) ?? author).lowercased()
    }
}
