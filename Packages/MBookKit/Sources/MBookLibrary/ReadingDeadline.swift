import Foundation

/// «Дочитать к дате» (ADR-088): последний день, дни недели, в которые читаю, и от чего
/// считается план. Сам план — `DeadlinePlan`, чистая функция от срока, места и темпа.
public struct ReadingDeadline: Codable, Hashable, Sendable {
    /// Последний день, «yyyy-MM-dd» (`QuoteDigest.dayKey`): день, а не момент — в другом
    /// часовом поясе срок остаётся тем же числом.
    public var day: String
    /// Дни недели для чтения: `Calendar` weekday, 1 — воскресенье … 7 — суббота.
    /// nil — каждый день.
    public var weekdays: [Int]?
    /// С какого дня и места считается ровная линия «по плану»: ставятся заново,
    /// когда срок меняют.
    public var setAt: Date
    public var startProgression: Double
    /// Когда срок поставили впервые — для «успели за N дней»; правка срока его не трогает.
    public var createdAt: Date
    /// Где были в начале дня: первое открытие книги сегодня. По нему считается,
    /// сколько прочитано сегодня, даже если сессии сегодня были на другом устройстве.
    public var dayStart: DayMark?

    public struct DayMark: Codable, Hashable, Sendable {
        public var day: String
        public var progression: Double

        public init(day: String, progression: Double) {
            self.day = day
            self.progression = progression
        }
    }

    /// Будни — частый выбор «только по рабочим дням».
    public static let weekdaysOnly = [2, 3, 4, 5, 6]

    public init(day: String, weekdays: [Int]? = nil, setAt: Date, startProgression: Double,
                createdAt: Date? = nil, dayStart: DayMark? = nil) {
        self.day = day
        let days = weekdays.map { Array(Set($0.filter { (1...7).contains($0) })).sorted() }
        self.weekdays = (days?.isEmpty ?? true) || days?.count == 7 ? nil : days
        self.setAt = setAt
        self.startProgression = min(max(startProgression, 0), 1)
        self.createdAt = createdAt ?? setAt
        self.dayStart = dayStart
    }

    public init(date: Date, weekdays: [Int]? = nil, setAt: Date = Date(), startProgression: Double,
                calendar: Calendar = .current) {
        self.init(day: QuoteDigest.dayKey(date, calendar: calendar), weekdays: weekdays,
                  setAt: setAt, startProgression: startProgression)
    }

    /// Начало последнего дня.
    public func date(calendar: Calendar = .current) -> Date? {
        Self.date(fromKey: day, calendar: calendar)
    }

    public static func date(fromKey key: String, calendar: Calendar = .current) -> Date? {
        let parts = key.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        return calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))
    }

    public func isReadingDay(_ date: Date, calendar: Calendar = .current) -> Bool {
        Self.isReadingDay(date, weekdays: weekdays, calendar: calendar)
    }

    static func isReadingDay(_ date: Date, weekdays: [Int]?, calendar: Calendar) -> Bool {
        guard let weekdays else { return true }
        return weekdays.contains(calendar.component(.weekday, from: date))
    }

    /// Дней чтения с `from` по `through` включительно (0, если `through` раньше).
    public static func readingDays(from: Date, through: Date, weekdays: [Int]?, calendar: Calendar = .current) -> Int {
        var day = calendar.startOfDay(for: from)
        let last = calendar.startOfDay(for: through)
        var count = 0
        var steps = 0
        while day <= last, steps < 3700 {
            if isReadingDay(day, weekdays: weekdays, calendar: calendar) { count += 1 }
            guard let next = calendar.date(byAdding: .day, value: 1, to: day) else { break }
            day = next
            steps += 1
        }
        return count
    }

    /// Начало дня с этого устройства и с другого: за один день — меньшее (раньше утром
    /// были там), за разные — более поздний день.
    public static func mergedDayStart(_ marks: [DayMark?]) -> DayMark? {
        let list = marks.compactMap { $0 }
        guard let latest = list.map(\.day).max() else { return nil }
        let progression = list.filter { $0.day == latest }.map(\.progression).min() ?? 0
        return DayMark(day: latest, progression: progression)
    }
}

// MARK: - План

/// План чтения к сроку на сегодня: сколько читать в день, сколько осталось сегодня,
/// по плану ли. Пересчитывается каждый день от того, где были утром: отстали —
/// остаток делится на оставшиеся дни, а не копится долгом.
public struct DeadlinePlan: Hashable, Sendable {
    public enum Status: Hashable, Sendable {
        case onTrack
        /// Позади ровной линии на долю книги.
        case behind(Double)
        case ahead(Double)
        /// Срок прошёл, книга не дочитана.
        case overdue
        case finished
    }

