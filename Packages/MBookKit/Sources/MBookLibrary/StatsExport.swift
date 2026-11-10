import Foundation
import MBookDomain

/// За какой срок выгружать статистику (ADR-094).
public enum StatsExportPeriod: Hashable, Sendable {
    case all
    case year(Int)
    /// Месяц 1…12.
    case month(year: Int, month: Int)
    /// Дни с первого по последний включительно.
    case custom(from: Date, through: Date)

    /// Начало и конец (не включается) в часовом поясе календаря; nil — всё время.
    public func interval(calendar: Calendar) -> DateInterval? {
        switch self {
        case .all:
            return nil
        case .year(let year):
            return RecapPeriod.year(year).interval(calendar: calendar)
        case .month(let year, let month):
            return RecapPeriod.month(year: year, month: month).interval(calendar: calendar)
        case .custom(let from, let through):
            let start = calendar.startOfDay(for: min(from, through))
            let last = calendar.startOfDay(for: max(from, through))
            let end = calendar.date(byAdding: .day, value: 1, to: last) ?? last
            return DateInterval(start: start, end: end)
        }
    }

    var kind: String {
        switch self {
        case .all: "all"
        case .year: "year"
        case .month: "month"
        case .custom: "custom"
        }
    }
}

/// Вид CSV: разделитель, BOM для Excel, десятичный знак.
public struct CSVFormat: Hashable, Sendable {
    public var delimiter: Character
    /// UTF-8 с BOM: без него Excel на Windows читает русский текст как Windows-1251.
    public var byteOrderMark: Bool

    public init(delimiter: Character = ",", byteOrderMark: Bool = false) {
        self.delimiter = delimiter
        self.byteOrderMark = byteOrderMark
    }

    public static let standard = CSVFormat()
    /// Русский Excel ждёт «;» между полями и запятую в дробях.
    public static let russianExcel = CSVFormat(delimiter: ";", byteOrderMark: true)

    /// С «;» дроби пишутся через запятую — как их ждёт русский Excel; с «,» — через точку.
    public var decimalSeparator: String { delimiter == ";" ? "," : "." }
}

/// Запись CSV по RFC 4180: поля через разделитель, строки через CRLF; поле с
/// разделителем, кавычкой или переводом строки — в кавычках, кавычка внутри удвоена.
public enum CSVWriter {
    public static func escape(_ field: String, delimiter: Character = ",") -> String {
        let needsQuotes = field.contains { $0 == delimiter || $0 == "\"" || $0 == "\n" || $0 == "\r" || $0 == "\r\n" }
        guard needsQuotes else { return field }
        return "\"" + field.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    public static func text(header: [String], rows: [[String]], delimiter: Character = ",") -> String {
        ([header] + rows)
            .map { $0.map { escape($0, delimiter: delimiter) }.joined(separator: String(delimiter)) + "\r\n" }
            .joined()
    }

    public static func data(header: [String], rows: [[String]], format: CSVFormat = .standard) -> Data {
        var data = format.byteOrderMark ? Data([0xEF, 0xBB, 0xBF]) : Data()
        data.append(Data(text(header: header, rows: rows, delimiter: format.delimiter).utf8))
        return data
    }
}

/// Экспорт статистики чтения (ADR-094): сессии, дни, книги — CSV; всё вместе — JSON
/// по схеме `mbook.reading-stats` версии 1 (описана в ADR-094); библиотека — CSV в
/// формате экспорта Goodreads, который понимает импорт истории (ADR-056).
/// Чистые функции от статистики, книг и дневника — без файлов книг и сети.
public enum StatsExport {
    public static let schema = "mbook.reading-stats"
    /// Формат бумажной книги и её сессий в экспорте (ADR-119).
    public static let paperFormat = "paper"
    public static let schemaVersion = 1

    /// Что есть на устройстве.
    public struct Input: Sendable {
        public var books: [BookRecord]
        public var sessions: [ReadingSession]
        public var history: [ReadingHistoryEntry]
        public var wishlist: [WishlistItem]
        public var annotations: [UUID: BookAnnotations]
        public var notes: [DayNote]
        /// Бумажные книги (ADR-119): их сессии — с видом `paper`, сами — строками книг.
        public var paper: [PaperBook]
        /// Имя этого устройства: статистика не синхронизируется, все сессии — отсюда.
        public var deviceName: String

