import Foundation
import MBookDomain

/// Период итогов: год или месяц (ADR-083). Один движок — у месяца просто меньше карточек.
public enum RecapPeriod: Hashable, Sendable, Identifiable {
    case year(Int)
    /// Месяц 1…12.
    case month(year: Int, month: Int)

    public var id: String {
        switch self {
        case .year(let year): "\(year)"
        case .month(let year, let month): "\(year)-\(month)"
        }
    }

    public var year: Int {
        switch self {
        case .year(let year), .month(let year, _): year
        }
    }

    public var isYear: Bool {
        if case .year = self { return true }
        return false
    }

    /// Начало и конец периода в часовом поясе календаря.
    public func interval(calendar: Calendar) -> DateInterval {
        switch self {
        case .year(let year):
            let start = calendar.date(from: DateComponents(year: year, month: 1, day: 1)) ?? Date.distantPast
            let end = calendar.date(byAdding: .year, value: 1, to: start) ?? start
            return DateInterval(start: start, end: end)
        case .month(let year, let month):
            let start = calendar.date(from: DateComponents(year: year, month: month, day: 1)) ?? Date.distantPast
            let end = calendar.date(byAdding: .month, value: 1, to: start) ?? start
            return DateInterval(start: start, end: end)
        }
    }

    /// Конец не включается: полночь 1 января — уже следующий год.
    public func contains(_ date: Date, calendar: Calendar) -> Bool {
        let interval = interval(calendar: calendar)
        return date >= interval.start && date < interval.end
    }

    /// Прошлый месяц относительно `now` — для строки «Итоги месяца» в статистике.
    public static func previousMonth(before now: Date, calendar: Calendar = .current) -> RecapPeriod {
        let date = calendar.date(byAdding: .month, value: -1, to: now) ?? now
        return .month(year: calendar.component(.year, from: date), month: calendar.component(.month, from: date))
    }
}

/// Итоги года или месяца (ADR-083): время чтения и прослушивания, ритм, книги, форматы,
/// темп, места из тепловой карты, цитаты и слова. Чистая агрегация по статистике,
/// аннотациям и `outline.json` — без файлов книг и без сети, под тестами.
public struct YearRecap: Sendable {
    /// Что за книга — для карточки «по форматам».
    public enum Kind: String, CaseIterable, Sendable {
        case book, comic, audio, article, fanfic
        /// Бумажная книга (ADR-119).
        case paper

        public init(_ record: BookRecord) {
            if record.format.isAudio {
                self = .audio
            } else if record.isComic {
                self = .comic
            } else if FocusFilter.isFanfic(record) {
                self = .fanfic
            } else if record.isArticle == true {
                self = .article
            } else {
                self = .book
            }
        }
    }

    /// Время суток: утро 5–12, день 12–17, вечер 17–23, ночь 23–5.
    public enum TimeOfDay: Int, CaseIterable, Sendable {
        case morning, day, evening, night

        public init(hour: Int) {
            switch hour {
            case 5..<12: self = .morning
            case 12..<17: self = .day
            case 17..<23: self = .evening
            default: self = .night
            }
        }
    }

    public struct FinishedBook: Sendable, Hashable, Identifiable {
        public let book: BookRecord
        public let finishedAt: Date
        /// Прочитана без файла — из истории Goodreads, StoryGraph, LiveLib.
        public var withoutFile = false
        /// Откуда пришла запись истории.
        public var source: String?
        /// Бумажная книга (ADR-119): прочитана с таймером или отмечена прочитанной.
        public var onPaper = false
        public var id: UUID { book.id }
        public var kind: Kind { onPaper ? .paper : withoutFile ? .book : Kind(book) }
    }

    public struct KindTotal: Sendable, Hashable, Identifiable {
        public let kind: Kind
        public var finished = 0
        public var seconds: Double = 0
        public var id: Kind { kind }
    }

    public struct BookTime: Sendable, Hashable {
        public let book: BookRecord
        public let seconds: Double
    }

    public struct Author: Sendable, Hashable {
        public let name: String
        public let books: Int
    }

    public struct Language: Sendable, Hashable {
        /// Основная часть кода BCP 47: «ru», «en».
        public let code: String
        public let books: Int
    }