    public let deadline: ReadingDeadline
    public let deadlineDate: Date
    public let today: Date
    public let todayIsReadingDay: Bool
    /// Дней чтения с сегодня (если сегодня читаю) по последний.
    public let readingDaysLeft: Int
    /// Календарных дней до срока, считая сегодня и последний.
    public let calendarDaysLeft: Int
    public let progression: Double
    public let dayStartProgression: Double
    /// Доля книги на сегодня; в день без чтения — 0.
    public let todayQuota: Double
    /// Доля книги в день чтения: сегодняшняя, а в день без чтения — со следующего.
    public let dailyQuota: Double
    /// Прочитано сегодня, доля книги.
    public let readToday: Double
    /// Секунд на всю книгу по своему темпу; nil — оценить не по чему (план в процентах).
    public let secondsPerBook: Double?
    public let status: Status

    /// Сколько ещё читать сегодня, доля книги.
    public var todayLeft: Double { max(todayQuota - readToday, 0) }

    /// Меньше этого — «уже всё»: пересборка страницы сдвигает долю на волосок.
    public var tolerance: Double {
        guard let secondsPerBook, secondsPerBook > 0 else { return 0.005 }
        return min(max(60 / secondsPerBook, 0.001), 0.01)
    }

    public var isActive: Bool {
        switch status {
        case .overdue, .finished: false
        default: true
        }
    }

    /// Сегодняшний план выполнен (или сегодня не читаю).
    public var isTodayDone: Bool { !todayIsReadingDay || todayLeft <= tolerance }

    /// Доля сегодняшнего плана, 0…1 — для кольца.
    public var todayFraction: Double {
        guard todayQuota > 0 else { return todayIsReadingDay ? 1 : 0 }
        return min(readToday / todayQuota, 1)
    }

    public func seconds(_ fraction: Double) -> Double? {
        secondsPerBook.map { $0 * fraction }
    }

    // MARK: Расчёт

    /// `dayStart` — где были в начале сегодняшнего дня (`dayStart(...)`).
    public static func make(
        deadline: ReadingDeadline, progression: Double, isFinished: Bool = false, dayStart: Double? = nil,
        secondsPerBook: Double?, now: Date = Date(), calendar: Calendar = .current
    ) -> DeadlinePlan {
        let today = calendar.startOfDay(for: now)
        let last = deadline.date(calendar: calendar) ?? today
        let p = min(max(progression, 0), 1)
        let start = min(max(dayStart ?? p, 0), 1)
        let readToday = max(p - start, 0)
        let calendarDays = max((calendar.dateComponents([.day], from: today, to: last).day ?? 0) + 1, 0)
        let pace = secondsPerBook.flatMap { $0 > 0 && $0.isFinite ? $0 : nil }

        func plan(_ status: Status, readingToday: Bool = false, daysLeft: Int = 0,
                  todayQuota: Double = 0, dailyQuota: Double = 0) -> DeadlinePlan {
            DeadlinePlan(
                deadline: deadline, deadlineDate: last, today: today, todayIsReadingDay: readingToday,
                readingDaysLeft: daysLeft, calendarDaysLeft: calendarDays, progression: p,
                dayStartProgression: start, todayQuota: todayQuota, dailyQuota: dailyQuota,
                readToday: readToday, secondsPerBook: pace, status: status
            )
        }
        if isFinished { return plan(.finished) }
        if today > last { return plan(.overdue) }

        var readingToday = deadline.isReadingDay(today, calendar: calendar)
        var daysLeft = ReadingDeadline.readingDays(from: today, through: last, weekdays: deadline.weekdays, calendar: calendar)
        if daysLeft == 0 {
            // Дней чтения до срока не осталось (срок в выходной), а он ещё не прошёл: догнать сегодня.
            readingToday = true
            daysLeft = 1
        }
        let todayQuota = readingToday ? max(1 - start, 0) / Double(daysLeft) : 0
        let dailyQuota = readingToday ? todayQuota : max(1 - p, 0) / Double(daysLeft)

        // Ровная линия от дня, когда поставили срок: где надо было быть вчера вечером и сегодня вечером.
        let setDay = calendar.startOfDay(for: deadline.setAt)
        let total = max(ReadingDeadline.readingDays(from: setDay, through: last, weekdays: deadline.weekdays, calendar: calendar), 1)
        func ideal(_ day: Date) -> Double {
            guard day >= setDay else { return deadline.startProgression }
            let done = min(ReadingDeadline.readingDays(from: setDay, through: day, weekdays: deadline.weekdays, calendar: calendar), total)
            return deadline.startProgression + (1 - deadline.startProgression) * Double(done) / Double(total)
        }
        let yesterday = calendar.date(byAdding: .day, value: -1, to: today) ?? today
        var draft = plan(.onTrack, readingToday: readingToday, daysLeft: daysLeft, todayQuota: todayQuota, dailyQuota: dailyQuota)
        let tolerance = draft.tolerance
        let behind = ideal(yesterday) - p
        let ahead = p - ideal(today)
        if behind > tolerance {
            draft = plan(.behind(behind), readingToday: readingToday, daysLeft: daysLeft, todayQuota: todayQuota, dailyQuota: dailyQuota)
        } else if ahead > tolerance {
            draft = plan(.ahead(ahead), readingToday: readingToday, daysLeft: daysLeft, todayQuota: todayQuota, dailyQuota: dailyQuota)
        }
        return draft
    }