        public init(
            books: [BookRecord], sessions: [ReadingSession], history: [ReadingHistoryEntry] = [],
            wishlist: [WishlistItem] = [], annotations: [UUID: BookAnnotations] = [:], notes: [DayNote] = [],
            paper: [PaperBook] = [], deviceName: String
        ) {
            self.books = books
            self.sessions = sessions
            self.history = history
            self.wishlist = wishlist
            self.annotations = annotations
            self.notes = notes
            self.paper = paper
            self.deviceName = deviceName
        }
    }

    public enum File: String, CaseIterable, Identifiable, Sendable {
        case sessions, days, books, json, goodreads
        public var id: String { rawValue }

        public var fileName: String {
            switch self {
            case .sessions: "mbook-sessions.csv"
            case .days: "mbook-days.csv"
            case .books: "mbook-books.csv"
            case .json: "mbook-reading-stats.json"
            case .goodreads: "mbook-goodreads.csv"
            }
        }
    }

    // MARK: - Схема JSON (версия 1)

    public struct Period: Codable, Hashable, Sendable {
        /// all, year, month, custom.
        public var kind: String
        /// ISO 8601 с поясом; у «всего времени» нет.
        public var start: String?
        /// Конец не включается.
        public var end: String?
    }

    public struct SessionRow: Codable, Hashable, Sendable {
        public var id: String
        public var start: String
        public var end: String
        public var bookID: String
        public var title: String
        public var authors: [String]
        public var format: String
        /// reading, listening, rsvp, read-aloud.
        public var kind: String
        public var activeMinutes: Double
        public var rsvpMinutes: Double
        public var readAloudMinutes: Double
        public var characters: Int
        /// Знаки / 1800; у комиксов и сканов — перелистанные страницы.
        public var conventionalPages: Double
        public var pagesTurned: Int
        public var startPercent: Double
        public var endPercent: Double
        public var device: String
    }

    public struct DayRow: Codable, Hashable, Sendable {
        /// yyyy-MM-dd в часовом поясе экспорта.
        public var date: String
        public var readingMinutes: Double
        public var listeningMinutes: Double
        public var sessions: Int
        public var books: [String]
        public var conventionalPages: Double
        public var highlights: Int
        public var mood: String?
        public var note: String?
    }

    public struct BookRow: Codable, Hashable, Sendable {
        public var id: String
        public var title: String
        public var authors: [String]
        public var isbn: String?
        public var format: String?
        /// MBook — книга на полке; Goodreads, StoryGraph, LiveLib — прочитано без файла (ADR-056).
        public var source: String
        /// finished, reading, not-started.
        public var status: String
        public var progressPercent: Double
        public var addedAt: String?
        public var firstReadAt: String?
        public var lastReadAt: String?
        public var finishedAt: String?
        public var rating: Int?
        public var review: String?
        public var minutes: Double
        public var sessions: Int
        public var conventionalPages: Double
        public var highlights: Int
    }

    public struct DiaryRow: Codable, Hashable, Sendable {
        public var date: String
        public var text: String
        public var mood: String?
        public var updatedAt: String
    }

    public struct Document: Codable, Hashable, Sendable {
        public var schema: String
        public var schemaVersion: Int
        public var exportedAt: String
        /// Идентификатор пояса (Europe/Moscow): по нему считались дни.
        public var timeZone: String
        public var device: String
        public var period: Period
        public var sessions: [SessionRow]
        public var days: [DayRow]
        public var books: [BookRow]
        public var diary: [DiaryRow]
    }

    // MARK: - Сборка

    static func timestamp(_ date: Date, calendar: Calendar) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = calendar.timeZone
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }

    static func minutes(_ seconds: Double) -> Double { (seconds / 6).rounded() / 10 }
    static func rounded(_ value: Double) -> Double { (value * 10).rounded() / 10 }

