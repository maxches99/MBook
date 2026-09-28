import Foundation

/// Итоги года: дочитанные книги, часы, лучший месяц, самый длинный день и серия,
/// книга, которую читали дольше всех, любимые авторы и цитаты с заметками.
public struct YearRecap: Sendable {
    public struct FinishedBook: Sendable, Hashable, Identifiable {
        public let book: BookRecord
        public let finishedAt: Date
        /// Прочитана без файла — из истории Goodreads, StoryGraph, LiveLib.
        public var withoutFile = false
        public var id: UUID { book.id }
    }

    public let year: Int
    public let finished: [FinishedBook]
    public let totalSeconds: Double
    public let pages: Int
    /// Минуты по месяцам, январь — первый.
    public let monthlySeconds: [Double]
    public let longestDay: (date: Date, seconds: Double)?
    public let longestStreak: Int
    public let topBook: (book: BookRecord, seconds: Double)?
    public let topAuthors: [(name: String, books: Int)]
    public let quotes: [(text: String, book: String)]
    public let goal: Int

    public var goalFraction: Double { goal > 0 ? min(Double(finished.count) / Double(goal), 1) : 0 }
    public var bestMonth: Int? {
        guard let max = monthlySeconds.max(), max > 0 else { return nil }
        return monthlySeconds.firstIndex(of: max)
    }

    /// Когда книга дочитана: отметка «прочитано», а у книг, дочитанных до неё, —
    /// первая сессия, после которой прогресс перевалил за порог.
    public static func finishDate(_ book: BookRecord, sessions: [ReadingSession]) -> Date? {
        if let finishedAt = book.finishedAt { return finishedAt }
        guard book.progression >= Shelf.finishedThreshold else { return nil }
        return sessions.filter { $0.bookID == book.id && $0.endProgression >= Shelf.finishedThreshold }
            .map(\.endedAt).min()
    }

    /// Сколько книг дочитано за год — с книгами без файла. Для цели на год.
    public static func finishedCount(
        year: Int, books: [BookRecord], sessions: [ReadingSession], history: [ReadingHistoryEntry],
        calendar: Calendar = .current
    ) -> Int {
        let inYear = { (date: Date) in calendar.component(.year, from: date) == year }
        return books.filter { finishDate($0, sessions: sessions).map(inYear) ?? false }.count
            + history.filter { $0.finishedAt.map(inYear) ?? false }.count
    }

    /// Годы, за которые есть что показать: чтение в MBook и история из других сервисов.
    public static func years(sessions: [ReadingSession], history: [ReadingHistoryEntry], now: Date = Date(),
                             calendar: Calendar = .current) -> [Int] {
        Array(Set(sessions.map { calendar.component(.year, from: $0.startedAt) }
            + history.compactMap { $0.finishedAt.map { calendar.component(.year, from: $0) } }
            + [calendar.component(.year, from: now)])).sorted()
    }

    public static func make(
        year: Int,
        books: [BookRecord],
        sessions: [ReadingSession],
        highlights: [UUID: [Highlight]],
        goal: Int,
        history: [ReadingHistoryEntry] = [],
        calendar: Calendar = .current
    ) -> YearRecap {
        let inYear = { (date: Date) in calendar.component(.year, from: date) == year }
        let yearSessions = sessions.filter { inYear($0.startedAt) }
        let byID = Dictionary(uniqueKeysWithValues: books.map { ($0.id, $0) })

        // Прочитанное без файла — в книги года, но не во время: его никто не мерил.
        let finished = (books.compactMap { book -> FinishedBook? in
            guard let date = finishDate(book, sessions: sessions), inYear(date) else { return nil }
            return FinishedBook(book: book, finishedAt: date)
        } + history.compactMap { entry -> FinishedBook? in
            guard let date = entry.finishedAt, inYear(date) else { return nil }
            return FinishedBook(book: entry.placeholderRecord, finishedAt: date, withoutFile: true)
        })
        .sorted { $0.finishedAt < $1.finishedAt }

        var monthly = [Double](repeating: 0, count: 12)
        var daily: [Date: Double] = [:]
        for session in yearSessions {
            monthly[calendar.component(.month, from: session.startedAt) - 1] += session.activeSeconds
            daily[calendar.startOfDay(for: session.startedAt), default: 0] += session.activeSeconds
        }
        let longestDay = daily.max { $0.value < $1.value }.map { (date: $0.key, seconds: $0.value) }

        // Самая длинная серия дней с чтением хотя бы минуту.
        var longest = 0
        var current = 0
        var previous: Date?
        for day in daily.filter({ $0.value >= 60 }).keys.sorted() {
            if let previous, calendar.dateComponents([.day], from: previous, to: day).day == 1 {
                current += 1
            } else {
                current = 1
            }
            longest = max(longest, current)
            previous = day
        }

        let perBook = Dictionary(grouping: yearSessions, by: \.bookID).mapValues { $0.reduce(0) { $0 + $1.activeSeconds } }
        let topBook = perBook.max { $0.value < $1.value }.flatMap { id, seconds in byID[id].map { (book: $0, seconds: seconds) } }

        var authors: [String: Int] = [:]
        for item in finished { for author in item.book.authors { authors[author, default: 0] += 1 } }
        let topAuthors = authors.sorted { ($0.value, $1.key) > ($1.value, $0.key) }.prefix(3).map { (name: $0.key, books: $0.value) }

        // Цитаты года: сначала с заметками — к ним возвращались мыслью.
        let quotes = highlights.flatMap { id, list in
            list.filter { inYear($0.createdAt) && $0.text.count <= 280 }.map { (highlight: $0, book: byID[id]?.title ?? "") }
        }
        .sorted { ($0.highlight.note != nil ? 0 : 1, $0.highlight.createdAt) < ($1.highlight.note != nil ? 0 : 1, $1.highlight.createdAt) }
        .prefix(5)
        .map { (text: $0.highlight.text, book: $0.book) }

        return YearRecap(
            year: year, finished: finished,
            totalSeconds: yearSessions.reduce(0) { $0 + $1.activeSeconds },
            pages: yearSessions.reduce(0) { $0 + $1.pagesForward },
            monthlySeconds: monthly, longestDay: longestDay, longestStreak: longest,
            topBook: topBook, topAuthors: Array(topAuthors), quotes: Array(quotes), goal: goal
        )
    }
}