    /// Где были в начале сегодняшнего дня: отметка первого открытия сегодня и начало
    /// первой сегодняшней сессии — что раньше по книге; нет ни того, ни другого — сейчас.
    public static func dayStart(
        deadline: ReadingDeadline, progression: Double, sessions: [ReadingSession],
        now: Date = Date(), calendar: Calendar = .current
    ) -> Double {
        let today = calendar.startOfDay(for: now)
        let key = QuoteDigest.dayKey(now, calendar: calendar)
        var candidates: [Double] = []
        if let mark = deadline.dayStart, mark.day == key { candidates.append(mark.progression) }
        if let first = sessions.filter({ $0.startedAt >= today && $0.startedAt <= now }).min(by: { $0.startedAt < $1.startedAt }) {
            candidates.append(first.startProgression)
        }
        return min(candidates.min() ?? progression, progression)
    }

    /// Секунд на всю книгу — тот же темп, что у «N мин до конца» и автолистания:
    /// знаки книги (`outline.json`) на темп этой книги, иначе общий. Аудио — длительность;
    /// без знаков — время своих сессий на пройденную ими долю, потом оценка по размеру
    /// файла. PDF и комиксы без своих сессий — nil, план в процентах.
    public static func secondsPerBook(_ book: BookRecord, characters: Int?, sessions: [ReadingSession]) -> Double? {
        if book.format.isAudio { return book.audioDuration.flatMap { $0 > 0 ? $0 : nil } }
        let own = sessions.filter { $0.bookID == book.id }
        let pace = ReadingStats.charactersPerSecond(own) ?? ReadingStats.charactersPerSecond(sessions) ?? ReadingProfile.defaultPace
        if let characters, characters > 0 { return Double(characters) / pace }
        if let measured = ReadingProfile(sessions: own).secondsPerBook[book.id] { return measured }
        return ReadingProfile.estimatedCharacters(book).map { $0 / pace }
    }

    // MARK: Слова

    /// «≈23 мин» или «≈4 %».
    public func amount(_ fraction: Double) -> String {
        if let seconds = seconds(fraction) {
            return seconds < 60 ? String(localized: "меньше минуты") : String(localized: "≈\(ReadingStats.duration(seconds))")
        }
        let percent = max(Int((fraction * 100).rounded()), 1)
        return String(localized: "≈\(percent) %")
    }

    /// «≈23 мин в день».
    public var dailyText: String { String(localized: "\(amount(dailyQuota)) в день") }

    /// «по плану», «отстаёте на 40 мин», «опережаете на 1 ч».
    public var statusText: String {
        switch status {
        case .onTrack: String(localized: "по плану")
        case .behind(let fraction): String(localized: "отстаёте на \(Self.plain(amount(fraction)))")
        case .ahead(let fraction): String(localized: "опережаете на \(Self.plain(amount(fraction)))")
        case .overdue: String(localized: "срок прошёл")
        case .finished: String(localized: "дочитана")
        }
    }

    /// «Сегодня ещё 12 мин», «На сегодня всё», «Сегодня — без чтения».
    public var todayText: String {
        if !todayIsReadingDay { return String(localized: "Сегодня — без чтения по плану") }
        if isTodayDone { return String(localized: "На сегодня всё") }
        return String(localized: "Сегодня ещё \(Self.plain(amount(todayLeft)))")
    }

    /// «до 31 октября».
    public var deadlineText: String {
        String(localized: "до \(deadlineDate.formatted(.dateTime.day().month(.wide)))")
    }

