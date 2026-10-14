import Foundation
import MBookDomain
import Testing
@testable import MBookLibrary

@Suite("Книга в реальном времени")
struct RealTimeBookTests {
    static func date(_ line: String) -> StoryDate? { StoryDateParser.date(in: line) }
    static func day(_ year: Int, _ month: Int, _ day: Int) -> DayStamp { DayStamp(year: year, month: month, day: day) }

    // MARK: - Даты

    @Test("Даты из «Дракулы», «Франкенштейна» и английских писем")
    func englishDates() {
        #expect(Self.date("_3 May. Bistritz._--Left Munich at 8:35 P. M., on 1st May, arriving at Vienna")
            == StoryDate(month: 5, day: 3))
        #expect(Self.date("Bistritz, 3 May.") == StoryDate(month: 5, day: 3))
        #expect(Self.date("_9 May._") == StoryDate(month: 5, day: 9))
        #expect(Self.date("25 April.--Ebb tide in appetite to-day.") == StoryDate(month: 4, day: 25))
        #expect(Self.date("_Later: the Morning of 16 May._") == StoryDate(month: 5, day: 16))
        #expect(Self.date("St. Petersburgh, Dec. 11th, 17—.") == StoryDate(month: 12, day: 11))
        #expect(Self.date("July 7th, 17—.") == StoryDate(month: 7, day: 7))
        #expect(Self.date("September 2d.") == StoryDate(month: 9, day: 2))
        #expect(Self.date("May 3rd") == StoryDate(month: 5, day: 3))
        #expect(Self.date("March 5") == StoryDate(month: 3, day: 5))
        #expect(Self.date("the 3rd of May, 1893") == StoryDate(month: 5, day: 3))
        #expect(Self.date("Wednesday, 21 June") == StoryDate(month: 6, day: 21))
        #expect(Self.date("Twenty-first of June") == StoryDate(month: 6, day: 21))
        #expect(Self.date("May the third") == StoryDate(month: 5, day: 3))
        #expect(Self.date("Sept. 30.") == StoryDate(month: 9, day: 30))
    }

    @Test("Даты из «Бедных людей», «Записок сумасшедшего» и отчётов")
    func russianDates() {
        #expect(Self.date("Апреля 8.") == StoryDate(month: 4, day: 8))
        #expect(Self.date("Октября 3.") == StoryDate(month: 10, day: 3))
        #expect(Self.date("Декабря 8.") == StoryDate(month: 12, day: 8))
        #expect(Self.date("3 мая") == StoryDate(month: 5, day: 3))
        #expect(Self.date("Отчёт 5 — 7 марта") == StoryDate(month: 3, day: 7))
        #expect(Self.date("Отчет № 1. 3 марта") == StoryDate(month: 3, day: 3))
        #expect(Self.date("Петербург, 12 сент.") == StoryDate(month: 9, day: 12))
        #expect(Self.date("Третьего мая") == StoryDate(month: 5, day: 3))
        #expect(Self.date("Двадцать первое июня. Утро.") == StoryDate(month: 6, day: 21))
        #expect(Self.date("III мая") == StoryDate(month: 5, day: 3))
        #expect(Self.date("5-го июля, вечером") == StoryDate(month: 7, day: 5))
        #expect(Self.date("Среда, 1 января") == StoryDate(month: 1, day: 1))
        #expect(Self.date("29 февраля") == StoryDate(month: 2, day: 29))
    }

    @Test("Не даты: выдуманные числа Поприщина, середина фразы, «may» и невозможные дни")
    func notDates() {
        #expect(Self.date("Год 2000 апреля 43 числа.") == nil)
        #expect(Self.date("Мартобря 86 числа. Между днем и ночью.") == nil)
        #expect(Self.date("Никакого числа. День был без числа.") == nil)
        #expect(Self.date("Чи 34 сло Мц гдао. Февраль 349.") == nil)
        #expect(Self.date("Числа не помню. Месяца тоже не было.") == nil)
        #expect(Self.date("Мадрид. Февруарий тридцатый.") == nil)
        #expect(Self.date("Left Munich at 8:35 P. M., on 1st May, arriving at Vienna early") == nil)
        #expect(Self.date("May I come in?") == nil)
        #expect(Self.date("you may 3 times") == nil)
        #expect(Self.date("31 апреля") == nil)
        #expect(Self.date("30 февраля") == nil)
        #expect(Self.date("Мы приехали в город, где 3 мая был праздник") == nil)
        #expect(Self.date("CHAPTER I") == nil)
        #expect(Self.date("") == nil)
    }

    @Test("Разбор даты: слова перед ней и что после")
    func matchParts() throws {
        let report = try #require(StoryDateParser.match("Отчёт 5 — 7 марта"))
        #expect(report.prefix == "Отчёт 5")
        let entry = try #require(StoryDateParser.match("_3 May. Bistritz._--Left Munich at 8:35"))
        #expect(entry.prefix.isEmpty)
        #expect(entry.rest.hasPrefix("Bistritz"))
        let letter = try #require(StoryDateParser.match("St. Petersburgh, Dec. 11th, 17—."))
        #expect(letter.rest.isEmpty)
    }

    // MARK: - Фрагменты

    /// «Дракула» в миниатюре: титул, глава с дневником, письма и вставка без даты.
    static let dracula = [
        "DRACULA\nby Bram Stoker",
        """
        CHAPTER I
        JONATHAN HARKER'S JOURNAL
        (_Kept in shorthand._)
        _3 May. Bistritz._--Left Munich at 8:35 P. M., on 1st May, arriving at Vienna early next morning.
        We left in pretty good time.
        _4 May._--I found that my landlord had got a letter from the Count.
        """,
        """
        CHAPTER V
        _Letter from Miss Mina Murray to Miss Lucy Westenra._
        _9 May._
        My dearest Lucy,-- Forgive my long delay in writing.
        _Letter, Lucy Westenra to Mina Murray._
        _17, Chatham Street, Wednesday._
        My dearest Mina,-- I must say you tax me very unfairly.
        """,
    ]

    @Test("Фрагменты по датам: заголовок письма — подпись и начало, письмо без даты — с предыдущим")
    func segmentation() {
        let fragments = RealTimeSegmenter.datedFragments(Self.dracula)
        #expect(fragments.map(\.date) == [StoryDate(month: 5, day: 3), StoryDate(month: 5, day: 4), StoryDate(month: 5, day: 9)])
        // Дневник: заголовок «JONATHAN HARKER'S JOURNAL» над датой — подпись и начало фрагмента.
        #expect(fragments[0].label == "JONATHAN HARKER'S JOURNAL")
        let chapter1 = Self.dracula[1] as NSString
        #expect(fragments[0].spineIndex == 1)
        #expect(fragments[0].offset == chapter1.range(of: "JONATHAN").location)
        // Запись без заголовка — подпись из текста после даты.
        #expect(fragments[1].label.hasPrefix("I found that my landlord"))
        #expect(fragments[1].label.count <= 61)
        // Письмо: заголовок над датой; второе письмо без даты осталось в нём.
        #expect(fragments[2].label == "Letter from Miss Mina Murray to Miss Lucy Westenra")
        #expect(fragments[2].offset == (Self.dracula[2] as NSString).range(of: "_Letter from").location)
        // Длины — до следующего фрагмента, через границу файла; последний — до конца книги.
        let total = Self.dracula.reduce(0) { $0 + $1.utf16.count }
        let start0 = Self.dracula[0].utf16.count + fragments[0].offset
        #expect(fragments.reduce(0) { $0 + $1.characters } == total - start0)
    }

    @Test("Дата отдельной строкой — подпись из первых слов письма")
    func poorFolk() {
        let text = "Апреля 8.\nБесценная моя Варвара Алексеевна!\nВчера я был счастлив.\n\nАпреля 8.\nМилостивый государь, Макар Алексеевич!"
        let fragments = RealTimeSegmenter.datedFragments([text])
        #expect(fragments.count == 2)
        #expect(fragments[0].label == "Бесценная моя Варвара Алексеевна!")
        #expect(fragments[1].label == "Милостивый государь, Макар Алексеевич!")
        #expect(fragments[1].offset == (text as NSString).range(of: "Апреля 8.", options: .backwards).location)
    }

    @Test("Вердикт: письма — по датам; мало дат или один огромный кусок — по главе в день")
    func verdict() {
        // Дневник на десять записей — хватает.
        let diary = (1...10).map { "\($0) мая.\n" + String(repeating: "Текст записи. ", count: 40) }.joined(separator: "\n")
        let ok = RealTimeSegmenter.analyze([diary])
        #expect(ok.verdict == .dated)
        #expect(ok.suggestsDates)
        #expect(ok.distinctDates == 10)

        // «Франкенштейн»: пять писем, а между ними — весь рассказ без дат.
        let story = String(repeating: "Рассказ без дат. ", count: 2000)
        let letters = ["11 декабря.\nПисьмо.", "28 марта.\nПисьмо.", "7 июля.\nПисьмо.", "5 августа.\nПисьмо.\n" + story,
                       "13 августа.\nКонец.", "2 сентября.\nКонец."]
        let uneven = RealTimeSegmenter.analyze(letters, titles: [0: "Письмо 1", 3: "Глава 1", 5: "Глава 2"])
        guard case .uneven(let percent) = uneven.verdict else {
            Issue.record("ожидался неровный разбор, а не \(uneven.verdict)")
            return
        }
        #expect(percent > 50)
        #expect(uneven.canUseDates)
        #expect(uneven.message.contains("\(percent) %"))

        // Обычный роман: одна дата в начале главы.
        let novel = RealTimeSegmenter.analyze(["Одиннадцатого марта случилось необыкновенно странное происшествие.", story])
        #expect(novel.verdict == .fewDates(1))
        #expect(!novel.canUseDates)
        #expect(RealTimeSegmenter.analyze([story]).verdict == .fewDates(0))
    }

    @Test("По главе в день: главы по оглавлению, титул приклеен к первой")
    func chapters() {
        let long = String(repeating: "Глава. ", count: 100)
        let book = ["Обложка", long, long, "продолжение главы 2 " + long, long]
        let fragments = RealTimeSegmenter.chapterFragments(book, titles: [0: "Обложка", 1: "Глава 1", 2: "Глава 2", 4: "Глава 3"])
        #expect(fragments.map(\.spineIndex) == [0, 2, 4])
        #expect(fragments.map(\.label) == ["Глава 1", "Глава 2", "Глава 3"])
        #expect(fragments.allSatisfy { $0.date == nil })
        #expect(fragments[1].characters == long.utf16.count * 2 + "продолжение главы 2 ".utf16.count)
        // Без оглавления — каждый файл с текстом.
        #expect(RealTimeSegmenter.chapterFragments(["", long, long]).map(\.spineIndex) == [1, 2])
    }

    // MARK: - Расписание

    static func fragments(_ dates: [(Int, Int)]) -> [RealTimeFragment] {
        dates.enumerated().map { index, date in
            RealTimeFragment(spineIndex: index, offset: 0, date: StoryDate(month: date.0, day: date.1),
                             label: "Фрагмент \(index + 1)", characters: 1700)
        }
    }

    @Test("День: счёт дней, високосный год, 29 февраля в невисокосный")
    func dayStamp() {
        let day = Self.day(2027, 5, 3)
        #expect(day.key == "2027-05-03")
        #expect(day.adding(29).key == "2027-06-01")
        #expect(Self.day(2026, 12, 31).adding(1).key == "2027-01-01")
        #expect(Self.day(2028, 2, 29).key == "2028-02-29")
        #expect(Self.day(2027, 2, 29).key == "2027-02-28")
        #expect(Self.day(1970, 1, 1).ordinal == 0)
        #expect(Self.day(2026, 10, 11).days(to: Self.day(2027, 5, 3)) == 204)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Vladivostok")!
        let date = calendar.date(from: DateComponents(year: 2026, month: 10, day: 11, hour: 23, minute: 30))!
        #expect(DayStamp(date, calendar: calendar).key == "2026-10-11")
    }

    @Test("Годы по порядку книги: Новый год вперёд, письмо, написанное раньше, — в тот же день")
    func storyYears() {
        let dates = [StoryDate(month: 12, day: 28), StoryDate(month: 1, day: 2), StoryDate(month: 12, day: 30),
                     StoryDate(month: 1, day: 5)]
        let days = RealTimeSchedule.storyDays(dates, firstYear: 2026)
        // 28.12 → 2.01 следующего года; 30.12 — раньше: приходит вместе с 2.01; потом 5.01.
        #expect(days.map(\.key) == ["2026-12-28", "2027-01-02", "2027-01-02", "2027-01-05"])

        let skip = RealTimeSchedule.storyDays([StoryDate(month: 5, day: 3), StoryDate(month: 5, day: 1),
                                               StoryDate(month: 5, day: 4)], firstYear: 2027)
        #expect(skip.map(\.key) == ["2027-05-03", "2027-05-03", "2027-05-04"])
        // Даты не убывают — порядок книги сохранён, без сортировки.
        #expect(skip == skip.sorted())
        // Большой шаг «назад» — это вперёд: 9 мая → 31 декабря того же года; 20 мая → 1 марта — следующего.
        let jump = RealTimeSchedule.storyDays([StoryDate(month: 5, day: 9), StoryDate(month: 12, day: 31),
                                               StoryDate(month: 3, day: 1)], firstYear: 2027)
        #expect(jump.map(\.key) == ["2027-05-09", "2027-12-31", "2028-03-01"])
    }

    @Test("По календарю книги: ждать настоящего 3 мая; книга уже идёт — можно присоединиться")
    func calendarModes() {
        let fragments = Self.fragments([(5, 3), (5, 4), (5, 9), (11, 6)])
        // 11 октября: 3 мая этого года прошло — ждём следующего.
        let october = Self.day(2026, 10, 11)
        let wait = RealTimeSchedule.deliveries(fragments, mode: .calendar, start: october)
        #expect(wait.map(\.key) == ["2027-05-03", "2027-05-04", "2027-05-09", "2027-11-06"])
        // Книга идёт (последняя дата — 6 ноября): прошедшие открыты сегодня, дальше — по календарю.
        #expect(RealTimeSchedule.canCatchUp(fragments, start: october))
        let join = RealTimeSchedule.deliveries(fragments, mode: .catchUp, start: october)
        #expect(join.map(\.key) == ["2026-10-11", "2026-10-11", "2026-10-11", "2026-11-06"])
        // В марте книга ещё не началась — присоединиться не к чему, ждём 3 мая этого года.
        let march = Self.day(2027, 3, 1)
        #expect(!RealTimeSchedule.canCatchUp(fragments, start: march))
        #expect(RealTimeSchedule.deliveries(fragments, mode: .calendar, start: march).first?.key == "2027-05-03")
        // Сегодня 3 мая — первый фрагмент сегодня.
        #expect(RealTimeSchedule.deliveries(fragments, mode: .calendar, start: Self.day(2027, 5, 3)).first?.key == "2027-05-03")
    }

    @Test("Начать сегодня: первая дата — сегодня, промежутки как в книге")
    func startToday() {
        let fragments = Self.fragments([(5, 3), (5, 4), (5, 9), (12, 31), (1, 2)])
        let days = RealTimeSchedule.deliveries(fragments, mode: .today, start: Self.day(2026, 10, 11))
        #expect(days.map(\.key) == ["2026-10-11", "2026-10-12", "2026-10-17", "2027-06-10", "2027-06-12"])
        // По главе в день — подряд.
        let chapters = RealTimeSchedule.deliveries(fragments, mode: .chapters, start: Self.day(2026, 12, 30))
        #expect(chapters.map(\.key) == ["2026-12-30", "2026-12-31", "2027-01-01", "2027-01-02", "2027-01-03"])
    }

    @Test("Закрытое будущее, «не ждать» и предпросмотр")
    func locks() throws {
        let fragments = Self.fragments([(5, 3), (5, 3), (5, 4), (5, 9)])
        var edition = RealTimeEdition(mode: .today, start: Self.day(2026, 10, 11), fragments: fragments,
                                      spineCharacters: [1700, 1700, 1700, 1700])
        let today = Self.day(2026, 10, 11)
        #expect(edition.firstLocked(today: today) == 2)
        #expect(edition.lock(spineIndex: 1, offset: 900, today: today) == nil)
        let lock = try #require(edition.lock(spineIndex: 3, offset: 10, today: today))
        #expect(lock.index == 3)
        #expect(lock.day.key == "2026-10-17")
        #expect(edition.delivered(on: today) == [0, 1])

        let preview = try #require(edition.preview(today: today))
        #expect(preview.fragments == 4)
        #expect(preview.days == 3)
        #expect(preview.openToday == 2)
        #expect(preview.nextIndex == 2)
        #expect(preview.nextDay?.key == "2026-10-12")
        #expect(preview.last.key == "2026-10-17")

        // «Не ждать» — следующий открыт, граница сдвинулась.
        edition.openEarly(through: 2)
        #expect(edition.firstLocked(today: today) == 3)
        #expect(edition.lock(spineIndex: 2, offset: 0, today: today) == nil)
        // Наступил день — открыто всё.
        #expect(edition.firstLocked(today: Self.day(2026, 10, 17)) == nil)
        edition.openEarly(through: 99)
        #expect(edition.isFinished)

        // По календарю до 3 мая закрыт и первый фрагмент, а то, что до него (титул), — нет.
        let waiting = RealTimeEdition(mode: .calendar, start: today, fragments: fragments, spineCharacters: [])
        #expect(waiting.firstLocked(today: today) == 0)
        #expect(waiting.lock(spineIndex: 0, offset: 0, today: today)?.day.key == "2027-05-03")
    }

    // MARK: - Уведомления

    static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Moscow")!
        return calendar
    }()

    @Test("Уведомления: одно на день книги, прошедшее и открытое досрочно — не ставятся")
    func notices() throws {
        let fragments = Self.fragments([(5, 3), (5, 3), (5, 4), (5, 9)])
        var edition = RealTimeEdition(mode: .today, start: Self.day(2026, 10, 11), fragments: fragments, spineCharacters: [])
        let book = RealTimeNotices.Book(id: UUID(), title: "Дракула", edition: edition)
        // 11 октября, 7:00; доставка в 8:00; темп 1700 знаков за 100 с → фрагмент — 2 мин.
        let now = Self.calendar.date(from: DateComponents(year: 2026, month: 10, day: 11, hour: 7))!
        let plan = RealTimeNotices.plan([book], minutes: 8 * 60, now: now, calendar: Self.calendar, charactersPerSecond: 17)
        #expect(plan.map(\.day.key) == ["2026-10-11", "2026-10-12", "2026-10-17"])
        #expect(plan[0].title == "Сегодня в «Дракула»")
        #expect(plan[0].body == "Фрагмент 1 и ещё 1 · 3 мин")
        #expect(plan[1].body == "Фрагмент 3 · 2 мин")
        #expect(plan[1].locator.spineIndex == 2)
        #expect(Self.calendar.dateComponents([.hour], from: plan[0].fireDate).hour == 8)

        // В 9:00 сегодняшнее уже прошло; «не ждать» для 12-го — его уведомление не нужно.
        edition.openEarly(through: 2)
        let later = Self.calendar.date(from: DateComponents(year: 2026, month: 10, day: 11, hour: 9))!
        let rest = RealTimeNotices.plan([RealTimeNotices.Book(id: book.id, title: "Дракула", edition: edition)],
                                        minutes: 8 * 60, now: later, calendar: Self.calendar, charactersPerSecond: 17)
        #expect(rest.map(\.day.key) == ["2026-10-17"])
    }

    @Test("Окно уведомлений: не больше лимита по всем книгам, ближайшие первыми, последнее просит открыть")
    func noticeWindow() {
        let daily = (0..<60).map { RealTimeFragment(spineIndex: $0, offset: 0, date: nil, label: "Глава \($0 + 1)", characters: 3400) }
        let start = Self.day(2026, 10, 12)
        // Идентификаторы заданы: при равном времени уведомления идут по идентификатору, и со
        // случайными UUID итог («23 у первой») выпадал бы через раз.
        let first = RealTimeNotices.Book(id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!, title: "Бедные люди",
                                         edition: RealTimeEdition(mode: .chapters, start: start, fragments: daily, spineCharacters: []))
        let second = RealTimeNotices.Book(id: UUID(uuidString: "00000000-0000-0000-0000-000000000002")!, title: "Дракула",
                                          edition: RealTimeEdition(mode: .chapters, start: start.adding(5), fragments: daily, spineCharacters: []))
        let now = Self.calendar.date(from: DateComponents(year: 2026, month: 10, day: 11, hour: 12))!
        let plan = RealTimeNotices.plan([first, second], minutes: 9 * 60, now: now, calendar: Self.calendar,
                                        charactersPerSecond: 17, limit: 40)
        #expect(plan.count == 40)
        #expect(plan == plan.sorted { $0.fireDate < $1.fireDate })
        // Пять дней только первая книга, дальше по две в день: 5 + 2 × 17 = 39, сороковое — 23-й день.
        #expect(plan.first?.day.key == "2026-10-12")
        #expect(plan.filter { $0.bookID == first.id }.count == 23)
        #expect(plan.last?.body.contains("откройте MBook") == true)
        #expect(plan.dropLast().allSatisfy { !$0.body.contains("откройте MBook") })

        // Через день окно сдвигается: снимаем только прошедшее, ставим только новое.
        let tomorrow = Self.calendar.date(byAdding: .day, value: 1, to: now)!
        let next = RealTimeNotices.plan([first, second], minutes: 9 * 60, now: tomorrow, calendar: Self.calendar,
                                        charactersPerSecond: 17, limit: 40)
        let diff = RealTimeNotices.diff(pending: plan.map(\.id) + ["deadline-2026-10-12"], wanted: next)
        // Снято: прошедшее 12 октября и прежнее последнее с подсказкой; поставлено: оно же без
        // подсказки и новое последнее.
        #expect(diff.remove.count == 2)
        #expect(diff.add.count == 2)
        #expect(!diff.remove.contains("deadline-2026-10-12"))
        #expect(Set(next.map(\.id)) == Set(plan.map(\.id)).subtracting(diff.remove).union(diff.add.map(\.id)))

        // Другое время доставки — другие идентификаторы: переставится всё.
        let moved = RealTimeNotices.plan([first], minutes: 10 * 60, now: now, calendar: Self.calendar, charactersPerSecond: 17, limit: 5)
        #expect(RealTimeNotices.diff(pending: plan.map(\.id), wanted: moved).add.count == 5)
    }

    @Test("Минуты чтения — по темпу, не меньше одной")
    func minutes() {
        #expect(RealTimeNotices.minutes(17 * 60 * 4, charactersPerSecond: 17) == 4)
        #expect(RealTimeNotices.minutes(10, charactersPerSecond: 17) == 1)
    }

    @Test("Хранилище: режим рядом с книгой, снять — удалить")
    func storage() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("realtime-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LibraryStore(root: root)
        let id = UUID()
        let edition = RealTimeEdition(mode: .today, start: Self.day(2026, 10, 11), fragments: Self.fragments([(5, 3), (5, 4)]),
                                      spineCharacters: [1700, 1700])
        await store.saveRealTimeEdition(edition, for: id)
        #expect(await store.realTimeEdition(for: id) == edition)
        await store.saveRealTimeEdition(nil, for: id)
        #expect(await store.realTimeEdition(for: id) == nil)
    }
}