    /// Самая длинная из дочитанных: условных страниц по `outline.json`.
    public struct LongestBook: Sendable, Hashable {
        public let book: BookRecord
        public let pages: Int
    }

    /// Самая быстрая из дочитанных: календарных дней от первой сессии до конца.
    public struct FastestBook: Sendable, Hashable {
        public let book: BookRecord
        public let days: Int
        public let seconds: Double
    }

    public struct Day: Sendable, Hashable {
        public let date: Date
        public let seconds: Double
    }

    /// Темп за месяц, знаков в секунду; месяц 1…12.
    public struct MonthPace: Sendable, Hashable, Identifiable {
        public let month: Int
        public let pace: Double
        public var id: Int { month }
    }

    /// Место в книге из тепловой карты: где шло медленнее всего, куда возвращались.
    public struct Spot: Sendable, Hashable {
        public let book: BookRecord
        /// Участок книги, доли 0…1.
        public let start: Double
        public let end: Double
        public let chapter: String?
        /// Темп участка относительно обычного (сглаженный с соседями).
        public let relativePace: Double?
        public let seconds: Double
        public let returns: Int
        public let rereadSeconds: Double
    }

    public struct Quote: Sendable, Hashable, Identifiable {
        public let id: UUID
        public let text: String
        public let note: String?
        public let book: String
        public let createdAt: Date
    }

    /// Карточки сторис по порядку; в списке только те, для которых есть данные.
    public enum Card: String, CaseIterable, Sendable, Identifiable {
        case time, rhythm, books, kinds, pace, heatmap, quotes, words, summary
        public var id: String { rawValue }
    }

    /// Условная страница — 1800 знаков с пробелами, как у машинописной: страница
    /// на экране плавает с кеглем, знаки нет (ADR-019).
    public static let charactersPerPage = 1800
    /// День с чтением — хотя бы минута, как у серии в статистике.
    public static let minimumDaySeconds: Double = 60
    /// «Выучено» — интервал повторения от трёх недель, как «зрелая» карточка Anki.
    public static let learnedInterval = 21

    public let period: RecapPeriod
    public var year: Int { period.year }

    // Время
    public let readingSeconds: Double
    public let listeningSeconds: Double
    public var totalSeconds: Double { readingSeconds + listeningSeconds }
    /// Секунды по месяцам, январь — первый (для года).
    public let monthlySeconds: [Double]
    /// Дней с чтением или прослушиванием хотя бы минуту.
    public let daysRead: Int
    public let longestDay: Day?
    public let longestStreak: Int
    /// День недели по календарю (1 — воскресенье в григорианском) с наибольшим временем.
    public let busiestWeekday: Int?
    public let busiestTimeOfDay: TimeOfDay?
    public let timeOfDaySeconds: [TimeOfDay: Double]

    // Книги
    public let finished: [FinishedBook]
    /// Начато: первая сессия книги — в этом периоде.
    public let started: Int
    /// Условных страниц: знаки / 1800; у комиксов и сканов без текста — перелистанные страницы.
    public let pages: Int
    public let topBook: BookTime?
    public let longestBook: LongestBook?
    public let fastestBook: FastestBook?
    public let kinds: [KindTotal]
    public let topAuthors: [Author]
    public let languages: [Language]

    // Темп
    public let pace: Double?
    public let monthlyPace: [MonthPace]

    // Тепловая карта
    public let slowestSpot: Spot?
    public let returnSpot: Spot?

    // Цитаты и слова
    public let quoteCount: Int
    public let longestQuote: Quote?
    public let lastQuote: Quote?
    public let randomQuotes: [Quote]
    public let wordsAdded: Int
    public let wordsLearned: Int

    public let goal: Int

    // MARK: - Производные

    public var goalFraction: Double { goal > 0 ? min(Double(finished.count) / Double(goal), 1) : 0 }

    public var bestMonth: Int? {
        guard period.isYear, let max = monthlySeconds.max(), max > 0 else { return nil }
        return monthlySeconds.firstIndex(of: max)
    }

    /// Дочитано без файла — из истории других сервисов: в книгах есть, во времени нет.
    public var importedFinished: Int { finished.filter(\.withoutFile).count }
    public var importedSources: [String] {
        Array(Set(finished.compactMap { $0.withoutFile ? $0.source : nil })).sorted()
    }

