import Foundation
import MBookDomain

/// Прочтение книги (ADR-099): первое, перечитывание, третье… Хранятся только границы —
/// когда начали и когда дочитали. Сессии статистики, цитаты, закладки и заметки сами
/// ничего о прочтениях не знают: к прочтению их относит дата (`ReadingPasses.index`).
/// Поэтому ни один старый файл переписывать не нужно — миграция без потерь.
public struct ReadingPass: Codable, Hashable, Identifiable, Sendable {
    public let id: UUID
    /// Когда начали. nil — неизвестно: прочтение до MBook (дата из Goodreads, StoryGraph,
    /// LiveLib или отметка «прочитано» раньше первой сессии здесь).
    public var startedAt: Date?
    /// Когда дочитали. У текущего прочтения обычно nil: его конец — отметка «прочитано»
    /// записи (`BookRecord.finishedAt`) или сессия, дошедшая до конца книги.
    public var finishedAt: Date?

    public init(id: UUID = UUID(), startedAt: Date?, finishedAt: Date? = nil) {
        self.id = id
        self.startedAt = startedAt
        self.finishedAt = finishedAt
    }

    /// Прочтение до MBook: о нём известна только дата.
    public var isOutside: Bool { startedAt == nil }

    /// По этому ключу прочтения упорядочены: начало, у прочтений до MBook — конец.
    var sortDate: Date { startedAt ?? finishedAt ?? .distantPast }
}

/// Прочтения книги: откуда они берутся, как к ним относятся данные, как сливаются
/// копии с разных устройств (ADR-099). Чистые функции — под тестами.
public enum ReadingPasses {
    /// Новое прочтение начинается с начала книги: первые 5 %.
    public static let restartLimit = 0.05
    /// Выведенное по сессиям перечитывание засчитывается, если от начала прочитали
    /// подряд хотя бы 10 % книги: заглянуть в начало за цитатой — не перечитывание.
    public static let confirmReach = 0.10
    /// Два прочтения, начатые ближе 12 часов друг к другу, — одно и то же: так
    /// сходятся «Начать перечитывание» на iPhone и на Mac в один вечер.
    public static let duplicateWindow: TimeInterval = 12 * 3600
    /// Дочитали раньше первой сессии здесь больше чем на сутки — читали до MBook.
    public static let outsideMargin: TimeInterval = 24 * 3600

    // MARK: - Откуда берутся

    /// Прочтения книги. Сохранённые (книгу перечитывали явно или отказались от
    /// перечитывания) — как есть; без них — выведенные из сессий и отметки «прочитано».
    /// В обоих случаях спереди добавляются прочтения до MBook: даты дочитывания из
    /// истории чтения и отметка «прочитано» раньше первой сессии. Всегда хотя бы одно.
    public static func resolve(
        stored: [ReadingPass]?, sessions: [ReadingSession], finishedAt: Date?, otherFinishes: [Date] = []
    ) -> [ReadingPass] {
        var passes: [ReadingPass]
        if let stored, !stored.isEmpty {
            passes = normalized(stored)
        } else {
            passes = infer(sessions: sessions, finishedAt: finishedAt)
        }
        let firstStart = passes.compactMap(\.startedAt).min() ?? sessions.map(\.startedAt).min()
        let outside = (otherFinishes + [finishedAt].compactMap { $0 }).sorted()
        for date in outside where firstStart.map({ date < $0.addingTimeInterval(-outsideMargin) }) ?? true {
            let known = passes.contains { pass in
                pass.finishedAt.map { abs($0.timeIntervalSince(date)) < outsideMargin } ?? false
            }
            guard !known else { continue }
            passes.append(ReadingPass(id: outsideID(date), startedAt: nil, finishedAt: date))
        }
        passes = normalized(passes)
        if passes.isEmpty { passes = [ReadingPass(id: BookMatching.stableID("reading-pass-only"), startedAt: nil)] }
        return passes
    }

