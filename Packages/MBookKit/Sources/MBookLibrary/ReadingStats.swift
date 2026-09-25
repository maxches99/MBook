import Foundation

/// Одна сессия чтения: от открытия книги до закрытия или ухода в фон.
/// Считается активное время, а не время на экране: оставленная открытой книга
/// не должна накручивать часы.
public struct ReadingSession: Codable, Hashable, Identifiable, Sendable {
    public let id: UUID
    public let bookID: UUID
    public let startedAt: Date
    public var endedAt: Date
    /// Активное время, секунды.
    public var activeSeconds: Double
    /// Перелистываний вперёд — «прочитанные страницы».
    public var pagesForward: Int
    /// Символов на этих страницах: темп по символам не зависит от кегля.
    public var charactersRead: Int
    public var startProgression: Double
    public var endProgression: Double

    public init(
        id: UUID = UUID(),
        bookID: UUID,
        startedAt: Date,
        endedAt: Date? = nil,
        activeSeconds: Double = 0,
        pagesForward: Int = 0,
        charactersRead: Int = 0,
        startProgression: Double = 0,
        endProgression: Double = 0
    ) {
        self.id = id
        self.bookID = bookID
        self.startedAt = startedAt
        self.endedAt = endedAt ?? startedAt
        self.activeSeconds = activeSeconds
        self.pagesForward = pagesForward
        self.charactersRead = charactersRead
        self.startProgression = startProgression
        self.endProgression = endProgression
    }

    /// Пустую сессию (открыл и закрыл) не храним.
    public var isMeaningful: Bool { activeSeconds >= 10 || pagesForward > 0 }
}

/// Учёт времени по событиям. Время между событиями засчитывается, но не больше
/// `idleCap`: если читатель отошёл, книга не читается дальше без него.
/// Чистая структура с явным «сейчас» — проверяется тестами без часов.
public struct ReadingTracker: Sendable {
    public static let idleCap: TimeInterval = 4 * 60

    public private(set) var session: ReadingSession
    private var lastEvent: Date?

    public init(bookID: UUID, progression: Double, now: Date) {
        session = ReadingSession(
            bookID: bookID, startedAt: now, startProgression: progression, endProgression: progression
        )
        lastEvent = now
    }

    /// Любое действие читателя: тап, панели, выделение.
    public mutating func activity(at now: Date) {
        accumulate(until: now)
        lastEvent = now
    }

    public mutating func pageTurned(forward: Bool, characters: Int, progression: Double, at now: Date) {
        accumulate(until: now)
        lastEvent = now
        if forward {
            session.pagesForward += 1
            session.charactersRead += max(characters, 0)
        }
        session.endProgression = progression
    }

    /// Уход в фон или закрытие: время до этого момента засчитано, дальше — нет.
    public mutating func pause(at now: Date) {
        accumulate(until: now)
        lastEvent = nil
    }

    public mutating func resume(at now: Date) {
        lastEvent = now
    }

    public mutating func update(progression: Double) {
        session.endProgression = progression
    }

    private mutating func accumulate(until now: Date) {
        guard let lastEvent else { return }
        let gap = now.timeIntervalSince(lastEvent)
        guard gap > 0 else { return }
        session.activeSeconds += min(gap, Self.idleCap)
        session.endedAt = now
    }
}

/// Сводки по сессиям: дни, серия, книги, темп.
public enum ReadingStats {
    public struct Day: Hashable, Identifiable, Sendable {
        public let date: Date
        public let seconds: Double
        public var id: Date { date }
    }

    public struct BookSummary: Hashable, Identifiable, Sendable {
        public let bookID: UUID
        public let seconds: Double
        public let pages: Int
        public let sessions: Int
        public let lastReadAt: Date
        public var id: UUID { bookID }
    }

    /// Секунды по дням за последние `count` дней, включая сегодня; пустые дни — нули.
    public static func days(
        _ sessions: [ReadingSession], count: Int, now: Date, calendar: Calendar = .current
    ) -> [Day] {
        let today = calendar.startOfDay(for: now)
        var totals: [Date: Double] = [:]
        for session in sessions {
            totals[calendar.startOfDay(for: session.startedAt), default: 0] += session.activeSeconds
        }
        return (0..<count).reversed().compactMap { offset in
            guard let date = calendar.date(byAdding: .day, value: -offset, to: today) else { return nil }
            return Day(date: date, seconds: totals[date] ?? 0)
        }
    }

    /// Дней подряд с чтением хотя бы минуту. Сегодня, если ещё не читали, серию
    /// не обрывает — день не кончился.
    public static func streak(_ sessions: [ReadingSession], now: Date, calendar: Calendar = .current) -> Int {
        var totals: [Date: Double] = [:]
        for session in sessions {
            totals[calendar.startOfDay(for: session.startedAt), default: 0] += session.activeSeconds
        }
        var day = calendar.startOfDay(for: now)
        if (totals[day] ?? 0) < 60, let yesterday = calendar.date(byAdding: .day, value: -1, to: day) {
            day = yesterday
        }
        var count = 0
        while (totals[day] ?? 0) >= 60 {
            count += 1
            guard let previous = calendar.date(byAdding: .day, value: -1, to: day) else { break }
            day = previous
        }
        return count
    }

    public static func books(_ sessions: [ReadingSession]) -> [BookSummary] {
        Dictionary(grouping: sessions, by: \.bookID).map { bookID, items in
            BookSummary(
                bookID: bookID,
                seconds: items.reduce(0) { $0 + $1.activeSeconds },
                pages: items.reduce(0) { $0 + $1.pagesForward },
                sessions: items.count,
                lastReadAt: items.map(\.endedAt).max() ?? .distantPast
            )
        }
        .sorted { $0.lastReadAt > $1.lastReadAt }
    }

    /// Темп, символов в секунду: по недавним сессиям с хотя бы несколькими
    /// страницами. Пролистанные главы (секунды на страницу) темп не портят —
    /// страницы быстрее 3 секунд не считаются чтением.
    public static func charactersPerSecond(_ sessions: [ReadingSession], recent: Int = 12) -> Double? {
        let useful = sessions
            .filter { $0.pagesForward >= 3 && $0.activeSeconds >= 60 }
            .filter { $0.activeSeconds / Double($0.pagesForward) >= 3 }
            .sorted { $0.endedAt > $1.endedAt }
            .prefix(recent)
        let seconds = useful.reduce(0) { $0 + $1.activeSeconds }
        let characters = useful.reduce(0) { $0 + $1.charactersRead }
        guard seconds >= 120, characters > 0 else { return nil }
        return Double(characters) / seconds
    }

    /// «12 мин», «1 ч 5 мин», «меньше минуты».
    public static func duration(_ seconds: Double) -> String {
        let minutes = Int((seconds / 60).rounded())
        if minutes < 1 { return String(localized: "меньше минуты") }
        if minutes < 60 { return String(localized: "\(minutes) мин") }
        let hours = minutes / 60, rest = minutes % 60
        return rest == 0 ? String(localized: "\(hours) ч") : String(localized: "\(hours) ч \(rest) мин")
    }
}