    public static func document(
        _ input: Input, period: StatsExportPeriod, now: Date = Date(), calendar: Calendar = .current
    ) -> Document {
        let interval = period.interval(calendar: calendar)
        let inPeriod = { (date: Date) in interval.map { date >= $0.start && date < $0.end } ?? true }
        let byID = Dictionary((input.books + input.paper.map(\.placeholderRecord)).map { ($0.id, $0) },
                              uniquingKeysWith: { first, _ in first })
        let stamp = { (date: Date) in timestamp(date, calendar: calendar) }

        // Сессии — целиком, если хоть кусок попал в период; дни и книги — только куски внутри.
        var sessionRows: [SessionRow] = []
        var days: [Date: (reading: Double, listening: Double, sessions: Int, books: [UUID], pages: Double)] = [:]
        var perBook: [UUID: (seconds: Double, sessions: Int, pages: Double)] = [:]
        for session in input.sessions.sorted(by: { ($0.startedAt, $0.id.uuidString) < ($1.startedAt, $1.id.uuidString) }) {
            let record = byID[session.bookID]
            let isAudio = record?.format.isAudio ?? false
            let slices = ReadingDiary.slices(session, calendar: calendar).filter { inPeriod($0.start) }
            guard !slices.isEmpty else { continue }
            let pages = ReadingDiary.pages(session)
            sessionRows.append(SessionRow(
                id: session.id.uuidString, start: stamp(session.startedAt), end: stamp(session.endedAt),
                bookID: session.bookID.uuidString, title: record?.title ?? "", authors: record?.authors ?? [],
                format: session.paper != nil ? paperFormat : record?.format.rawValue ?? "", kind: session.kind(isAudio: isAudio).rawValue,
                activeMinutes: minutes(session.activeSeconds), rsvpMinutes: minutes(session.rapidSeconds ?? 0),
                readAloudMinutes: minutes(session.aloudSeconds ?? 0), characters: session.charactersRead,
                conventionalPages: rounded(pages), pagesTurned: session.pagesForward,
                startPercent: rounded(session.startProgression * 100), endPercent: rounded(session.endProgression * 100),
                device: input.deviceName
            ))
            var counted = false
            for slice in slices {
                let seconds = session.activeSeconds * slice.share
                var day = days[slice.day] ?? (0, 0, 0, [], 0)
                if isAudio { day.listening += seconds } else { day.reading += seconds }
                day.sessions += 1
                if !day.books.contains(session.bookID) { day.books.append(session.bookID) }
                day.pages += pages * slice.share
                days[slice.day] = day
                var book = perBook[session.bookID] ?? (0, 0, 0)
                book.seconds += seconds
                book.pages += pages * slice.share
                if !counted { book.sessions += 1; counted = true }
                perBook[session.bookID] = book
            }
        }

        // Цитаты по дням и книгам — по дате выделения.
        var highlightsByDay: [Date: Int] = [:]
        var highlightsByBook: [UUID: Int] = [:]
        for (bookID, annotations) in input.annotations {
            for highlight in annotations.highlights where inPeriod(highlight.createdAt) {
                highlightsByDay[calendar.startOfDay(for: highlight.createdAt), default: 0] += 1
                highlightsByBook[bookID, default: 0] += 1
            }
        }

        // Записи дневника — по своему дню; день с записью без чтения — тоже строка.
        let notes = input.notes.filter { note in
            guard let date = ReadingDiary.date(forKey: note.day, calendar: calendar) else { return false }
            return inPeriod(date)
        }
        let notesByDay = Dictionary(notes.compactMap { note in
            ReadingDiary.date(forKey: note.day, calendar: calendar).map { ($0, note) }
        }, uniquingKeysWith: { first, _ in first })
        let dayKeys = Set(days.keys).union(highlightsByDay.keys).union(notesByDay.keys).sorted()
        let dayRows = dayKeys.map { date -> DayRow in
            let day = days[date]
            let note = notesByDay[date]
            let text = note?.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return DayRow(
                date: ReadingDiary.key(for: date, calendar: calendar),
                readingMinutes: minutes(day?.reading ?? 0), listeningMinutes: minutes(day?.listening ?? 0),
                sessions: day?.sessions ?? 0, books: (day?.books ?? []).map { byID[$0]?.title ?? "" },
                conventionalPages: rounded(day?.pages ?? 0), highlights: highlightsByDay[date] ?? 0,
                mood: note?.mood, note: (text ?? "").isEmpty ? nil : text
            )
        }

        // Книги: читали в период или дочитали в нём; за всё время — вся полка.
        let sessionsByBook = Dictionary(grouping: input.sessions, by: \.bookID)
        var bookRows: [BookRow] = []
        for book in input.books.sorted(by: { ($0.addedAt, $0.id.uuidString) < ($1.addedAt, $1.id.uuidString) }) {
            let own = sessionsByBook[book.id] ?? []
            let finished = YearRecap.finishDate(book, sessions: own)
            let stats = perBook[book.id]
            let include = interval == nil || stats != nil || finished.map(inPeriod) == true
            guard include else { continue }
            let status = finished != nil || book.isFinished ? "finished" : (book.progression > 0.001 || !own.isEmpty ? "reading" : "not-started")
            bookRows.append(BookRow(
                id: book.id.uuidString, title: book.title, authors: book.authors, isbn: book.isbn,
                format: book.format.rawValue, source: "MBook", status: status,
                progressPercent: rounded(book.progression * 100), addedAt: stamp(book.addedAt),
                firstReadAt: own.map(\.startedAt).min().map(stamp), lastReadAt: own.map(\.endedAt).max().map(stamp),
                finishedAt: finished.map(stamp), rating: book.rating, review: book.review,
                minutes: minutes(stats?.seconds ?? 0), sessions: stats?.sessions ?? 0,
                conventionalPages: rounded(stats?.pages ?? 0), highlights: highlightsByBook[book.id] ?? 0
            ))
        }
        for paper in input.paper.sorted(by: { ($0.addedAt, $0.id.uuidString) < ($1.addedAt, $1.id.uuidString) }) {
            let own = sessionsByBook[paper.id] ?? []
            let finished = paper.finishedAt
            let stats = perBook[paper.id]
            guard interval == nil || stats != nil || finished.map(inPeriod) == true else { continue }
            let status = paper.isFinished ? "finished" : (paper.isReading || !own.isEmpty ? "reading" : "not-started")
            bookRows.append(BookRow(
                id: paper.id.uuidString, title: paper.title, authors: paper.authors, isbn: paper.isbn,
                format: paperFormat, source: "MBook", status: status,
                progressPercent: rounded(paper.progression * 100), addedAt: stamp(paper.addedAt),
                firstReadAt: own.map(\.startedAt).min().map(stamp), lastReadAt: own.map(\.endedAt).max().map(stamp),
                finishedAt: finished.map(stamp), rating: paper.rating, review: paper.review,
                minutes: minutes(stats?.seconds ?? 0), sessions: stats?.sessions ?? 0,
                conventionalPages: rounded(stats?.pages ?? 0), highlights: 0
            ))
        }
        for entry in input.history.sorted(by: { ($0.finishedAt ?? $0.addedAt) < ($1.finishedAt ?? $1.addedAt) }) {
            guard interval == nil || entry.finishedAt.map(inPeriod) == true else { continue }
            bookRows.append(BookRow(
                id: entry.id.uuidString, title: entry.title, authors: entry.authors, isbn: entry.isbn, format: nil,
                source: entry.source, status: "finished", progressPercent: 100, addedAt: stamp(entry.addedAt),
                firstReadAt: nil, lastReadAt: nil, finishedAt: entry.finishedAt.map(stamp),
                rating: entry.rating, review: entry.review, minutes: 0, sessions: 0, conventionalPages: 0, highlights: 0
            ))
        }

        return Document(
            schema: schema, schemaVersion: schemaVersion, exportedAt: stamp(now),
            timeZone: calendar.timeZone.identifier, device: input.deviceName,
            period: Period(kind: period.kind, start: interval.map { stamp($0.start) }, end: interval.map { stamp($0.end) }),
            sessions: sessionRows, days: dayRows, books: bookRows,
            diary: notes.sorted { $0.day < $1.day }.map {
                DiaryRow(date: $0.day, text: $0.text, mood: $0.mood, updatedAt: stamp($0.updatedAt))
            }
        )
    }

