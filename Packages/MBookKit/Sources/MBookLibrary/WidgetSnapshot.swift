import Foundation

/// Что показывают виджеты: книга, которую читают, минуты сегодня против цели,
/// серия дней и цитаты для «цитаты дня». Приложение пишет снимок в общий
/// контейнер App Group, виджет только читает — книг он не открывает.
public struct WidgetSnapshot: Codable, Hashable, Sendable {
    public struct Book: Codable, Hashable, Sendable {
        public let id: UUID
        public let title: String
        public let author: String
        public let progression: Double
        /// Обложка лежит рядом отдельным файлом — в снимке только его имя.
        public let coverFile: String?
        /// Сколько читать до конца, секунд, — по темпу читателя в этой книге
        /// (ADR-080). Мало данных — nil, и виджет оценку не показывает.
        public var secondsLeft: Double?
        /// Что о книге нужно фильтру фокусировки (ADR-066): виджет сам решает,
        /// не скрыта ли она, — фокус включают, когда приложение не работает.
        public var traits: Traits?
        /// План к сроку на день публикации (ADR-088); нет срока — nil.
        public var deadline: Deadline?

        /// Сегодняшний план к сроку: кольцо «План к сроку» и строка в прямоугольнике.
        /// Действует только в свой день (`day`): назавтра план другой, а приложение
        /// могли не открывать — тогда виджет показывает прогресс книги.
        public struct Deadline: Codable, Hashable, Sendable {
            public var day: String
            /// Последний день срока, «yyyy-MM-dd».
            public var until: String
            public var quotaSeconds: Double?
            public var doneSeconds: Double?
            /// Доля сегодняшнего плана, 0…1.
            public var fraction: Double
            public var isReadingDay: Bool
            public var isDone: Bool
            /// «≈23 мин в день».
            public var daily: String

            public init(day: String, until: String, quotaSeconds: Double?, doneSeconds: Double?, fraction: Double,
                        isReadingDay: Bool, isDone: Bool, daily: String) {
                self.day = day
                self.until = until
                self.quotaSeconds = quotaSeconds
                self.doneSeconds = doneSeconds
                self.fraction = fraction
                self.isReadingDay = isReadingDay
                self.isDone = isDone
                self.daily = daily
            }

            public init?(_ plan: DeadlinePlan, now: Date = Date(), calendar: Calendar = .current) {
                guard plan.isActive else { return nil }
                self.init(
                    day: QuoteDigest.dayKey(now, calendar: calendar), until: plan.deadline.day,
                    quotaSeconds: plan.seconds(plan.todayQuota), doneSeconds: plan.seconds(min(plan.readToday, plan.todayQuota)),
                    fraction: plan.todayFraction, isReadingDay: plan.todayIsReadingDay, isDone: plan.isTodayDone,
                    daily: plan.dailyText
                )
            }
        }

        public struct Traits: Codable, Hashable, Sendable {
            public var article: Bool
            public var fanfic: Bool
            public var download: Bool

            public init(article: Bool = false, fanfic: Bool = false, download: Bool = false) {
                self.article = article
                self.fanfic = fanfic
                self.download = download
            }
        }

        public init(id: UUID, title: String, author: String, progression: Double, coverFile: String?,
                    secondsLeft: Double? = nil, traits: Traits? = nil) {
            self.id = id
            self.title = title
            self.author = author
            self.progression = progression
            self.coverFile = coverFile
            self.secondsLeft = secondsLeft
            self.traits = traits
        }
    }

    /// Слово дня из словарика (ADR-039, ADR-080).
    public struct Word: Codable, Hashable, Sendable {
        public let id: UUID
        public let term: String
        public let translation: String?
        /// Предложение, где слово встретилось.
        public let context: String
        public let title: String
        public let bookID: UUID

        public init(id: UUID, term: String, translation: String?, context: String, title: String, bookID: UUID) {
            self.id = id
            self.term = term
            self.translation = translation
            self.context = context
            self.title = title
            self.bookID = bookID
        }
    }

    public struct Quote: Codable, Hashable, Sendable {
        public let text: String
        public let note: String?
        public let title: String
        public let author: String
        public let bookID: UUID

        public init(text: String, note: String?, title: String, author: String, bookID: UUID) {
            self.text = text
            self.note = note
            self.title = title
            self.author = author
            self.bookID = bookID
        }
    }

    public var current: Book?
    /// Другие недочитанные книги, открытые недавно, — на случай, если текущую
    /// скрывает фильтр фокусировки. Не больше трёх.
    public var recent: [Book]?
    public var todaySeconds: Double
    public var goalMinutes: Int
    public var streak: Int
    public var quotes: [Quote]
    /// Цитата дня из «Подборки дня» на несколько дней вперёд (день «yyyy-MM-dd» →
    /// первая цитата подборки): виджет показывает то же, что экран подборки.
    /// Нет дня — старая ротация по `quotes`.
    public var daily: [String: Quote]?
    /// Слово дня на неделю вперёд (день «yyyy-MM-dd» → слово), `WordOfTheDay.plan`.
    public var dailyWords: [String: Word]?
    public var updatedAt: Date

    public init(current: Book?, todaySeconds: Double, goalMinutes: Int, streak: Int, quotes: [Quote],
                daily: [String: Quote]? = nil, recent: [Book]? = nil, dailyWords: [String: Word]? = nil, updatedAt: Date) {
        self.current = current
        self.recent = recent
        self.dailyWords = dailyWords
        self.todaySeconds = todaySeconds
        self.goalMinutes = goalMinutes
        self.streak = streak
        self.quotes = quotes
        self.daily = daily
        self.updatedAt = updatedAt
    }

