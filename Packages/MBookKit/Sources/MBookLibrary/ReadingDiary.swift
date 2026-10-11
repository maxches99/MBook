import Foundation

extension Notification.Name {
    /// Записи дневника чтения изменились: правка здесь или слияние с другим устройством.
    public static let readingDiaryChanged = Notification.Name("MBookReadingDiaryChanged")
    /// Книгу закрыли после осмысленной сессии: userInfo — seconds, bookID, title.
    public static let readingSessionEnded = Notification.Name("MBookReadingSessionEnded")
}

/// Запись дневника чтения за день (ADR-094): пара слов о прочитанном и настроение.
/// День — календарная дата, как её видел читатель («2026-10-11»), а не момент
/// времени: запись не переезжает на соседний день после перелёта.
public struct DayNote: Codable, Hashable, Identifiable, Sendable {
    /// Из даты (`DayNote.id(for:)`): одна запись на день на всех устройствах, и
    /// слияние идёт по дням — свежая правка побеждает.
    public let id: UUID
    /// «yyyy-MM-dd».
    public let day: String
    public var text: String
    /// Эмодзи настроения; nil — не выбрано.
    public var mood: String?
    public let createdAt: Date
    public var updatedAt: Date

    public init(day: String, text: String, mood: String? = nil, createdAt: Date = Date(), updatedAt: Date? = nil) {
        id = Self.id(for: day)
        self.day = day
        self.text = text
        self.mood = mood
        self.createdAt = createdAt
        self.updatedAt = updatedAt ?? createdAt
    }

    public static func id(for day: String) -> UUID { BookMatching.stableID("reading-diary:" + day) }

    /// Пустая запись — без текста и настроения: такую не храним, а удаляем.
    public var isEmpty: Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && (mood ?? "").isEmpty
    }
}

/// Дневник чтения: дни месяца по минутам, сессии и цитаты одного дня. Чистые
/// функции от статистики (ADR-019) и аннотаций — под тестами, без часов.
public enum ReadingDiary {
    /// Настроения на выбор: коротко, без попытки описать все чувства.
    public static let moods = ["😊", "🤩", "😌", "🤔", "😐", "😴", "😢", "😤"]

    // MARK: - Дни