    /// Прочтения из сессий для книги, которую явно не перечитывали (данные до ADR-099):
    /// новое начинается с сессии, начатой в первых 5 % книги, после того как книгу
    /// дочитали (сессия дошла до порога «прочитано» или стоит отметка) — если дальше от
    /// начала прочитали подряд хотя бы 10 %. id прочтения — id его первой сессии:
    /// одно и то же на любом вызове.
    static func infer(sessions: [ReadingSession], finishedAt: Date?) -> [ReadingPass] {
        let sorted = sessions.sorted { ($0.startedAt, $0.id.uuidString) < ($1.startedAt, $1.id.uuidString) }
        guard let first = sorted.first else { return [] }
        var passes = [ReadingPass(id: first.id, startedAt: first.startedAt)]
        // Отметка раньше первой сессии — прочтение до MBook, его добавит `resolve`.
        var mark = finishedAt.flatMap { $0 >= first.startedAt.addingTimeInterval(-outsideMargin) ? $0 : nil }
        var finished: Date?
        for (index, session) in sorted.enumerated() {
            if let date = mark, date <= session.startedAt {
                finished = finished ?? date
                mark = nil
            }
            if index > 0, let done = finished, session.startedAt >= done, session.startProgression < restartLimit,
               confirmed(sorted, from: index) {
                passes[passes.count - 1].finishedAt = done
                passes.append(ReadingPass(id: session.id, startedAt: session.startedAt))
                finished = nil
            }
            if finished == nil, session.endProgression >= Shelf.finishedThreshold { finished = session.endedAt }
        }
        return passes
    }

    /// От сессии `index` читали подряд от начала хотя бы `confirmReach` книги: каждая
    /// следующая начинается не дальше 5 % от того, куда дошли.
    private static func confirmed(_ sessions: [ReadingSession], from index: Int) -> Bool {
        var reach = max(sessions[index].endProgression, sessions[index].startProgression)
        var next = index + 1
        while reach < confirmReach, next < sessions.count, sessions[next].startProgression <= reach + restartLimit {
            reach = max(reach, sessions[next].endProgression)
            next += 1
        }
        return reach >= confirmReach
    }

    private static func outsideID(_ date: Date) -> UUID {
        BookMatching.stableID("reading-pass-\(Int((date.timeIntervalSince1970 / 3600).rounded()))")
    }

    // MARK: - Порядок и слияние

    /// Прочтения по порядку: копии одного прочтения (тот же id) — одна запись, начало —
    /// раннее, конец — ранний из известных; прочтения, начатые ближе `duplicateWindow` к
    /// предыдущему, пока оно не дочитано, — одно (раннее). Результат зависит только от
    /// набора: порядок, в котором сходятся устройства, не важен.
    public static func normalized(_ passes: [ReadingPass]) -> [ReadingPass] {
        var byID: [UUID: ReadingPass] = [:]
        // Даты — до целой секунды: в файлах они ISO 8601 без долей, и прочтение, прочитанное
        // с диска или пришедшее с другого устройства, должно совпадать с записанным.
        func second(_ date: Date?) -> Date? { date.map { Date(timeIntervalSince1970: $0.timeIntervalSince1970.rounded(.down)) } }
        for var pass in passes {
            pass.startedAt = second(pass.startedAt)
            pass.finishedAt = second(pass.finishedAt)
            guard var current = byID[pass.id] else {
                byID[pass.id] = pass
                continue
            }
            current.startedAt = [current.startedAt, pass.startedAt].compactMap { $0 }.min()
            current.finishedAt = [current.finishedAt, pass.finishedAt].compactMap { $0 }.min()
            byID[pass.id] = current
        }
        // Прочтения до MBook — раньше всех: их «конец» может быть позже начала первого
        // здесь только у противоречивых данных, а у них место — всё равно впереди.
        let ordered = byID.values.sorted {
            ($0.isOutside ? 0 : 1, $0.sortDate, $0.id.uuidString) < ($1.isOutside ? 0 : 1, $1.sortDate, $1.id.uuidString)
        }
        var result: [ReadingPass] = []
        for pass in ordered {
            if var last = result.last, isDuplicate(pass, of: last) {
                last.finishedAt = [last.finishedAt, pass.finishedAt].compactMap { $0 }.min()
                result[result.count - 1] = last
            } else {
                result.append(pass)
            }
        }
        return result
    }