    // MARK: - Файлы

    static func number(_ value: Double, _ format: CSVFormat) -> String {
        let text = value == value.rounded() ? String(Int(value)) : String(value)
        return format.decimalSeparator == "." ? text : text.replacingOccurrences(of: ".", with: format.decimalSeparator)
    }

    public static func sessionsCSV(_ document: Document, format: CSVFormat = .standard) -> Data {
        let header = ["session_id", "start", "end", "book_id", "title", "authors", "format", "kind", "active_minutes",
                      "rsvp_minutes", "read_aloud_minutes", "characters", "conventional_pages", "pages_turned",
                      "start_percent", "end_percent", "device"]
        let rows = document.sessions.map { row in
            [row.id, row.start, row.end, row.bookID, row.title, row.authors.joined(separator: ", "), row.format, row.kind,
             number(row.activeMinutes, format), number(row.rsvpMinutes, format), number(row.readAloudMinutes, format),
             String(row.characters), number(row.conventionalPages, format), String(row.pagesTurned),
             number(row.startPercent, format), number(row.endPercent, format), row.device]
        }
        return CSVWriter.data(header: header, rows: rows, format: format)
    }

    public static func daysCSV(_ document: Document, format: CSVFormat = .standard) -> Data {
        let header = ["date", "reading_minutes", "listening_minutes", "sessions", "books", "conventional_pages",
                      "highlights", "mood", "note"]
        let rows = document.days.map { row in
            [row.date, number(row.readingMinutes, format), number(row.listeningMinutes, format), String(row.sessions),
             row.books.joined(separator: "; "), number(row.conventionalPages, format), String(row.highlights),
             row.mood ?? "", row.note ?? ""]
        }
        return CSVWriter.data(header: header, rows: rows, format: format)
    }