    /// Ключ дня в часовом поясе календаря: «2026-10-11».
    public static func key(for date: Date, calendar: Calendar = .current) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    /// Начало дня по ключу; кривой ключ — nil.
    public static func date(forKey key: String, calendar: Calendar = .current) -> Date? {
        let parts = key.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        return calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))
    }

    /// Кусок сессии внутри одного календарного дня.
    public struct Slice: Hashable, Sendable {
        /// Начало дня.
        public let day: Date
        public let start: Date
        public let end: Date
        /// Доля сессии по стенным часам: активное время, знаки и страницы делятся по ней.
        public let share: Double
    }

    /// Сессия по дням: чтение с 23:30 до 00:30 — по половине двум дням, как в итогах
    /// года (ADR-083). Полночь и переход на летнее время — по календарю: его часовой
    /// пояс решает, в какой день попал кусок.
    public static func slices(_ session: ReadingSession, calendar: Calendar = .current) -> [Slice] {
        let start = session.startedAt
        let end = max(session.endedAt, start)
        let length = end.timeIntervalSince(start)
        guard length > 0 else {
            return [Slice(day: calendar.startOfDay(for: start), start: start, end: end, share: 1)]
        }
        var result: [Slice] = []
        var dayStart = calendar.startOfDay(for: start)
        // Месяц дней — предел на случай испорченной сессии.
        while dayStart < end, result.count < 31 {
            guard let next = calendar.date(byAdding: .day, value: 1, to: dayStart), next > dayStart else { break }
            let from = max(start, dayStart), to = min(end, next)
            if to > from {
                result.append(Slice(day: dayStart, start: from, end: to, share: to.timeIntervalSince(from) / length))
            }
            dayStart = next
        }
        return result
    }

    /// Активные секунды по дням (начало дня → секунды), сессии поделены по полуночи.
    public static func secondsByDay(_ sessions: [ReadingSession], calendar: Calendar = .current) -> [Date: Double] {
        var totals: [Date: Double] = [:]
        for session in sessions {
            for slice in slices(session, calendar: calendar) {
                totals[slice.day, default: 0] += session.activeSeconds * slice.share
            }
        }
        return totals
    }

    /// Насыщенность цвета дня в календаре, 0…4: не читали, до 15 минут, до 30, до часа,
    /// час и больше. Пороги постоянные, а не от самого долгого дня месяца: иначе
    /// один марафон делал бы бледными все остальные дни.
    public static func level(seconds: Double) -> Int {
        let minutes = seconds / 60
        switch minutes {
        case ..<0.5: return 0
        case ..<15: return 1
        case ..<30: return 2
        case ..<60: return 3
        default: return 4
        }
    }

    /// Клетка календаря.
    public struct DayCell: Hashable, Identifiable, Sendable {
        public let date: Date
        public let key: String
        public let seconds: Double
        public let level: Int
        public let hasNote: Bool
        public let mood: String?
        public var id: String { key }
    }

    /// Дни месяца по порядку — с минутами и отметкой записи.
    public static func month(
        year: Int, month: Int, sessions: [ReadingSession], notes: [DayNote], calendar: Calendar = .current
    ) -> [DayCell] {
        guard let first = calendar.date(from: DateComponents(year: year, month: month, day: 1)),
              let range = calendar.range(of: .day, in: .month, for: first) else { return [] }
        let totals = secondsByDay(sessions, calendar: calendar)
        let byDay = Dictionary(notes.map { ($0.day, $0) }, uniquingKeysWith: { first, _ in first })
        return range.compactMap { day in
            guard let date = calendar.date(from: DateComponents(year: year, month: month, day: day)) else { return nil }
            let key = key(for: date, calendar: calendar)
            let seconds = totals[calendar.startOfDay(for: date)] ?? 0
            let note = byDay[key]
            return DayCell(date: date, key: key, seconds: seconds, level: level(seconds: seconds),
                           hasNote: !(note?.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true),
                           mood: note?.mood)
        }
    }

    // MARK: - Один день

    /// Сессия (её кусок) в списке дня.
    public struct Entry: Hashable, Identifiable, Sendable {
        public let sessionID: UUID
        public let bookID: UUID
        public let start: Date
        public let end: Date
        public let seconds: Double
        /// Условные страницы: знаки / 1800, у комиксов и сканов — перелистанные.
        public let pages: Double
        public let kind: ReadingSession.Kind
        public var id: UUID { sessionID }
    }

    public struct DayHighlight: Hashable, Identifiable, Sendable {
        public let bookID: UUID
        public let highlight: Highlight
        public var id: UUID { highlight.id }
    }

    public struct Day: Sendable {
        public let date: Date
        public let key: String
        public let entries: [Entry]
        public let highlights: [DayHighlight]
        public var seconds: Double { entries.reduce(0) { $0 + $1.seconds } }
        public var pages: Double { entries.reduce(0) { $0 + $1.pages } }
    }

    /// Условные страницы сессии целиком (ADR-083).
    public static func pages(_ session: ReadingSession) -> Double {
        session.charactersRead > 0
            ? Double(session.charactersRead) / Double(YearRecap.charactersPerPage)
            : Double(session.pagesForward)
    }

    /// Что было в день `date`: куски сессий по времени и цитаты, выделенные в тот день.
    public static func day(
        _ date: Date, sessions: [ReadingSession], books: [BookRecord], annotations: [UUID: BookAnnotations],
        calendar: Calendar = .current
    ) -> Day {
        let dayStart = calendar.startOfDay(for: date)
        let audio = Set(books.filter(\.format.isAudio).map(\.id))
        var entries: [Entry] = []
        for session in sessions {
            for slice in slices(session, calendar: calendar) where slice.day == dayStart {
                entries.append(Entry(
                    sessionID: session.id, bookID: session.bookID, start: slice.start, end: slice.end,
                    seconds: session.activeSeconds * slice.share, pages: pages(session) * slice.share,
                    kind: session.kind(isAudio: audio.contains(session.bookID))
                ))
            }
        }
        entries.sort { ($0.start, $0.sessionID.uuidString) < ($1.start, $1.sessionID.uuidString) }
        var highlights: [DayHighlight] = []
        for (bookID, items) in annotations {
            for highlight in items.highlights where calendar.isDate(highlight.createdAt, inSameDayAs: dayStart) {
                highlights.append(DayHighlight(bookID: bookID, highlight: highlight))
            }
        }
        highlights.sort { ($0.highlight.createdAt, $0.id.uuidString) < ($1.highlight.createdAt, $1.id.uuidString) }
        return Day(date: dayStart, key: key(for: dayStart, calendar: calendar), entries: entries, highlights: highlights)
    }

    // MARK: - Слияние

    /// Записи всех устройств: по дню, свежая правка побеждает; удалённая позже
    /// последней правки не возвращается, написанная после удаления — возвращается.
    public static func merged(_ lists: [[DayNote]], deleted: [[UUID: Date]]) -> (notes: [DayNote], deleted: [UUID: Date]) {
        let result = ListMerge.merged(lists, deleted: deleted, updatedAt: \.updatedAt)
        return (result.items.sorted { $0.day < $1.day }, result.deleted)
    }
}