    public var hasData: Bool { totalSeconds > 0 || !finished.isEmpty || quoteCount > 0 || wordsAdded > 0 }

    /// Есть ли что показать на карточке: пустых карточек в сторис не бывает.
    public var cards: [Card] {
        guard hasData else { return [] }
        var result: [Card] = []
        if totalSeconds > 0 { result.append(.time) }
        if daysRead > 0 { result.append(.rhythm) }
        if !finished.isEmpty || started > 0 || pages > 0 { result.append(.books) }
        // Форматы и авторы — когда есть из чего выбирать.
        if kinds.count > 1 || !topAuthors.isEmpty || languages.count > 1 { result.append(.kinds) }
        if pace != nil { result.append(.pace) }
        if slowestSpot != nil || returnSpot != nil { result.append(.heatmap) }
        if quoteCount > 0 { result.append(.quotes) }
        if wordsAdded > 0 || wordsLearned > 0 { result.append(.words) }
        result.append(.summary)
        return result
    }

    // MARK: - Плашка на полке

    /// Год, итоги которого предлагает плашка на полке: в декабре — нынешний,
    /// в январе — прошлый; в остальные месяцы плашки нет.
    public static func bannerYear(now: Date, calendar: Calendar = .current) -> Int? {
        let components = calendar.dateComponents([.year, .month], from: now)
        guard let year = components.year, let month = components.month else { return nil }
        switch month {
        case 12: return year
        case 1: return year - 1
        default: return nil
        }
    }

    // MARK: - Помощники, общие со статистикой

    /// Когда книга дочитана: отметка «прочитано», а у книг, дочитанных до неё, —
    /// первая сессия, после которой прогресс перевалил за порог.
    public static func finishDate(_ book: BookRecord, sessions: [ReadingSession]) -> Date? {
        if let finishedAt = book.finishedAt { return finishedAt }
        guard book.progression >= Shelf.finishedThreshold else { return nil }
        return sessions.filter { $0.bookID == book.id && $0.endProgression >= Shelf.finishedThreshold }
            .map(\.endedAt).min()
    }

    /// Все разы, когда книгу дочитывали (ADR-099): концы прежних прочтений и нынешний.
    /// Прочтение до MBook с той же датой, что запись истории, не повторяется — история
    /// считается сама.
    public static func finishDates(_ book: BookRecord, sessions: [ReadingSession], history: [ReadingHistoryEntry] = []) -> [Date] {
        let historyDates = history.compactMap(\.finishedAt)
        var dates: [Date] = []
        func add(_ date: Date) {
            guard !dates.contains(where: { abs($0.timeIntervalSince(date)) < ReadingPasses.outsideMargin }) else { return }
            dates.append(date)
        }
        for pass in book.readingPasses ?? [] {
            guard let date = pass.finishedAt else { continue }
            if pass.isOutside, historyDates.contains(where: { abs($0.timeIntervalSince(date)) < ReadingPasses.outsideMargin }) { continue }
            add(date)
        }
        // Нынешнее прочтение — по его сессиям: сессия до конца книги из прошлого не в счёт.
        let since = book.readingPasses?.compactMap(\.startedAt).max()
        let current = since.map { start in sessions.filter { $0.startedAt >= start } } ?? sessions
        if let date = finishDate(book, sessions: current) { add(date) }
        return dates.sorted()
    }

    /// Сколько книг дочитано за год — с книгами без файла. Для цели на год.
    public static func finishedCount(
        year: Int, books: [BookRecord], sessions: [ReadingSession], history: [ReadingHistoryEntry],
        paper: [PaperBook] = [], calendar: Calendar = .current
    ) -> Int {
        let inYear = { (date: Date) in calendar.component(.year, from: date) == year }
        let books = books + paper.map(\.placeholderRecord)
        return books.filter { finishDates($0, sessions: sessions, history: history).contains(where: inYear) }.count
            + history.filter { $0.finishedAt.map(inYear) ?? false }.count
    }

