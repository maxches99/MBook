import Foundation

/// Страницы бумажной сессии (ADR-119): с какой начал, на какой остановился, сколько всего.
public struct PaperSessionPages: Codable, Hashable, Sendable {
    public var from: Int
    public var to: Int
    /// Страниц в издании, если известно.
    public var total: Int?

    public init(from: Int, to: Int, total: Int? = nil) {
        self.from = from
        self.to = to
        self.total = total
    }

    public var read: Int { max(to - from, 0) }
}

/// Таймер «Читаю бумагу»: старт, пауза, стоп. Живёт вне экрана — в настройках
/// устройства, — чтобы пережить уход приложения в фон и перезапуск: человек читает
/// бумагу, телефон лежит рядом и гаснет.
public struct PaperTimer: Codable, Hashable, Sendable {
    /// Id будущей сессии.
    public let id: UUID
    public let bookID: UUID
    public let startedAt: Date
    /// Страница, с которой начал; nil — книга не начата или страница неизвестна.
    public var startPage: Int?
    /// Секунды до последней паузы.
    public var accumulated: Double
    /// Идёт с этого момента; nil — на паузе.
    public var runningSince: Date?
    /// Когда поставлен на паузу — конец сессии, если так и не продолжили.
    public var pausedAt: Date?

    /// Больше четырёх часов без паузы — скорее всего, забыли остановить: при остановке
    /// время предлагается поправить.
    public static let suspiciousSeconds: Double = 4 * 3600

    public init(id: UUID = UUID(), bookID: UUID, startPage: Int?, now: Date = Date()) {
        self.id = id
        self.bookID = bookID
        startedAt = now
        self.startPage = startPage
        accumulated = 0
        runningSince = now
    }

    public var isRunning: Bool { runningSince != nil }

    public func elapsed(at now: Date) -> Double {
        accumulated + (runningSince.map { max(now.timeIntervalSince($0), 0) } ?? 0)
    }

    public mutating func pause(at now: Date) {
        guard let since = runningSince else { return }
        accumulated += max(now.timeIntervalSince(since), 0)
        runningSince = nil
        pausedAt = now
    }

    public mutating func resume(at now: Date) {
        guard runningSince == nil else { return }
        runningSince = now
        pausedAt = nil
    }

    /// Момент, от которого счётчик в Live Activity и на экране идёт вверх: сейчас минус
    /// уже прочитанное. Пока таймер на паузе, счётчик стоит — его показывают числом.
    public func timerStart(at now: Date) -> Date {
        now.addingTimeInterval(-elapsed(at: now))
    }

    public func isSuspicious(at now: Date) -> Bool { elapsed(at: now) > Self.suspiciousSeconds }

    /// Конец сессии: пауза, если на ней и остановили, иначе — сейчас.
    public func endedAt(at now: Date) -> Date { runningSince == nil ? (pausedAt ?? now) : now }
}

/// Бумажные сессии: собрать из таймера или задним числом, применить к книге.
public enum PaperReading {
    /// Страницы в разумных границах: не меньше первой, «по» не раньше «с», не дальше
    /// конца книги, если он известен.
    public static func normalized(from: Int?, to: Int?, total: Int?) -> PaperSessionPages? {
        guard let to else { return nil }
        let total = total.flatMap { $0 > 0 ? $0 : nil }
        var end = max(to, 0)
        if let total { end = min(end, total) }
        let start = min(max(from ?? 0, 0), end)
        return PaperSessionPages(from: start, to: end, total: total)
    }