    private static func isDuplicate(_ pass: ReadingPass, of previous: ReadingPass) -> Bool {
        switch (previous.startedAt, pass.startedAt) {
        case (let a?, let b?):
            guard b.timeIntervalSince(a) < duplicateWindow else { return false }
            // Дочитали и начали заново в тот же вечер — это уже новое прочтение.
            if let done = previous.finishedAt, done <= b { return false }
            return true
        case (nil, nil):
            guard let a = previous.finishedAt, let b = pass.finishedAt else { return previous.finishedAt == pass.finishedAt }
            return abs(b.timeIntervalSince(a)) < outsideMargin
        default:
            return false
        }
    }

    /// Прочтения двух копий (синхронизация): объединение с `normalized`. Коммутативно и
    /// идемпотентно — прочтение, начатое на одном устройстве, не теряется на другом.
    public static func merged(_ a: [ReadingPass], _ b: [ReadingPass]) -> [ReadingPass] {
        normalized(a + b)
    }

    // MARK: - Что к какому прочтению относится

    /// Номер (с нуля) прочтения, к которому относится момент: последнее начатое не позже
    /// него. Раньше первого начатого здесь — первое начатое здесь: прочтения до MBook
    /// данных не получают (их здесь не читали).
    public static func index(of date: Date, in passes: [ReadingPass]) -> Int {
        var found: Int?
        for (index, pass) in passes.enumerated() {
            if let start = pass.startedAt, start <= date { found = index }
        }
        if let found { return found }
        return passes.firstIndex { $0.startedAt != nil } ?? max(passes.count - 1, 0)
    }

    /// Сессии прочтения.
    public static func sessions(_ sessions: [ReadingSession], pass: Int, in passes: [ReadingPass]) -> [ReadingSession] {
        sessions.filter { index(of: $0.startedAt, in: passes) == pass }
    }

    /// Цитаты, закладки и рукописные заметки прочтения — по дате создания. Словарик и
    /// метки удаления к прочтению не относятся и остаются как есть.
    public static func annotations(_ annotations: BookAnnotations, pass: Int, in passes: [ReadingPass]) -> BookAnnotations {
        var result = annotations
        result.highlights = annotations.highlights.filter { index(of: $0.createdAt, in: passes) == pass }
        result.bookmarks = annotations.bookmarks.filter { index(of: $0.createdAt, in: passes) == pass }
        result.inks = annotations.inks.filter { index(of: $0.createdAt, in: passes) == pass }
        return result
    }

    /// Когда дочитали прочтение: сохранённый конец, у последнего — отметка «прочитано»
    /// (если она не раньше его начала), иначе первая его сессия, дошедшая до конца книги.
    public static func finishDate(
        of pass: Int, in passes: [ReadingPass], sessions: [ReadingSession], recordFinishedAt: Date?
    ) -> Date? {
        guard passes.indices.contains(pass) else { return nil }
        if let done = passes[pass].finishedAt { return done }
        if pass == passes.count - 1, let done = recordFinishedAt,
           passes[pass].startedAt.map({ done >= $0 }) ?? true {
            return done
        }
        return self.sessions(sessions, pass: pass, in: passes)
            .filter { $0.endProgression >= Shelf.finishedThreshold }
            .map(\.endedAt).min()
    }

    // MARK: - Перечитывание

    /// Новое прочтение с `date`: у нынешнего проставляется конец (отметка «прочитано»,
    /// сессия до конца книги или, если не нашлось, сам `date`).
    public static func startingNew(
        from passes: [ReadingPass], sessions: [ReadingSession], recordFinishedAt: Date?, at date: Date, id: UUID = UUID()
    ) -> [ReadingPass] {
        var list = passes.isEmpty ? [ReadingPass(startedAt: nil)] : passes
        let last = list.count - 1
        let done = finishDate(of: last, in: list, sessions: sessions, recordFinishedAt: recordFinishedAt) ?? date
        list[last].finishedAt = min(done, date)
        list.append(ReadingPass(id: id, startedAt: date))
        return normalized(list)
    }

