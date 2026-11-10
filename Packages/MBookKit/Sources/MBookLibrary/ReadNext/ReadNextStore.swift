import Foundation

/// «Не сейчас» и «Не интересно» в «Что почитать» (ADR-121): пометка записи книги.
/// Синхронизируется, как срок и оценка: свежая правка побеждает, снятая — тоже правка.
public struct ReadNextMark: Codable, Hashable, Sendable {
    /// «Не сейчас» — до этого момента; nil — «Не интересно»: больше не предлагать.
    public var until: Date?

    public init(until: Date?) {
        self.until = until
    }

    public static let notInterested = ReadNextMark(until: nil)

    /// «Не сейчас»: спрятать на `ReadNext.snoozeDays` дней.
    public static func notNow(from now: Date, calendar: Calendar = .current) -> ReadNextMark {
        ReadNextMark(until: calendar.date(byAdding: .day, value: ReadNext.snoozeDays, to: now) ?? now)
    }

    public var isPermanent: Bool { until == nil }

    /// Прячет ли книгу из выдачи сейчас.
    public func hides(at now: Date) -> Bool { until.map { $0 > now } ?? true }
}

extension LibraryStore {
    /// Поставить или снять пометку подбора.
    public func setReadNextMark(bookID: UUID, _ mark: ReadNextMark?, at date: Date = Date()) async {
        await load()
        guard let index = records.firstIndex(where: { $0.id == bookID }) else { return }
        records[index].readNextMark = mark
        records[index].readNextMarkUpdatedAt = date
        try? save()
        notifyChanged(bookID)
    }

    /// Пометка с другого устройства (свежая правка победила там).
    public func applySyncedReadNextMark(bookID: UUID, _ mark: ReadNextMark?, at date: Date) async {
        await load()
        guard let index = records.firstIndex(where: { $0.id == bookID }) else { return }
        records[index].readNextMark = mark
        records[index].readNextMarkUpdatedAt = date
        try? save()
    }

    /// Спрятанные из подбора («Не сейчас», пока не истекло, и «Не интересно») — для списка
    /// «Скрытые» с возвратом; недавно спрятанные первыми.
    public func hiddenFromReadNext(at date: Date = Date()) async -> [BookRecord] {
        await books().filter { $0.readNextMark?.hides(at: date) == true }
            .sorted { ($0.readNextMarkUpdatedAt ?? .distantPast) > ($1.readNextMarkUpdatedAt ?? .distantPast) }
    }

    /// Всё, что подбору нужно сверх записей: темп, конец последней сессии каждой книги,
    /// главы начатых книг (`outline.json` — только у них: файлов сотни, а не тысячи),
    /// история чтения без файлов. Сложность и векторы аннотаций считают другие — их передают.
    public func readNextContext(
        now: Date = Date(), calendar: Calendar = .current, readerLanguage: String,
        difficulty: [UUID: ReadingDifficulty] = [:], vectors: [UUID: [Float]] = [:]
    ) async -> ReadNextContext {
        let books = await books()
        let sessions = readingSessions()
        var lastRead: [UUID: Date] = [:]
        for session in sessions {
            lastRead[session.bookID] = max(session.endedAt, lastRead[session.bookID] ?? session.endedAt)
        }
        var outlines: [UUID: BookOutline] = [:]
        for book in books where !book.isFinished && book.progression > ReadNext.startedAbove {
            if let outline = outline(for: book.id) { outlines[book.id] = outline }
        }
        return ReadNextContext(
            now: now, calendar: calendar, reading: ReadingProfile(sessions: sessions), outlines: outlines,
            lastRead: lastRead, difficulty: difficulty, readerLanguage: readerLanguage, history: readingHistory(),
            vectors: vectors
        )
    }
}