    /// Сессия по таймеру. `seconds` — поправленное время, если таймер забыли
    /// остановить; nil — сколько натикало. Пустая (меньше 10 секунд и ни страницы) — nil.
    public static func session(
        timer: PaperTimer, endPage: Int?, pageCount: Int?, seconds: Double? = nil, now: Date = Date()
    ) -> ReadingSession? {
        let active = max(seconds ?? timer.elapsed(at: now), 0)
        let pages = normalized(from: timer.startPage, to: endPage ?? timer.startPage, total: pageCount)
        var ended = max(timer.endedAt(at: now), timer.startedAt)
        // Поправленное время: забытый на ночь таймер — сессия кончилась вечером, а не утром.
        if seconds != nil { ended = min(ended, timer.startedAt.addingTimeInterval(active)) }
        let session = make(id: timer.id, bookID: timer.bookID, startedAt: timer.startedAt, endedAt: ended,
                           seconds: active, pages: pages)
        return session.isMeaningful ? session : nil
    }

    /// Сессия задним числом: «читал вчера вечером 40 минут, с 120-й по 160-ю».
    public static func manualSession(
        bookID: UUID, startedAt: Date, minutes: Int, fromPage: Int?, toPage: Int?, pageCount: Int?
    ) -> ReadingSession? {
        let seconds = Double(max(minutes, 0)) * 60
        let session = make(id: UUID(), bookID: bookID, startedAt: startedAt, endedAt: startedAt.addingTimeInterval(seconds),
                           seconds: seconds, pages: normalized(from: fromPage, to: toPage, total: pageCount))
        return session.isMeaningful ? session : nil
    }

    static func make(id: UUID, bookID: UUID, startedAt: Date, endedAt: Date, seconds: Double, pages: PaperSessionPages?) -> ReadingSession {
        let pages = pages ?? PaperSessionPages(from: 0, to: 0)
        let progress: (Int) -> Double = { page in
            guard let total = pages.total, total > 0 else { return 0 }
            return min(Double(page) / Double(total), 1)
        }
        return ReadingSession(
            id: id, bookID: bookID, startedAt: startedAt, endedAt: endedAt, activeSeconds: seconds,
            pagesForward: pages.read, charactersRead: 0,
            startProgression: progress(pages.from), endProgression: progress(pages.to), paper: pages
        )
    }

    /// Книга после сессии: страница — если сессия не старше уже записанной (сессия задним
    /// числом не отматывает закладку назад, сессия без страниц её не сбрасывает), число
    /// страниц, начало, конец книги.
    public static func apply(_ session: ReadingSession, to book: PaperBook) -> PaperBook {
        guard let pages = session.paper else { return book }
        var book = book
        if let total = pages.total, total > 0 { book.pageCount = total }
        // Без страниц (время без закладки) — закладка не трогается.
        if pages.to > 0, book.pageUpdatedAt.map({ session.endedAt >= $0 }) ?? true {
            book.currentPage = pages.to
            book.pageUpdatedAt = session.endedAt
        }
        book.startedAt = min(book.startedAt ?? session.startedAt, session.startedAt)
        if let total = book.pageCount, total > 0, pages.to >= total, book.finishedAt == nil {
            book.finishedAt = session.endedAt
        }
        return book
    }

    /// Страница, с которой начинать таймер: где остановился, если книга не дочитана.
    public static func startPage(of book: PaperBook) -> Int? {
        book.isFinished ? nil : book.currentPage
    }
}

// MARK: - Хранилище

extension LibraryStore {
    /// Записать бумажную сессию и сдвинуть закладку книги. Возвращает книгу после сессии.
    @discardableResult
    public func recordPaperSession(_ session: ReadingSession) throws -> PaperBook? {
        guard session.paper != nil else { return nil }
        record(session)
        return try updatePaperBook(session.bookID) { book in
            book = PaperReading.apply(session, to: book)
        }
    }

    /// Сессии бумажной книги — для её карточки.
    public func paperSessions(_ bookID: UUID) -> [ReadingSession] {
        readingSessions().filter { $0.bookID == bookID && $0.paper != nil }.sorted { $0.startedAt > $1.startedAt }
    }

    /// Удалить ошибочную сессию (поставил не то время задним числом).
    public func deletePaperSession(_ id: UUID) {
        removeSessions { $0.id == id && $0.paper != nil }
    }
}