    /// С какого момента считать новое прочтение, начатое из карточки книги: если после
    /// конца нынешнего уже читали с начала книги — с той сессии (прочитанное до нажатия
    /// не теряется), иначе — сейчас.
    public static func restartDate(
        passes: [ReadingPass], sessions: [ReadingSession], recordFinishedAt: Date?, now: Date
    ) -> Date {
        let last = passes.count - 1
        guard last >= 0,
              let done = finishDate(of: last, in: passes, sessions: sessions, recordFinishedAt: recordFinishedAt) else {
            return now
        }
        let restart = sessions
            .filter { $0.startedAt > done && $0.startProgression < restartLimit }
            .map(\.startedAt).min()
        return restart.map { min($0, now) } ?? now
    }

    /// Предложить ли «Начать перечитывание?»: нынешнее прочтение дочитано, а читатель —
    /// в начале книги. Отказ помнится для этого прочтения (`declinedPass`).
    public static func shouldOffer(currentFinished: Bool, progression: Double, passCount: Int, declinedPass: Int?) -> Bool {
        currentFinished && progression < restartLimit && declinedPass != passCount
    }

    /// «2-е прочтение» — без числительных, которым нужны падежи.
    public static func title(_ number: Int) -> String {
        String(localized: "Прочтение \(number)")
    }
}

// MARK: - Хранилище

extension LibraryStore {
    /// Даты дочитывания этой книги из истории чтения без файла (Goodreads, StoryGraph,
    /// LiveLib, ADR-056): книгу могли прочитать до того, как она появилась на полке.
    func historyFinishes(for record: BookRecord) -> [Date] {
        let key = BookMatching.key(record)
        return readingHistory().filter { BookMatching.matches($0.matchKey, key) }.compactMap(\.finishedAt)
    }

    /// Прочтения книги — сохранённые или выведенные по датам (ADR-099).
    public func readingPasses(for bookID: UUID) async -> [ReadingPass] {
        await load()
        guard let record = records.first(where: { $0.id == bookID }) else { return [] }
        return passes(of: record)
    }

    func passes(of record: BookRecord) -> [ReadingPass] {
        ReadingPasses.resolve(
            stored: record.readingPasses, sessions: readingSessions().filter { $0.bookID == record.id },
            finishedAt: record.finishedAt, otherFinishes: historyFinishes(for: record)
        )
    }

    /// Начать перечитывание: новое прочтение, отметка «прочитано» уходит в конец прежнего
    /// (книга снова «читаю»), место — в начало книги. `at` nil — с первой сессии от начала
    /// после конца прежнего прочтения или сейчас. Возвращает прочтения.
    @discardableResult
    public func startRereading(bookID: UUID, at date: Date? = nil, now: Date = Date()) async -> [ReadingPass] {
        await load()
        guard let index = records.firstIndex(where: { $0.id == bookID }) else { return [] }
        let record = records[index]
        let sessions = readingSessions().filter { $0.bookID == bookID }
        let current = passes(of: record)
        let start = date ?? ReadingPasses.restartDate(
            passes: current, sessions: sessions, recordFinishedAt: record.finishedAt, now: now
        )
        let passes = ReadingPasses.startingNew(
            from: current, sessions: sessions, recordFinishedAt: record.finishedAt, at: start
        )
        records[index].readingPasses = passes
        records[index].readingPassesUpdatedAt = now
        if records[index].finishedAt != nil {
            records[index].finishedAt = nil
            records[index].reviewUpdatedAt = now
        }
        // Место — в начало: книга с полки откроется с первой страницы, а не с последней.
        if record.progression >= ReadingPasses.restartLimit {
            records[index].locator = .start
            records[index].progression = 0
            records[index].progressUpdatedAt = now
            records[index].syncedFrom = nil
        }
        try? save()
        notifyChanged(bookID)
        return passes
    }

    /// «Не сейчас» на предложении перечитать: прочтения, как они видятся сейчас,
    /// записываются — выведенные по сессиям дальше не пересчитываются, и чтение с
    /// начала без согласия новым прочтением не станет.
    public func keepReadingPasses(bookID: UUID, now: Date = Date()) async {
        await load()
        guard let index = records.firstIndex(where: { $0.id == bookID }), records[index].readingPasses == nil else { return }
        records[index].readingPasses = passes(of: records[index])
        records[index].readingPassesUpdatedAt = now
        try? save()
        notifyChanged(bookID)
    }