// MARK: - Хранилище

extension LibraryStore {
    private var diaryURL: URL { root.appendingPathComponent("reading-diary.json") }
    private var diaryDeletedURL: URL { root.appendingPathComponent("reading-diary-deleted.json") }

    public func dayNotes() -> [DayNote] {
        readJSON([DayNote].self, from: diaryURL) ?? []
    }

    public func deletedDayNotes() -> [UUID: Date] {
        readJSON([UUID: Date].self, from: diaryDeletedURL) ?? [:]
    }

    public func dayNote(for day: String) -> DayNote? {
        dayNotes().first { $0.day == day }
    }

    /// Записать день. Пустой текст без настроения — удаление с меткой: иначе запись
    /// вернулась бы с другого устройства. Без изменений — ничего не пишется.
    @discardableResult
    public func saveDayNote(day: String, text: String, mood: String?, now: Date = Date()) throws -> DayNote? {
        var list = dayNotes()
        let index = list.firstIndex { $0.day == day }
        let mood = (mood ?? "").isEmpty ? nil : mood
        let candidate = DayNote(day: day, text: text, mood: mood, createdAt: index.map { list[$0].createdAt } ?? now, updatedAt: now)
        if candidate.isEmpty {
            guard let index else { return nil }
            list.remove(at: index)
            var deleted = deletedDayNotes()
            deleted[candidate.id] = now
            try writeJSON(deleted, to: diaryDeletedURL)
            try writeDiary(list)
            return nil
        }
        if let index {
            guard list[index].text != text || list[index].mood != mood else { return list[index] }
            list[index] = candidate
        } else {
            list.append(candidate)
        }
        try writeDiary(list)
        return candidate
    }

    /// Дневник после слияния с другими устройствами — целиком.
    public func replaceDayNotes(_ notes: [DayNote], deleted: [UUID: Date]) throws {
        try writeJSON(deleted, to: diaryDeletedURL)
        try writeDiary(notes)
    }

    private func writeDiary(_ list: [DayNote]) throws {
        try writeJSON(list.sorted { $0.day < $1.day }, to: diaryURL)
        LibraryStore.post(.readingDiaryChanged)
    }
}