    /// Годы, за которые есть что показать: чтение в MBook и история из других сервисов.
    public static func years(sessions: [ReadingSession], history: [ReadingHistoryEntry], paper: [PaperBook] = [],
                             now: Date = Date(), calendar: Calendar = .current) -> [Int] {
        Array(Set(sessions.map { calendar.component(.year, from: $0.startedAt) }
            + history.compactMap { $0.finishedAt.map { calendar.component(.year, from: $0) } }
            + paper.compactMap { $0.finishedAt.map { calendar.component(.year, from: $0) } }
            + [calendar.component(.year, from: now)])).sorted()
    }

    /// Месяцы года, где читали или дочитывали, — для выбора «итогов месяца».
    public static func months(year: Int, books: [BookRecord], sessions: [ReadingSession],
                              history: [ReadingHistoryEntry], paper: [PaperBook] = [], calendar: Calendar = .current) -> [Int] {
        let books = books + paper.map(\.placeholderRecord)
        var months = Set<Int>()
        for session in sessions where calendar.component(.year, from: session.startedAt) == year {
            months.insert(calendar.component(.month, from: session.startedAt))
        }
        let finishes = books.flatMap { finishDates($0, sessions: sessions, history: history) } + history.compactMap(\.finishedAt)
        for date in finishes where calendar.component(.year, from: date) == year {
            months.insert(calendar.component(.month, from: date))
        }
        return months.sorted()
    }

    /// Кусок сессии внутри одного часа: доля её активного времени по стенным часам.
    /// Сессия через полночь (и через Новый год) делится между днями и годами честно,
    /// а не уходит целиком в день начала.
    static func hourPieces(_ session: ReadingSession, calendar: Calendar) -> [(start: Date, share: Double)] {
        let start = session.startedAt
        let end = session.endedAt
        let length = end.timeIntervalSince(start)
        guard length > 0 else { return [(start, 1)] }
        var pieces: [(start: Date, share: Double)] = []
        var cursor = start
        // Неделя часов — предел на случай испорченной сессии.
        while cursor < end, pieces.count < 24 * 7 {
            let hourEnd = calendar.dateInterval(of: .hour, for: cursor)?.end ?? end
            let next = min(max(hourEnd, cursor.addingTimeInterval(1)), end)
            pieces.append((cursor, next.timeIntervalSince(cursor) / length))
            cursor = next
        }
        return pieces
    }