    public static let empty = WidgetSnapshot(current: nil, todaySeconds: 0, goalMinutes: 20, streak: 0, quotes: [], updatedAt: .distantPast)

    public var goalFraction: Double { goalMinutes > 0 ? min(todaySeconds / Double(goalMinutes * 60), 1) : 0 }

    /// Цитата дня: одна и та же весь день, завтра — следующая. Порядок
    /// перемешан по дню, чтобы соседние дни не шли подряд из одной книги.
    public func quote(for date: Date, calendar: Calendar = .current) -> Quote? {
        if let quote = daily?[QuoteDigest.dayKey(date, calendar: calendar)] { return quote }
        guard !quotes.isEmpty else { return nil }
        // Номер дня — от опорной даты по началу суток в своём поясе:
        // ordinality(of: .day, in: .era) на границах поясов ошибается.
        let reference = calendar.startOfDay(for: Date(timeIntervalSinceReferenceDate: 0))
        let day = abs(calendar.dateComponents([.day], from: reference, to: calendar.startOfDay(for: date)).day ?? 0)
        return quotes[(day &* 7_919) % quotes.count]
    }

    // MARK: - Сборка

    public static func make(
        books: [BookRecord],
        sessions: [ReadingSession],
        highlights: [UUID: [Highlight]],
        goalMinutes: Int,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> WidgetSnapshot {
        // Читаю сейчас — последняя открытая недочитанная, иначе просто последняя.
        let byRecent = books.sorted { ($0.openedAt ?? .distantPast) > ($1.openedAt ?? .distantPast) }
        let currentRecord = byRecent.first { $0.openedAt != nil && !$0.isFinished } ?? byRecent.first { $0.openedAt != nil }
        let bySession = Dictionary(grouping: sessions, by: \.bookID)
        func entry(_ record: BookRecord) -> Book {
            Book(id: record.id, title: record.title, author: record.authorLine, progression: record.progression,
                 coverFile: record.hasCover ? "cover-\(record.id.uuidString).jpg" : nil,
                 secondsLeft: secondsLeft(progression: record.progression, sessions: bySession[record.id] ?? []),
                 traits: Book.Traits(article: record.isArticle == true, fanfic: FocusFilter.isFanfic(record),
                                     download: record.sourceURL != nil))
        }
        let current = currentRecord.map(entry)
        let others = byRecent.filter { $0.openedAt != nil && !$0.isFinished && $0.id != currentRecord?.id }
            .prefix(3).map(entry)
        let today = ReadingStats.days(sessions, count: 1, now: now, calendar: calendar).first?.seconds ?? 0
        let titles = Dictionary(uniqueKeysWithValues: books.map { ($0.id, $0) })
        let quotes = highlights.flatMap { bookID, list -> [Quote] in
            guard let book = titles[bookID] else { return [] }
            return list.filter { $0.text.count <= 400 }.map {
                Quote(text: $0.text, note: $0.note, title: book.title, author: book.authorLine, bookID: bookID)
            }
        }
        .sorted { ($0.title, $0.text) < ($1.title, $1.text) }
        return WidgetSnapshot(
            current: current,
            todaySeconds: today,
            goalMinutes: goalMinutes,
            streak: ReadingStats.streak(sessions, now: now, calendar: calendar),
            quotes: Array(quotes.prefix(300)),
            recent: others.isEmpty ? nil : Array(others),
            updatedAt: now
        )
    }

    /// Сколько осталось читать, секунд, по темпу в этой книге: время недавних сессий
    /// против пройденной ими доли книги. Символов книги библиотека не знает, а доля
    /// известна всегда — и для PDF, и для комиксов. Меньше пяти минут чтения или
    /// одного процента книги — nil: оценка была бы случайной.
    public static func secondsLeft(progression: Double, sessions: [ReadingSession], recent: Int = 12) -> Double? {
        guard progression < Shelf.finishedThreshold else { return nil }
        let useful = sessions
            .filter { $0.endProgression > $0.startProgression && $0.activeSeconds >= 30 }
            .sorted { $0.endedAt > $1.endedAt }
            .prefix(recent)
        let seconds = useful.reduce(0) { $0 + $1.activeSeconds }
        let covered = useful.reduce(0) { $0 + ($1.endProgression - $1.startProgression) }
        guard seconds >= 300, covered >= 0.01 else { return nil }
        return max(1 - progression, 0) * seconds / covered
    }

    // MARK: - Общий контейнер

    public static var directory: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: SharedInbox.groupID)?
            .appendingPathComponent("Widgets", isDirectory: true)
    }

    public static func load(from directory: URL? = directory) -> WidgetSnapshot {
        guard let directory, let data = try? Data(contentsOf: directory.appendingPathComponent("snapshot.json")) else { return .empty }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode(WidgetSnapshot.self, from: data)) ?? .empty
    }

    /// Записать снимок; возвращает, изменился ли он (виджеты перезагружаем только тогда).
    @discardableResult
    public func save(to directory: URL? = WidgetSnapshot.directory) throws -> Bool {
        guard let directory else { return false }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        var comparable = self
        comparable.updatedAt = .distantPast
        let url = directory.appendingPathComponent("snapshot.json")
        if var old = Optional(WidgetSnapshot.load(from: directory)) {
            old.updatedAt = .distantPast
            if old == comparable, FileManager.default.fileExists(atPath: url.path) { return false }
        }
        try encoder.encode(self).write(to: url, options: .atomic)
        return true
    }
}