    public static func booksCSV(_ document: Document, format: CSVFormat = .standard) -> Data {
        let header = ["book_id", "title", "authors", "isbn", "format", "source", "status", "progress_percent", "added",
                      "first_read", "last_read", "finished", "rating", "review", "minutes", "sessions",
                      "conventional_pages", "highlights"]
        let rows = document.books.map { row in
            [row.id, row.title, row.authors.joined(separator: ", "), row.isbn ?? "", row.format ?? "", row.source,
             row.status, number(row.progressPercent, format), row.addedAt ?? "", row.firstReadAt ?? "",
             row.lastReadAt ?? "", row.finishedAt ?? "", row.rating.map(String.init) ?? "", row.review ?? "",
             number(row.minutes, format), String(row.sessions), number(row.conventionalPages, format),
             String(row.highlights)]
        }
        return CSVWriter.data(header: header, rows: rows, format: format)
    }

    public static func json(_ document: Document) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(document)
    }

    // MARK: - Goodreads

    /// Колонки экспорта Goodreads — в том же порядке: этот файл принимают Goodreads,
    /// StoryGraph и импорт истории MBook (ADR-056).
    public static let goodreadsHeader = [
        "Book Id", "Title", "Author", "Author l-f", "Additional Authors", "ISBN", "ISBN13", "My Rating",
        "Average Rating", "Publisher", "Binding", "Number of Pages", "Year Published", "Original Publication Year",
        "Date Read", "Date Added", "Bookshelves", "Bookshelves with positions", "Exclusive Shelf", "My Review",
        "Spoiler", "Private Notes", "Read Count", "Owned Copies",
    ]

    /// Библиотека целиком, без периода: книги полки (дочитанные — read, начатые —
    /// currently-reading, прочие — to-read), прочитанное без файла и «Хочу прочитать».
    /// Книги MBook без id Goodreads: колонка Book Id пустая, импорт узнаёт их по ISBN,
    /// названию и автору. Всегда запятая и UTF-8 — так ждёт Goodreads; BOM — по желанию.
    public static func goodreadsCSV(_ input: Input, byteOrderMark: Bool = false, calendar: Calendar = .current) -> Data {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "yyyy/MM/dd"
        let day = { (date: Date?) in date.map(formatter.string(from:)) ?? "" }
        let sessionsByBook = Dictionary(grouping: input.sessions, by: \.bookID)

        func row(title: String, authors: [String], isbn: String?, rating: Int?, binding: String, year: Int?,
                 read: Date?, added: Date, shelf: String, review: String?,
                 publisher: String? = nil, pages: Int? = nil, owned: Bool = false) -> [String] {
            let normalized = isbn.flatMap(BookMatching.normalizedISBN)
            let isbn10 = normalized.flatMap { $0.count == 10 ? $0 : nil }
            let isbn13 = normalized.flatMap { $0.count == 13 ? $0 : nil }
            let main = authors.first ?? ""
            return [
                "", title, main, lastFirst(main), authors.dropFirst().joined(separator: ", "),
                isbn10.map { "=\"\($0)\"" } ?? "=\"\"", isbn13.map { "=\"\($0)\"" } ?? "=\"\"",
                String(rating ?? 0), "", publisher ?? "", binding, pages.map(String.init) ?? "",
                year.map(String.init) ?? "", year.map(String.init) ?? "",
                day(read), day(added), shelf, shelf.isEmpty ? "" : "\(shelf) (#1)", shelf,
                goodreadsReview(review), "", "", shelf == "read" ? "1" : "0", owned ? "1" : "0",
            ]
        }

        var rows: [[String]] = []
        for book in input.books.sorted(by: { ($0.addedAt, $0.id.uuidString) < ($1.addedAt, $1.id.uuidString) }) {
            let finished = YearRecap.finishDate(book, sessions: sessionsByBook[book.id] ?? [])
            let shelf = finished != nil || book.isFinished ? "read" : (book.progression > 0.001 ? "currently-reading" : "to-read")
            rows.append(row(
                title: book.title, authors: book.authors, isbn: book.isbn, rating: book.rating,
                binding: book.format.isAudio ? "Audiobook" : "ebook", year: book.year,
                read: shelf == "read" ? book.finishedAt : nil, added: book.addedAt, shelf: shelf, review: book.review
            ))
        }
        // Бумажные (ADR-119): своё издание — со страницами и издательством, «есть экземпляр».
        for paper in input.paper.sorted(by: { ($0.addedAt, $0.id.uuidString) < ($1.addedAt, $1.id.uuidString) }) {
            let shelf = paper.isFinished ? "read" : (paper.isReading ? "currently-reading" : "to-read")
            rows.append(row(
                title: paper.title, authors: paper.authors, isbn: paper.isbn, rating: paper.rating, binding: "", year: paper.year,
                read: paper.finishedAt, added: paper.addedAt, shelf: shelf, review: paper.review,
                publisher: paper.publisher, pages: paper.pageCount, owned: true
            ))
        }
        for entry in input.history.sorted(by: { ($0.addedAt, $0.id.uuidString) < ($1.addedAt, $1.id.uuidString) }) {
            rows.append(row(title: entry.title, authors: entry.authors, isbn: entry.isbn, rating: entry.rating,
                            binding: "", year: nil, read: entry.finishedAt, added: entry.addedAt, shelf: "read",
                            review: entry.review))
        }
        for item in input.wishlist.sorted(by: { ($0.addedAt, $0.id.uuidString) < ($1.addedAt, $1.id.uuidString) }) {
            rows.append(row(title: item.title, authors: item.authors, isbn: item.isbn, rating: nil, binding: "",
                            year: nil, read: nil, added: item.addedAt, shelf: "to-read", review: nil))
        }
        return CSVWriter.data(header: goodreadsHeader, rows: rows, format: CSVFormat(byteOrderMark: byteOrderMark))
    }

    /// «Лев Толстой» → «Толстой, Лев»: так Goodreads пишет колонку Author l-f.
    static func lastFirst(_ name: String) -> String {
        let parts = name.split(separator: " ")
        guard parts.count > 1, let last = parts.last else { return name }
        return "\(last), \(parts.dropLast().joined(separator: " "))"
    }

    /// Отзыв Goodreads — HTML: переводы строк — `<br/>`, импорт превращает их обратно.
    static func goodreadsReview(_ review: String?) -> String {
        guard let review = review?.trimmingCharacters(in: .whitespacesAndNewlines), !review.isEmpty else { return "" }
        return review
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\n", with: "<br/>")
    }

    // MARK: - Запись на диск

    /// Выбранные файлы — в папку `directory` (создаётся); возвращает их адреса по порядку `File`.
    public static func write(
        _ files: Set<File>, input: Input, period: StatsExportPeriod, format: CSVFormat,
        to directory: URL, now: Date = Date(), calendar: Calendar = .current
    ) throws -> [URL] {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let document = document(input, period: period, now: now, calendar: calendar)
        var urls: [URL] = []
        for file in File.allCases where files.contains(file) {
            let data: Data = switch file {
            case .sessions: sessionsCSV(document, format: format)
            case .days: daysCSV(document, format: format)
            case .books: booksCSV(document, format: format)
            case .json: try json(document)
            case .goodreads: goodreadsCSV(input, byteOrderMark: format.byteOrderMark, calendar: calendar)
            }
            let url = directory.appendingPathComponent(file.fileName)
            try data.write(to: url, options: .atomic)
            urls.append(url)
        }
        return urls
    }
}
