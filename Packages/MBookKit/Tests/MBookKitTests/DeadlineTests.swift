import Foundation
import MBookDomain
import Testing
@testable import MBookLibrary
@testable import MBookSync

@Suite("Дедлайн у книги")
struct DeadlineTests {
    static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Moscow")!
        calendar.firstWeekday = 2
        return calendar
    }()

    /// День октября 2026 в `hour` часов по Москве. 12 октября 2026 — понедельник.
    static func day(_ day: Int, hour: Int = 12, month: Int = 10) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: month, day: day, hour: hour))!
    }

    static func deadline(until: Int, setOn: Int, from progression: Double = 0, weekdays: [Int]? = nil) -> ReadingDeadline {
        ReadingDeadline(date: day(until), weekdays: weekdays, setAt: day(setOn, hour: 9), startProgression: progression, calendar: calendar)
    }

    static func plan(_ deadline: ReadingDeadline, at progression: Double, dayStart: Double? = nil, now: Date,
                     secondsPerBook: Double? = 36_000, finished: Bool = false) -> DeadlinePlan {
        DeadlinePlan.make(deadline: deadline, progression: progression, isFinished: finished, dayStart: dayStart,
                          secondsPerBook: secondsPerBook, now: now, calendar: calendar)
    }

    @Test("Каждый день: остаток книги на оставшиеся дни, в минутах по темпу")
    func evenPlan() {
        // Срок поставили сегодня утром, до 21-го — 10 дней с сегодняшним.
        let deadline = Self.deadline(until: 21, setOn: 12, from: 0.2)
        let plan = Self.plan(deadline, at: 0.2, now: Self.day(12))
        #expect(plan.readingDaysLeft == 10)
        #expect(plan.calendarDaysLeft == 10)
        #expect(abs(plan.todayQuota - 0.08) < 1e-9)
        // 10 часов на книгу × 8 % = 48 минут.
        #expect(plan.seconds(plan.todayQuota) == 2880)
        #expect(plan.dailyText == "≈48 мин в день")
        #expect(plan.status == .onTrack)
        #expect(plan.todayText == "Сегодня ещё 48 мин")
        #expect(!plan.isTodayDone)

        // Прочитали половину сегодняшнего — «ещё 24 мин»; всё — «на сегодня всё».
        let half = Self.plan(deadline, at: 0.24, dayStart: 0.2, now: Self.day(12, hour: 20))
        #expect(half.todayText == "Сегодня ещё 24 мин")
        #expect(abs(half.todayFraction - 0.5) < 1e-9)
        let done = Self.plan(deadline, at: 0.28, dayStart: 0.2, now: Self.day(12, hour: 21))
        #expect(done.isTodayDone)
        #expect(done.todayText == "На сегодня всё")
        #expect(done.todayFraction == 1)
    }

    @Test("Отстали — план пересчитан от того, где были утром, и сказано, на сколько")
    func behindAndAhead() {
        // С 12-го по 21-е, с нуля: по 10 % в день. 15-го утром по плану надо быть на 30 %.
        let deadline = Self.deadline(until: 21, setOn: 12)
        let behind = Self.plan(deadline, at: 0.1, dayStart: 0.1, now: Self.day(15))
        guard case .behind(let lag) = behind.status else { Issue.record("ожидалось «отстаёте»"); return }
        #expect(abs(lag - 0.2) < 1e-9)
        #expect(behind.statusText == "отстаёте на 2 ч")
        // Остаток 90 % на 7 дней (15…21) — пересчёт, а не долг.
        #expect(behind.readingDaysLeft == 7)
        #expect(abs(behind.todayQuota - 0.9 / 7) < 1e-9)

        let ahead = Self.plan(deadline, at: 0.6, dayStart: 0.6, now: Self.day(15))
        guard case .ahead(let lead) = ahead.status else { Issue.record("ожидалось «опережаете»"); return }
        #expect(abs(lead - 0.2) < 1e-9)
        #expect(ahead.statusText == "опережаете на 2 ч")

        // Ровно по линии: вчера вечером 30 %, сегодня до 40 % — «по плану».
        #expect(Self.plan(deadline, at: 0.32, dayStart: 0.3, now: Self.day(15)).status == .onTrack)
    }

    @Test("Только по будням: в субботу план — отдых, дни чтения — только будни")
    func weekdaysOnly() {
        // 12-е — понедельник, 23-е — пятница: 10 будней.
        let deadline = Self.deadline(until: 23, setOn: 12, weekdays: ReadingDeadline.weekdaysOnly)
        #expect(ReadingDeadline.readingDays(from: Self.day(12), through: Self.day(23),
                                            weekdays: ReadingDeadline.weekdaysOnly, calendar: Self.calendar) == 10)
        let monday = Self.plan(deadline, at: 0, now: Self.day(12))
        #expect(abs(monday.todayQuota - 0.1) < 1e-9)
        // Суббота, 17-е: прочитано 50 % — как раз по плану; сегодня не читаем.
        let saturday = Self.plan(deadline, at: 0.5, dayStart: 0.5, now: Self.day(17))
        #expect(!saturday.todayIsReadingDay)
        #expect(saturday.todayQuota == 0)
        #expect(saturday.isTodayDone)
        #expect(saturday.readingDaysLeft == 5)
        #expect(abs(saturday.dailyQuota - 0.1) < 1e-9)
        #expect(saturday.status == .onTrack)
        #expect(saturday.todayText == "Сегодня — без чтения по плану")
    }

    @Test("Срок в выходной при чтении по будням: в последний день — догнать сегодня")
    func deadlineOnDayOff() {
        let deadline = Self.deadline(until: 18, setOn: 12, weekdays: ReadingDeadline.weekdaysOnly)
        let sunday = Self.plan(deadline, at: 0.9, dayStart: 0.9, now: Self.day(18))
        #expect(sunday.todayIsReadingDay)
        #expect(sunday.readingDaysLeft == 1)
        #expect(abs(sunday.todayQuota - 0.1) < 1e-9)
    }

    @Test("Срок прошёл и книга дочитана — план не считается")
    func overdueAndFinished() {
        let deadline = Self.deadline(until: 14, setOn: 12)
        let late = Self.plan(deadline, at: 0.7, now: Self.day(15))
        #expect(late.status == .overdue)
        #expect(!late.isActive)
        #expect(late.summary.hasPrefix("Срок"))
        // В последний день срок ещё не прошёл.
        #expect(Self.plan(deadline, at: 0.7, now: Self.day(14, hour: 23)).isActive)
        let finished = Self.plan(deadline, at: 1, now: Self.day(13), finished: true)
        #expect(finished.status == .finished)
    }

    @Test("Без темпа — план в процентах книги")
    func percentPlan() {
        let deadline = Self.deadline(until: 21, setOn: 12)
        let plan = Self.plan(deadline, at: 0.2, now: Self.day(12), secondsPerBook: nil)
        #expect(plan.dailyText == "≈8 % в день")
        #expect(plan.seconds(0.1) == nil)
    }

    @Test("Начало дня: отметка открытия и первая сегодняшняя сессия, что раньше по книге")
    func dayStart() {
        var deadline = Self.deadline(until: 21, setOn: 10)
        let book = UUID()
        let sessions = [
            ReadingSession(bookID: book, startedAt: Self.day(11, hour: 22), startProgression: 0.1, endProgression: 0.2),
            ReadingSession(bookID: book, startedAt: Self.day(12, hour: 8), startProgression: 0.2, endProgression: 0.25),
            ReadingSession(bookID: book, startedAt: Self.day(12, hour: 19), startProgression: 0.25, endProgression: 0.3),
        ]
        #expect(DeadlinePlan.dayStart(deadline: deadline, progression: 0.3, sessions: sessions,
                                      now: Self.day(12, hour: 20), calendar: Self.calendar) == 0.2)
        // Утром читали на другом устройстве: отметка оттуда (после синхронизации) — раньше по книге.
        deadline.dayStart = .init(day: "2026-10-12", progression: 0.15)
        #expect(DeadlinePlan.dayStart(deadline: deadline, progression: 0.3, sessions: sessions,
                                      now: Self.day(12, hour: 20), calendar: Self.calendar) == 0.15)
        // Вчерашняя отметка и без сессий сегодня — где сейчас.
        #expect(DeadlinePlan.dayStart(deadline: deadline, progression: 0.3, sessions: [],
                                      now: Self.day(13, hour: 9), calendar: Self.calendar) == 0.3)
        #expect(ReadingDeadline.mergedDayStart([
            .init(day: "2026-10-12", progression: 0.3), .init(day: "2026-10-12", progression: 0.2),
            .init(day: "2026-10-11", progression: 0.1), nil,
        ]) == .init(day: "2026-10-12", progression: 0.2))
    }

    @Test("Темп: аудио — длительность, знаки — на свой темп, без него — около тысячи знаков в минуту")
    func pace() {
        var audio = BookRecord(title: "А", authors: [], format: .audio, fileName: "a.m4b", fileSize: 1, contentHash: "a", hasCover: false)
        audio.audioDuration = 7200
        #expect(DeadlinePlan.secondsPerBook(audio, characters: nil, sessions: []) == 7200)

        let book = BookRecord(title: "Б", authors: [], format: .epub, fileName: "b.epub", fileSize: 500_000, contentHash: "b", hasCover: false)
        #expect(DeadlinePlan.secondsPerBook(book, characters: 170_000, sessions: []) == 10_000)
        // Своя сессия: 20 страниц, 10 минут, 12 000 знаков — 20 знаков в секунду.
        let session = ReadingSession(bookID: book.id, startedAt: Self.day(12), activeSeconds: 600, pagesForward: 20,
                                     charactersRead: 12_000, startProgression: 0, endProgression: 0.1)
        #expect(DeadlinePlan.secondsPerBook(book, characters: 200_000, sessions: [session]) == 10_000)

        let comic = BookRecord(title: "В", authors: [], format: .cbz, fileName: "c.cbz", fileSize: 9_000_000, contentHash: "c", hasCover: false)
        #expect(DeadlinePlan.secondsPerBook(comic, characters: nil, sessions: []) == nil)
    }

    @Test("Конец книги: успели раньше, точно в срок, позже")
    func finishLine() {
        let deadline = Self.deadline(until: 21, setOn: 12)
        #expect(DeadlinePlan.finishLine(deadline, finishedAt: Self.day(18), calendar: Self.calendar)
                == "Успели за 7 дн. — на 3 дн. раньше срока")
        #expect(DeadlinePlan.finishLine(deadline, finishedAt: Self.day(21), calendar: Self.calendar)
                == "Успели за 10 дн. — точно в срок")
        #expect(DeadlinePlan.finishLine(deadline, finishedAt: Self.day(23), calendar: Self.calendar)
                == "Дочитали за 12 дн. — на 2 дн. позже срока")
    }

    static func record(_ title: String, deadline: ReadingDeadline?) -> BookRecord {
        var book = BookRecord(title: title, authors: [], format: .epub, fileName: "x.epub", fileSize: 1, contentHash: title, hasCover: false)
        book.deadline = deadline
        return book
    }

    @Test("Сегодня по всем книгам и напоминания на неделю")
    func todayAndReminders() {
        let short = Self.record("Короткая", deadline: Self.deadline(until: 14, setOn: 12))
        let long = Self.record("Длинная", deadline: Self.deadline(until: 21, setOn: 12, weekdays: ReadingDeadline.weekdaysOnly))
        let late = Self.record("Просроченная", deadline: Self.deadline(until: 10, setOn: 5))
        let now = Self.day(12, hour: 18)
        let today = DeadlineToday([
            .init(book: late, plan: Self.plan(late.deadline!, at: 0.5, now: now)),
            .init(book: long, plan: Self.plan(long.deadline!, at: 0, now: now)),
            .init(book: short, plan: Self.plan(short.deadline!, at: 0, now: now)),
        ])
        #expect(today.items.map(\.book.title) == ["Короткая", "Длинная", "Просроченная"])
        #expect(today.pending.count == 2)
        // Короткая: треть книги — 3 ч 20 мин; длинная: восьмая часть (8 будней) — 1 ч 15 мин.
        #expect(abs((today.secondsLeft ?? 0) - 16_500) < 0.001)
        #expect(today.headline == "К сроку: сегодня ещё 4 ч 35 мин · книг: 2")

        let notices = DeadlineReminderPlan.notices(today, minutes: 20 * 60, now: now, calendar: Self.calendar)
        // Сегодня, 13-е, 14-е (обе), 15-е и 16-е (длинная, будни), 17-е и 18-е — выходные.
        #expect(notices.map(\.day) == ["2026-10-12", "2026-10-13", "2026-10-14", "2026-10-15", "2026-10-16"])
        #expect(notices[0].bookID == short.id)
        #expect(notices[0].body == "Сегодня ещё 4 ч 35 мин: «Короткая», «Длинная».")
        // Дата — в формате системы, проверяем остальное.
        #expect(notices[3].body.hasPrefix("«Длинная»: по плану ≈1 ч 15 мин в день — до "))
        #expect(notices.allSatisfy { Self.calendar.component(.hour, from: $0.fireDate) == 20 })

        // Время напоминания прошло — сегодняшнего нет; сегодняшнее сделано — тоже нет.
        #expect(DeadlineReminderPlan.notices(today, minutes: 9 * 60, now: now, calendar: Self.calendar).first?.day == "2026-10-13")
        let done = DeadlineToday([.init(book: short, plan: Self.plan(short.deadline!, at: 0.4, dayStart: 0, now: now))])
        #expect(done.headline == "К сроку: на сегодня всё")
        #expect(DeadlineReminderPlan.notices(done, minutes: 20 * 60, now: now, calendar: Self.calendar).first?.day == "2026-10-13")
    }

    @Test("Умная полка «С дедлайном»: срок есть, книга не дочитана")
    func smartShelf() {
        let with = Self.record("А", deadline: Self.deadline(until: 21, setOn: 12))
        var finished = with
        finished.finishedAt = Self.day(13)
        let without = Self.record("Б", deadline: nil)
        let shelf = SmartCollection(name: "С дедлайном", rules: [.hasDeadline])
        #expect(shelf.matches(with))
        #expect(!shelf.matches(finished))
        #expect(!shelf.matches(without))
        #expect(SmartCollection.Rule.hasDeadline.condition.defaultRule == .hasDeadline)
        // Условие переживает круг кодирования.
        let data = try! JSONEncoder().encode(shelf)
        #expect(try! JSONDecoder().decode(SmartCollection.self, from: data).rules == [.hasDeadline])
    }

    @Test("Виджет: кольцо плана на сегодня, назавтра — прогресс книги")
    func widget() throws {
        let deadline = Self.deadline(until: 21, setOn: 12, from: 0.2)
        let now = Self.day(12, hour: 18)
        let plan = Self.plan(deadline, at: 0.24, dayStart: 0.2, now: now)
        var book = WidgetSnapshot.Book(id: UUID(), title: "Книга", author: "", progression: 0.24, coverFile: nil)
        book.deadline = WidgetSnapshot.Book.Deadline(plan, now: now, calendar: Self.calendar)
        let glance = ReadingGlance(book: book, todaySeconds: 0, goalMinutes: 20, now: now, calendar: Self.calendar)
        #expect(glance.effective(.deadline) == .deadline)
        #expect(abs(glance.fraction(.deadline) - 0.5) < 1e-9)
        #expect(glance.ringValue(.deadline) == "24")
        #expect(glance.detail(.deadline) == "К сроку: 24 из 48 мин")
        #expect(glance.inline(.deadline) == "К сроку: 24/48 мин")

        let tomorrow = ReadingGlance(book: book, todaySeconds: 0, goalMinutes: 20, now: Self.day(13, hour: 0), calendar: Self.calendar)
        #expect(tomorrow.effective(.deadline) == .book)
        // Без книги — цель.
        #expect(ReadingGlance(book: nil, todaySeconds: 0, goalMinutes: 20).effective(.deadline) == .goal)

        // Просроченный срок в снимок не идёт; старый снимок без поля читается.
        #expect(WidgetSnapshot.Book.Deadline(Self.plan(deadline, at: 0.5, now: Self.day(22))) == nil)
        let json = #"{"id":"\#(UUID().uuidString)","title":"Т","author":"","progression":0.1}"#
        #expect(try JSONDecoder().decode(WidgetSnapshot.Book.self, from: Data(json.utf8)).deadline == nil)
    }

    @Test("Хранилище: поставить, отметка начала дня при открытии, «прочитано» снимает срок")
    func store() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("deadline-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LibraryStore(root: root)
        guard case .imported(let book) = try await store.importBook(from: CorpusTests.directory.appendingPathComponent("fb2-utf8.fb2")) else {
            Issue.record("книга не добавилась"); return
        }
        let first = ReadingDeadline(date: Date().addingTimeInterval(14 * 86400), startProgression: 0)
        await store.setDeadline(bookID: book.id, first)
        #expect(await store.book(id: book.id)?.deadline?.day == first.day)
        #expect(await store.book(id: book.id)?.deadlineUpdatedAt != nil)

        // Правка срока: «за N дней» — с первого раза.
        var later = ReadingDeadline(date: Date().addingTimeInterval(20 * 86400), setAt: Date().addingTimeInterval(60), startProgression: 0)
        later.createdAt = Date().addingTimeInterval(60)
        await store.setDeadline(bookID: book.id, later)
        #expect(await store.book(id: book.id)?.deadline?.createdAt == first.createdAt)

        await store.markOpened(bookID: book.id)
        #expect(await store.book(id: book.id)?.deadline?.dayStart?.day == QuoteDigest.dayKey(Date()))
        let today = await store.deadlineToday()
        #expect(today.items.count == 1)
        #expect(today.items.first?.plan.isActive == true)

        await store.setFinished(bookID: book.id, rating: nil, review: nil)
        #expect(await store.book(id: book.id)?.deadline == nil)
        // Перечитали с диска — срок снят и там.
        #expect(await LibraryStore(root: root).book(id: book.id)?.deadline == nil)
    }

    @Test("Синхронизация: срок переезжает, снятый — тоже, свежая правка побеждает")
    func sync() async throws {
        let pair = try await SyncTests.Pair.make()
        defer { try? FileManager.default.removeItem(at: pair.root) }
        let deadline = ReadingDeadline(date: Date().addingTimeInterval(10 * 86400), weekdays: ReadingDeadline.weekdaysOnly,
                                       startProgression: 0)
        await pair.phone.setDeadline(bookID: pair.phoneBook.id, deadline)
        _ = await pair.phoneEngine.syncAll()
        _ = await pair.macEngine.syncAll()
        let onMac = await pair.mac.book(id: pair.macBook.id)?.deadline
        #expect(onMac?.day == deadline.day)
        #expect(onMac?.weekdays == ReadingDeadline.weekdaysOnly)

        // Сняли на Mac позже — на iPhone срок уходит и не возвращается его старой копией.
        await pair.mac.setDeadline(bookID: pair.macBook.id, nil, at: Date().addingTimeInterval(5))
        _ = await pair.macEngine.syncAll()
        _ = await pair.phoneEngine.syncAll()
        #expect(await pair.phone.book(id: pair.phoneBook.id)?.deadline == nil)
        _ = await pair.macEngine.syncAll()
        #expect(await pair.mac.book(id: pair.macBook.id)?.deadline == nil)

        // Слияние без хранилищ: свежая правка, начало дня — меньшее за тот же день.
        var a = deadline
        a.dayStart = .init(day: "2026-10-12", progression: 0.3)
        var b = deadline
        b.dayStart = .init(day: "2026-10-12", progression: 0.2)
        let state = BookSyncState(bookHash: "h", title: "", deviceID: "x", deviceName: "", progress: nil,
                                  annotations: BookAnnotations(), deadline: SyncedDeadline(deadline: b, updatedAt: Self.day(1)))
        let merged = SyncMerge.deadline(local: SyncedDeadline(deadline: a, updatedAt: Self.day(2)), remote: [state])
        #expect(merged?.updatedAt == Self.day(2))
        #expect(merged?.deadline?.dayStart?.progression == 0.2)
    }
}
