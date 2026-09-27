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

        public init(id: UUID, title: String, author: String, progression: Double, coverFile: String?) {
            self.id = id
            self.title = title
            self.author = author
            self.progression = progression
            self.coverFile = coverFile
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
    public var todaySeconds: Double
    public var goalMinutes: Int
    public var streak: Int
    public var quotes: [Quote]
    /// Цитата дня из «Подборки дня» на несколько дней вперёд (день «yyyy-MM-dd» →
    /// первая цитата подборки): виджет показывает то же, что экран подборки.
    /// Нет дня — старая ротация по `quotes`.
    public var daily: [String: Quote]?
    public var updatedAt: Date

    public init(current: Book?, todaySeconds: Double, goalMinutes: Int, streak: Int, quotes: [Quote],
                daily: [String: Quote]? = nil, updatedAt: Date) {
        self.current = current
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
        let current = (byRecent.first { $0.openedAt != nil && !$0.isFinished } ?? byRecent.first { $0.openedAt != nil })
            .map { Book(id: $0.id, title: $0.title, author: $0.authorLine, progression: $0.progression,
                        coverFile: $0.hasCover ? "cover-\($0.id.uuidString).jpg" : nil) }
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
            updatedAt: now
        )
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