    /// Отрывок для «где вы зависли»: с начала слова у места, не длиннее `limit`,
    /// по целым словам. Берётся только с прочитанного участка — без спойлеров.
    public static func excerpt(in text: String, at offset: Int, limit: Int = 220) -> String? {
        let chapter = text as NSString
        guard chapter.length > 0 else { return nil }
        var start = min(max(offset, 0), chapter.length - 1)
        // Назад до начала слова, но не дальше 40 знаков.
        let letters = CharacterSet.alphanumerics
        var steps = 0
        while start > 0, steps < 40,
              let scalar = UnicodeScalar(chapter.character(at: start - 1)), letters.contains(scalar) {
            start -= 1
            steps += 1
        }
        let length = min(limit, chapter.length - start)
        var piece = chapter.substring(with: NSRange(location: start, length: length))
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\u{00AD}", with: "")
        let cut = length < chapter.length - start
        if cut, let space = piece.lastIndex(of: " ") { piece = String(piece[..<space]) }
        piece = piece.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters.subtracting(CharacterSet(charactersIn: "«\"„(—"))))
        guard piece.count >= 12 else { return nil }
        return cut ? piece + "…" : piece
    }

    // MARK: - Расчёт

    /// Итоги за период. `annotations` — цитаты и слова по книгам, `outlines` — главы
    /// и знаки книг из `outline.json` (для длины книги и места на карте).
    public static func make(
        period: RecapPeriod,
        books: [BookRecord],
        sessions: [ReadingSession],
        annotations: [UUID: BookAnnotations] = [:],
        outlines: [UUID: BookOutline] = [:],
        history: [ReadingHistoryEntry] = [],
        paper: [PaperBook] = [],
        goal: Int = 0,
        calendar: Calendar = .current
    ) -> YearRecap {
        let inPeriod = { (date: Date) in period.contains(date, calendar: calendar) }
        // Бумажные книги (ADR-119) — как книги полки без файла: время по таймеру, страницы
        // по закладке, свой вид в карточке «по форматам».
        let paperIDs = Set(paper.map(\.id))
        let books = books + paper.map(\.placeholderRecord)
        let kindOf = { (record: BookRecord) in paperIDs.contains(record.id) ? Kind.paper : Kind(record) }
        let byID = Dictionary(books.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let sessionsByBook = Dictionary(grouping: sessions, by: \.bookID)

        // Время: каждая сессия — по часам, в период попадает только её часть внутри.
        var reading = 0.0, listening = 0.0, pageTotal = 0.0
        var monthly = [Double](repeating: 0, count: 12)
        var daily: [Date: Double] = [:]
        var weekdays = [Double](repeating: 0, count: 8)
        var times: [TimeOfDay: Double] = [:]
        var perBook: [UUID: Double] = [:]
        var perKind: [Kind: Double] = [:]
        for session in sessions {
            let record = byID[session.bookID]
            let isAudio = record?.format.isAudio ?? false
            let kind = record.map(kindOf) ?? .book
            let sessionPages = session.charactersRead > 0
                ? Double(session.charactersRead) / Double(charactersPerPage)
                : Double(session.pagesForward)
            for piece in hourPieces(session, calendar: calendar) where inPeriod(piece.start) {
                let seconds = session.activeSeconds * piece.share
                if isAudio { listening += seconds } else { reading += seconds }
                pageTotal += sessionPages * piece.share
                monthly[calendar.component(.month, from: piece.start) - 1] += seconds
                daily[calendar.startOfDay(for: piece.start), default: 0] += seconds
                weekdays[calendar.component(.weekday, from: piece.start)] += seconds
                times[TimeOfDay(hour: calendar.component(.hour, from: piece.start)), default: 0] += seconds
                perBook[session.bookID, default: 0] += seconds
                perKind[kind, default: 0] += seconds
            }
        }

        let readDays = daily.filter { $0.value >= minimumDaySeconds }.keys.sorted()
        let longestDay = daily.max { ($0.value, $1.key) < ($1.value, $0.key) }.map { Day(date: $0.key, seconds: $0.value) }
        var longest = 0, current = 0
        var previous: Date?
        for day in readDays {
            if let previous, calendar.date(byAdding: .day, value: 1, to: previous) == day {
                current += 1
            } else {
                current = 1
            }
            longest = max(longest, current)
            previous = day
        }
        let busiestWeekday = weekdays.indices.dropFirst().filter { weekdays[$0] > 0 }
            .max { (weekdays[$0], -$0) < (weekdays[$1], -$1) }
        let busiestTime = times.filter { $0.value > 0 }.max { ($0.value, -$0.key.rawValue) < ($1.value, -$1.key.rawValue) }?.key

        // Книги. Прочитанное без файла — в книги года, но не во время: его никто не мерил.
        let finished = (books.compactMap { book -> FinishedBook? in
            // Перечитанная книга — в каждом периоде, где её дочитывали (ADR-099), один раз.
            guard let date = finishDates(book, sessions: sessionsByBook[book.id] ?? [], history: history)
                .filter(inPeriod).max() else { return nil }
            return FinishedBook(book: book, finishedAt: date, onPaper: paperIDs.contains(book.id))
        } + history.compactMap { entry -> FinishedBook? in
            guard let date = entry.finishedAt, inPeriod(date) else { return nil }
            return FinishedBook(book: entry.placeholderRecord, finishedAt: date, withoutFile: true, source: entry.source)
        })
        .sorted { ($0.finishedAt, $0.book.title) < ($1.finishedAt, $1.book.title) }

        let started = sessionsByBook.filter { _, list in
            list.map(\.startedAt).min().map(inPeriod) ?? false
        }.count

        let topBook = perBook.filter { byID[$0.key] != nil }
            .max { ($0.value, $1.key.uuidString) < ($1.value, $0.key.uuidString) }
            .flatMap { id, seconds in byID[id].map { BookTime(book: $0, seconds: seconds) } }

        // Длинная и быстрая — среди дочитанных с файлом; одна книга — не рекорд.
        let ownFinished = finished.filter { !$0.withoutFile }
        var longestBook: LongestBook?
        var fastestBook: FastestBook?
        if ownFinished.count >= 2 {
            longestBook = ownFinished.compactMap { item -> LongestBook? in
                guard [.book, .fanfic, .article].contains(item.kind),
                      let outline = outlines[item.book.id] else { return nil }
                let characters = outline.spineCharacters.reduce(0) { $0 + max($1, 0) }
                guard characters > 0 else { return nil }
                return LongestBook(book: item.book, pages: max(Int((Double(characters) / Double(charactersPerPage)).rounded()), 1))
            }
            .max { ($0.pages, $1.book.title) < ($1.pages, $0.book.title) }

            let candidates = ownFinished.compactMap { item -> FastestBook? in
                guard let list = sessionsByBook[item.book.id], let first = list.map(\.startedAt).min(),
                      first <= item.finishedAt else { return nil }
                let days = (calendar.dateComponents([.day], from: calendar.startOfDay(for: first),
                                                    to: calendar.startOfDay(for: item.finishedAt)).day ?? 0) + 1
                return FastestBook(book: item.book, days: days, seconds: list.reduce(0) { $0 + $1.activeSeconds })
            }
            if candidates.count >= 2 {
                fastestBook = candidates.min { ($0.days, $0.seconds, $0.book.title) < ($1.days, $1.seconds, $1.book.title) }
            }
        }

        var kindTotals: [Kind: KindTotal] = [:]
        for (kind, seconds) in perKind where seconds > 0 { kindTotals[kind, default: KindTotal(kind: kind)].seconds += seconds }
        for item in finished { kindTotals[item.kind, default: KindTotal(kind: item.kind)].finished += 1 }
        let kinds = Kind.allCases.compactMap { kindTotals[$0] }

        var authors: [String: Int] = [:]
        for item in finished { for author in Set(item.book.authors) where !author.isEmpty { authors[author, default: 0] += 1 } }
        let topAuthors = authors.sorted { ($0.value, $1.key) > ($1.value, $0.key) }.prefix(3).map { Author(name: $0.key, books: $0.value) }

        // Языки — у книг, которые читали в периоде или дочитали; у истории языка нет.
        var languageBooks: [String: Set<UUID>] = [:]
        let readIDs = Set(perBook.filter { $0.value > 0 }.keys).union(ownFinished.map(\.book.id))
        for id in readIDs {
            guard let code = byID[id]?.language?.split(separator: "-").first.map({ $0.lowercased() }), !code.isEmpty else { continue }
            languageBooks[code, default: []].insert(id)
        }
        let languages = languageBooks.map { Language(code: $0.key, books: $0.value.count) }
            .sorted { ($0.books, $1.code) > ($1.books, $0.code) }

        // Темп — по сессиям, начатым в периоде, с теми же отсевами, что в статистике.
        let periodSessions = sessions.filter { inPeriod($0.startedAt) && !(byID[$0.bookID]?.format.isAudio ?? false) }
        let pace = ReadingStats.charactersPerSecond(periodSessions, recent: .max)
        var monthlyPace: [MonthPace] = []
        if period.isYear {
            let byMonth = Dictionary(grouping: periodSessions) { calendar.component(.month, from: $0.startedAt) }
            monthlyPace = byMonth.compactMap { month, list in
                ReadingStats.charactersPerSecond(list, recent: .max).map { MonthPace(month: month, pace: $0) }
            }
            .sorted { $0.month < $1.month }
        }

        // Тепловая карта: участки по сессиям периода, темп — против обычного темпа читателя.
        let usualPace = ReadingStats.charactersPerSecond(sessions.filter { !(byID[$0.bookID]?.format.isAudio ?? false) })
        var slowest: Spot?
        var slowestKey = (Double.infinity, Double.infinity)
        var returned: Spot?
        for (bookID, list) in Dictionary(grouping: periodSessions, by: \.bookID).sorted(by: { $0.key.uuidString < $1.key.uuidString }) {
            guard let record = byID[bookID], [.book, .fanfic, .article].contains(kindOf(record)) else { continue }
            let outline = outlines[bookID]
            let map = BookHeatmap.build(sessions: list, outline: outline, usualPace: usualPace)
            // Только прочитанное: дальше самого дальнего места читатель не был.
            let furthest = max((sessionsByBook[bookID] ?? []).map(\.endProgression).max() ?? 0, record.progression)
            for cell in map.cells where cell.isRead && cell.start < furthest {
                // Сглаженный темп выбирает место, собственный — участок в нём: у соседей
                // медленного участка сглаженный темп одинаков.
                if cell.seconds >= 60, let relative = cell.smoothedRelativePace, relative < 0.92,
                   (relative, cell.relativePace ?? relative) < slowestKey {
                    slowestKey = (relative, cell.relativePace ?? relative)
                    slowest = Spot(book: record, start: cell.start, end: cell.end, chapter: map.chapter(at: cell.start)?.title,
                                   relativePace: relative, seconds: cell.seconds, returns: cell.returns,
                                   rereadSeconds: cell.rereadSeconds)
                }
                if cell.returns >= 2 || cell.rereadSeconds >= 120,
                   (cell.returns, cell.rereadSeconds) > (returned?.returns ?? 0, returned?.rereadSeconds ?? 0) {
                    returned = Spot(book: record, start: cell.start, end: cell.end, chapter: map.chapter(at: cell.start)?.title,
                                    relativePace: cell.smoothedRelativePace, seconds: cell.seconds, returns: cell.returns,
                                    rereadSeconds: cell.rereadSeconds)
                }
            }
        }

        // Цитаты: самая длинная, последняя и три «случайные» — детерминированно по году,
        // чтобы итоги не менялись при каждом открытии.
        let quotes = annotations.flatMap { id, list in
            list.highlights.filter { inPeriod($0.createdAt) && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                .map { Quote(id: $0.id, text: $0.text.trimmingCharacters(in: .whitespacesAndNewlines), note: $0.note,
                             book: byID[id]?.title ?? "", createdAt: $0.createdAt) }
        }
        let longestQuote = quotes.max { ($0.text.count, $1.createdAt) < ($1.text.count, $0.createdAt) }
        let lastQuote = quotes.filter { $0.id != longestQuote?.id }.max { $0.createdAt < $1.createdAt }
        let taken = Set([longestQuote?.id, lastQuote?.id].compactMap { $0 })
        let randomQuotes = quotes.filter { !taken.contains($0.id) && $0.text.count <= 280 }
            .sorted { jitter(period.id, $0.id) < jitter(period.id, $1.id) }
            .prefix(3)

        let words = annotations.values.flatMap(\.words)
        let periodEnd = period.interval(calendar: calendar).end
        let wordsAdded = words.filter { inPeriod($0.createdAt) }.count
        let wordsLearned = words.filter { word in
            word.createdAt < periodEnd && word.card.interval >= learnedInterval
                && (word.card.lastReviewedAt.map(inPeriod) ?? false)
        }.count

        return YearRecap(
            period: period,
            readingSeconds: reading, listeningSeconds: listening,
            monthlySeconds: monthly, daysRead: readDays.count, longestDay: longestDay, longestStreak: longest,
            busiestWeekday: busiestWeekday, busiestTimeOfDay: busiestTime, timeOfDaySeconds: times,
            finished: finished, started: started, pages: Int(pageTotal.rounded()), topBook: topBook,
            longestBook: longestBook, fastestBook: fastestBook, kinds: kinds,
            topAuthors: Array(topAuthors), languages: languages,
            pace: pace, monthlyPace: monthlyPace,
            slowestSpot: slowest, returnSpot: returned,
            quoteCount: quotes.count, longestQuote: longestQuote, lastQuote: lastQuote, randomQuotes: Array(randomQuotes),
            wordsAdded: wordsAdded, wordsLearned: wordsLearned,
            goal: period.isYear ? goal : 0
        )
    }

    /// Итоги года по-старому: цитаты без остальной аннотации.
    public static func make(
        year: Int,
        books: [BookRecord],
        sessions: [ReadingSession],
        highlights: [UUID: [Highlight]],
        goal: Int,
        history: [ReadingHistoryEntry] = [],
        calendar: Calendar = .current
    ) -> YearRecap {
        make(period: .year(year), books: books, sessions: sessions,
             annotations: highlights.mapValues { BookAnnotations(highlights: $0) },
             history: history, goal: goal, calendar: calendar)
    }

    /// FNV-1a: `Hasher` в Swift со случайным зерном на каждый запуск.
    private static func jitter(_ seed: String, _ id: UUID) -> UInt64 {
        "\(seed)|\(id.uuidString)".utf8.reduce(UInt64(14_695_981_039_346_656_037)) { ($0 ^ UInt64($1)) &* 1_099_511_628_211 }
    }
}