    /// Одной строкой для карточки и панели: «≈23 мин в день · по плану».
    public var summary: String {
        switch status {
        case .overdue: String(localized: "Срок \(deadlineDate.formatted(.dateTime.day().month(.wide))) прошёл")
        case .finished: String(localized: "Дочитана")
        default: "\(dailyText) · \(statusText)"
        }
    }

    /// «≈» лишний внутри фразы «отстаёте на ≈40 мин» — точности там и так нет.
    public static func plain(_ text: String) -> String {
        text.hasPrefix("≈") ? String(text.dropFirst()) : text
    }

    /// Строка «конца книги»: «Успели за 12 дн. — на 3 дн. раньше срока».
    public static func finishLine(_ deadline: ReadingDeadline, finishedAt: Date = Date(), calendar: Calendar = .current) -> String? {
        guard let last = deadline.date(calendar: calendar) else { return nil }
        let start = calendar.startOfDay(for: deadline.createdAt)
        let end = calendar.startOfDay(for: finishedAt)
        let days = max((calendar.dateComponents([.day], from: start, to: end).day ?? 0) + 1, 1)
        let margin = calendar.dateComponents([.day], from: end, to: last).day ?? 0
        if margin > 0 { return String(localized: "Успели за \(days) дн. — на \(margin) дн. раньше срока") }
        if margin == 0 { return String(localized: "Успели за \(days) дн. — точно в срок") }
        return String(localized: "Дочитали за \(days) дн. — на \(-margin) дн. позже срока")
    }
}

// MARK: - Сегодня по всем книгам

/// «Сегодня»: книги со сроком, их план на сегодня и сколько всего ещё читать.
public struct DeadlineToday: Sendable {
    public struct Item: Identifiable, Sendable {
        public let book: BookRecord
        public let plan: DeadlinePlan
        public var id: UUID { book.id }
    }

    /// Активные — сначала несделанные сегодня, ближе срок — выше; просроченные — в конце.
    public let items: [Item]

    public init(_ items: [Item]) {
        self.items = items.sorted { a, b in
            func rank(_ item: Item) -> (Int, Int, Date, String) {
                (item.plan.isActive ? 0 : 1, item.plan.isTodayDone ? 1 : 0, item.plan.deadlineDate, item.book.sortTitle)
            }
            return rank(a) < rank(b)
        }
    }

    public var active: [Item] { items.filter(\.plan.isActive) }
    public var pending: [Item] { active.filter { !$0.plan.isTodayDone } }

    /// Ещё читать сегодня по всем книгам, секунд; у книги без оценки темпа — nil.
    public var secondsLeft: Double? {
        var total = 0.0
        for item in pending {
            guard let seconds = item.plan.seconds(item.plan.todayLeft) else { return nil }
            total += seconds
        }
        return total
    }

    /// «Сегодня к сроку: ещё 35 мин · книг: 2» или «На сегодня всё».
    public var headline: String {
        if pending.isEmpty { return String(localized: "К сроку: на сегодня всё") }
        let books = pending.count
        if let seconds = secondsLeft {
            let time = seconds < 60 ? String(localized: "меньше минуты") : ReadingStats.duration(seconds)
            return books == 1
                ? String(localized: "К сроку: сегодня ещё \(time)")
                : String(localized: "К сроку: сегодня ещё \(time) · книг: \(books)")
        }
        return String(localized: "К сроку сегодня — книг: \(books)")
    }
}

// MARK: - Напоминания

/// Напоминание «сегодня ещё не дочитали к сроку» на неделю вперёд: чистый расчёт —
/// приложение ставит по нему уведомления (`DeadlineReminders`).
public enum DeadlineReminderPlan {
    public struct Notice: Hashable, Sendable {
        public let day: String
        public let fireDate: Date
        public let body: String
        /// Книга, которую откроет нажатие: первая несделанная.
        public let bookID: UUID
    }

