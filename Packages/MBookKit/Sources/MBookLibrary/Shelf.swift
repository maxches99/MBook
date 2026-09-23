import Foundation

/// Своя полка: набор книг, собранный читателем («Отпуск», «Перечитать»). Хранится
/// отдельно от индекса книг — старый `library.json` читается без миграции.
public struct BookCollection: Sendable, Codable, Identifiable, Hashable {
    public let id: UUID
    public var name: String
    public var bookIDs: [UUID]
    public let createdAt: Date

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
    public enum Sort: String, CaseIterable, Sendable, Identifiable {
        case recent, added, title, author, progress

        public var id: String { rawValue }

        public var title: String {
            switch self {
            case .recent: "Недавние"
            case .added: "Дата добавления"
            case .title: "Название"
            case .author: "Автор"
            case .progress: "Прогресс"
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
    }

    /// Прочитанной считаем книгу, дочитанную почти до конца: последние страницы —
    /// благодарности и реклама, до них доходят не все.
    public static let finishedThreshold = 0.97

    public static func arrange(
        _ books: [BookRecord],
        sort: Sort,
        filter: Filter = .all,
        query: String = "",
        collections: [BookCollection] = []
    ) -> [BookRecord] {
        var result = books.filter { matches($0, filter: filter, collections: collections) }
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !query.isEmpty {
            result = result.filter { book in
                ([book.title, book.series ?? ""] + book.authors).contains { $0.localizedStandardContains(query) }
            }
        }
        return result.sorted(by: order(sort))
    }

    /// Серии полки по алфавиту — для фильтра.
    public static func series(in books: [BookRecord]) -> [String] {
        Set(books.compactMap { $0.series?.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty })
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    private static func matches(_ book: BookRecord, filter: Filter, collections: [BookCollection]) -> Bool {
        switch filter {
        case .all: true
        case .reading: book.progression > 0.001 && book.progression < finishedThreshold
        case .finished: book.progression >= finishedThreshold
        case .unread: book.progression <= 0.001
        case .collection(let id): collections.first { $0.id == id }?.bookIDs.contains(book.id) ?? false
        case .series(let name): book.series?.trimmingCharacters(in: .whitespaces) == name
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