    /// Прочтения с другого устройства, уже слитые с местными.
    public func applySyncedReadingPasses(bookID: UUID, _ passes: [ReadingPass], at date: Date) async {
        await load()
        guard let index = records.firstIndex(where: { $0.id == bookID }) else { return }
        records[index].readingPasses = passes
        records[index].readingPassesUpdatedAt = max(date, records[index].readingPassesUpdatedAt ?? date)
        try? save()
    }

    /// Сравнение двух прочтений книги (номера с нуля).
    public func readingPassComparison(bookID: UUID, then: Int, now: Int) async -> ReadingPassComparison? {
        await load()
        guard let record = records.first(where: { $0.id == bookID }) else { return nil }
        let passes = passes(of: record)
        guard passes.indices.contains(then), passes.indices.contains(now), then != now else { return nil }
        let all = readingSessions()
        return ReadingPassComparison.make(
            passes: passes, then: then, now: now, sessions: all.filter { $0.bookID == bookID },
            annotations: annotations(for: bookID), outline: outline(for: bookID),
            usualPace: ReadingStats.charactersPerSecond(all), recordFinishedAt: record.finishedAt
        )
    }

    /// Сводка прочтений для карточки книги.
    public func readingPassSummaries(bookID: UUID) async -> [ReadingPassSummary] {
        await load()
        guard let record = records.first(where: { $0.id == bookID }) else { return [] }
        let passes = passes(of: record)
        let sessions = readingSessions().filter { $0.bookID == bookID }
        let notes = annotations(for: bookID)
        return passes.indices.map { index in
            ReadingPassSummary.make(
                passes: passes, index: index, sessions: sessions, annotations: notes, recordFinishedAt: record.finishedAt
            )
        }
    }
}

/// Строка прочтения в карточке книги: номер, даты, время, цитаты.
public struct ReadingPassSummary: Hashable, Identifiable, Sendable {
    public let index: Int
    public let pass: ReadingPass
    /// Начало: сохранённое или первая сессия.
    public let startedAt: Date?
    public let finishedAt: Date?
    public let seconds: Double
    public let highlights: Int
    public let isCurrent: Bool
    public var id: UUID { pass.id }
    public var number: Int { index + 1 }
    public var hasData: Bool { seconds > 0 || highlights > 0 }

    public static func make(
        passes: [ReadingPass], index: Int, sessions: [ReadingSession], annotations: BookAnnotations, recordFinishedAt: Date?
    ) -> ReadingPassSummary {
        let own = ReadingPasses.sessions(sessions, pass: index, in: passes)
        let notes = ReadingPasses.annotations(annotations, pass: index, in: passes)
        return ReadingPassSummary(
            index: index, pass: passes[index],
            startedAt: passes[index].isOutside ? nil : ([passes[index].startedAt] + own.map(\.startedAt)).compactMap { $0 }.min(),
            finishedAt: ReadingPasses.finishDate(of: index, in: passes, sessions: sessions, recordFinishedAt: recordFinishedAt),
            seconds: own.reduce(0) { $0 + $1.activeSeconds },
            highlights: notes.highlights.count,
            isCurrent: index == passes.count - 1
        )
    }

    /// «март 2025 — 3 апр. 2025», «до MBook · дочитана 12 мая 2019», «с 5 окт. 2026».
    public var dates: String {
        let day = Date.FormatStyle.dateTime.day().month(.abbreviated).year()
        switch (startedAt, finishedAt) {
        case (let start?, let end?):
            return "\(start.formatted(day)) — \(end.formatted(day))"
        case (let start?, nil):
            return String(localized: "с \(start.formatted(day))")
        case (nil, let end?):
            return pass.isOutside ? String(localized: "до MBook · дочитана \(end.formatted(day))")
                : String(localized: "дочитана \(end.formatted(day))")
        case (nil, nil):
            return pass.isOutside ? String(localized: "до MBook") : ""
        }
    }
}