    /// `minutes` — время напоминания, минуты от полуночи. Сегодня — только если план
    /// не выполнен и время ещё не прошло; дальше — дни чтения до срока каждой книги.
    public static func notices(_ today: DeadlineToday, minutes: Int, days: Int = 7,
                               now: Date = Date(), calendar: Calendar = .current) -> [Notice] {
        let start = calendar.startOfDay(for: now)
        var result: [Notice] = []
        for offset in 0..<max(days, 0) {
            guard let day = calendar.date(byAdding: .day, value: offset, to: start),
                  let fire = calendar.date(bySettingHour: minutes / 60, minute: minutes % 60, second: 0, of: day),
                  fire > now else { continue }
            let items = today.active.filter { item in
                if offset == 0 { return !item.plan.isTodayDone }
                return day <= item.plan.deadlineDate && item.plan.deadline.isReadingDay(day, calendar: calendar)
            }
            guard let first = items.first else { continue }
            let body: String
            if items.count == 1 {
                let plan = first.plan
                body = offset == 0
                    ? String(localized: "«\(first.book.title)»: сегодня ещё \(DeadlinePlan.plain(plan.amount(plan.todayLeft))) — \(plan.deadlineText).")
                    : String(localized: "«\(first.book.title)»: по плану \(plan.dailyText) — \(plan.deadlineText).")
            } else {
                let titles = items.prefix(3).map { "«\($0.book.title)»" }.joined(separator: ", ")
                if offset == 0, let seconds = DeadlineToday(items).secondsLeft {
                    body = String(localized: "Сегодня ещё \(ReadingStats.duration(seconds)): \(titles).")
                } else {
                    body = String(localized: "По плану сегодня: \(titles).")
                }
            }
            result.append(Notice(day: QuoteDigest.dayKey(day, calendar: calendar), fireDate: fire, body: body, bookID: first.book.id))
        }
        return result
    }
}

// MARK: - Хранилище

extension LibraryStore {
    /// Поставить, поменять или снять срок. Новый срок — ровная линия от сегодняшнего
    /// места; правка — тоже от сегодня, но «за N дней» считается с первого раза.
    public func setDeadline(bookID: UUID, _ deadline: ReadingDeadline?, at date: Date = Date()) async {
        await load()
        guard let index = records.firstIndex(where: { $0.id == bookID }) else { return }
        var value = deadline
        if var new = value, let old = records[index].deadline {
            new.createdAt = min(old.createdAt, new.createdAt)
            new.dayStart = new.dayStart ?? old.dayStart
            value = new
        }
        records[index].deadline = value
        records[index].deadlineUpdatedAt = date
        try? save()
        notifyChanged(bookID)
    }

    /// Срок с другого устройства (свежая правка победила там).
    public func applySyncedDeadline(bookID: UUID, _ deadline: ReadingDeadline?, at date: Date) async {
        await load()
        guard let index = records.firstIndex(where: { $0.id == bookID }) else { return }
        records[index].deadline = deadline
        records[index].deadlineUpdatedAt = date
        try? save()
    }

    /// Отметить, где были в начале дня: зовётся при открытии книги. Уже отмечено
    /// сегодня — не трогаем; правкой срока это не считается.
    func markDeadlineDay(at index: Int, now: Date = Date()) {
        guard var deadline = records[index].deadline else { return }
        let key = QuoteDigest.dayKey(now)
        guard deadline.dayStart?.day != key else { return }
        deadline.dayStart = .init(day: key, progression: records[index].progression)
        records[index].deadline = deadline
    }

    /// Планы всех книг со сроком: темп — по сессиям, знаки — из `outline.json`.
    public func deadlineToday(now: Date = Date(), calendar: Calendar = .current) async -> DeadlineToday {
        let books = await self.books().filter { $0.deadline != nil }
        guard !books.isEmpty else { return DeadlineToday([]) }
        let sessions = readingSessions()
        return DeadlineToday(books.compactMap { book in
            plan(book, deadline: book.deadline, sessions: sessions, now: now, calendar: calendar).map { .init(book: book, plan: $0) }
        })
    }

    /// План книги с этим сроком — для предпросмотра в редакторе срока (ещё не сохранён)
    /// и для карточки. nil — книги нет или срок не задан.
    public func deadlinePlan(bookID: UUID, deadline: ReadingDeadline? = nil, now: Date = Date(),
                             calendar: Calendar = .current) async -> DeadlinePlan? {
        guard let book = await book(id: bookID) else { return nil }
        return plan(book, deadline: deadline ?? book.deadline, sessions: readingSessions(), now: now, calendar: calendar)
    }

    private func plan(_ book: BookRecord, deadline: ReadingDeadline?, sessions: [ReadingSession],
                      now: Date, calendar: Calendar) -> DeadlinePlan? {
        guard let deadline else { return nil }
        let characters = outline(for: book.id).map { $0.spineCharacters.reduce(0, +) }
        return DeadlinePlan.make(
            deadline: deadline, progression: book.progression, isFinished: book.isFinished,
            dayStart: DeadlinePlan.dayStart(deadline: deadline, progression: book.progression,
                                            sessions: sessions.filter { $0.bookID == book.id }, now: now, calendar: calendar),
            secondsPerBook: DeadlinePlan.secondsPerBook(book, characters: characters, sessions: sessions),
            now: now, calendar: calendar
        )
    }
}
