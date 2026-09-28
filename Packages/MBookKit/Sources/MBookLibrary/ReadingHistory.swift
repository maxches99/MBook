import Foundation

/// Книга, прочитанная без файла в MBook: пришла из истории Goodreads, StoryGraph
/// или LiveLib. Считается в цели на год, в «Итогах года» и в числе прочитанных
/// книг, но не во времени чтения — его никто не мерил.
public struct ReadingHistoryEntry: Codable, Hashable, Identifiable, Sendable {
    /// Устойчивый id из источника и строки экспорта: повторный импорт того же
    /// файла находит ту же запись, а не заводит новую (`BookMatching.stableID`).
    public let id: UUID
    public var title: String
    public var authors: [String]
    public var isbn: String?
    /// Когда дочитана. Нет — прочитана когда-то: в годы не попадает, в общее число — да.
    public var finishedAt: Date?
    /// Оценка 1–5 в шкале MBook.
    public var rating: Int?
    public var review: String?
    /// Откуда пришла: «Goodreads», «StoryGraph», «LiveLib».
    public var source: String
    public let addedAt: Date
    public var updatedAt: Date

    public init(
        id: UUID = UUID(),
        title: String,
        authors: [String],
        isbn: String? = nil,
        finishedAt: Date? = nil,
        rating: Int? = nil,
        review: String? = nil,
        source: String,
        addedAt: Date = Date()
    ) {
        self.id = id
        self.title = title
        self.authors = authors
        self.isbn = isbn
        self.finishedAt = finishedAt
        self.rating = rating
        self.review = review
        self.source = source
        self.addedAt = addedAt
        updatedAt = addedAt
    }

    public var authorLine: String {
        authors.isEmpty ? String(localized: "Автор неизвестен") : authors.joined(separator: ", ")
    }

    public var matchKey: BookMatching.Key { BookMatching.Key(title: title, authors: authors, isbn: isbn) }

    /// Запись в виде книги — для «Итогов года», где дочитанное показывается списком
    /// книг. Файла у неё нет: открыть её нельзя, и в полку она не попадает.
    public var placeholderRecord: BookRecord {
        var record = BookRecord(
            id: id, title: title, authors: authors, format: .epub, fileName: "", fileSize: 0,
            contentHash: "", hasCover: false, addedAt: addedAt, progression: 1
        )
        record.finishedAt = finishedAt
        record.rating = rating
        record.review = review
        record.isbn = isbn
        return record
    }
}

extension LibraryStore {
    private var historyURL: URL { root.appendingPathComponent("reading-history.json") }
    private var historyDeletedURL: URL { root.appendingPathComponent("reading-history-deleted.json") }

    public func readingHistory() -> [ReadingHistoryEntry] {
        readJSON([ReadingHistoryEntry].self, from: historyURL) ?? []
    }

    public func deletedReadingHistory() -> [UUID: Date] {
        readJSON([UUID: Date].self, from: historyDeletedURL) ?? [:]
    }

    /// Добавить или обновить записи (по id).
    public func saveReadingHistory(_ entries: [ReadingHistoryEntry]) throws {
        guard !entries.isEmpty else { return }
        var list = readingHistory()
        for entry in entries {
            if let index = list.firstIndex(where: { $0.id == entry.id }) {
                list[index] = entry
            } else {
                list.append(entry)
            }
        }
        try writeHistory(list)
    }

    public func deleteReadingHistory(_ ids: Set<UUID>) throws {
        var deleted = deletedReadingHistory()
        let now = Date()
        for id in ids { deleted[id] = now }
        try writeJSON(deleted, to: historyDeletedURL)
        try writeHistory(readingHistory().filter { !ids.contains($0.id) })
    }

    /// История после слияния с другими устройствами — целиком.
    public func replaceReadingHistory(_ entries: [ReadingHistoryEntry], deleted: [UUID: Date]) throws {
        try writeJSON(deleted, to: historyDeletedURL)
        try writeHistory(entries)
    }

    private func writeHistory(_ list: [ReadingHistoryEntry]) throws {
        try writeJSON(list.sorted { ($0.finishedAt ?? $0.addedAt, $0.id.uuidString) < ($1.finishedAt ?? $1.addedAt, $1.id.uuidString) },
                      to: historyURL)
    }
}
