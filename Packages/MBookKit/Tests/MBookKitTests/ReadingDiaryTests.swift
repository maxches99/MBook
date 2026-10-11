import Foundation
import MBookDomain
import MBookSearch
import Testing
@testable import MBookLibrary
@testable import MBookSharedUI
@testable import MBookSync

@Suite("Экспорт статистики и дневник чтения")
struct ReadingDiaryTests {
    static let moscow = YearRecapTests.zone("Europe/Moscow")
    static let losAngeles = YearRecapTests.zone("America/Los_Angeles")

    static func date(_ month: Int, _ day: Int, hour: Int = 20, minute: Int = 0, year: Int = 2026,
                     in calendar: Calendar = moscow) -> Date {
        YearRecapTests.date(month, day, year: year, hour: hour, minute: minute, in: calendar)
    }

    // MARK: - CSV

    @Test("CSV по RFC 4180: кавычки, разделитель, переводы строк, CRLF")
    func csvEscaping() {
        #expect(CSVWriter.escape("просто") == "просто")
        #expect(CSVWriter.escape("a,b") == "\"a,b\"")
        #expect(CSVWriter.escape("a;b") == "a;b", "точка с запятой при запятой-разделителе — обычный символ")
        #expect(CSVWriter.escape("a;b", delimiter: ";") == "\"a;b\"")
        #expect(CSVWriter.escape("он сказал \"да\"") == "\"он сказал \"\"да\"\"\"")
        #expect(CSVWriter.escape("две\nстроки") == "\"две\nстроки\"")
        #expect(CSVWriter.escape("") == "")
        let text = CSVWriter.text(header: ["a", "b"], rows: [["1", "x,y"], ["", "\"q\""]])
        #expect(text == "a,b\r\n1,\"x,y\"\r\n,\"\"\"q\"\"\"\r\n")

        // Круг через разбор импорта: что записали, то и прочли.
        let rows = [["Толстой, Лев", "строка\nвторая", "кавычка \" внутри", ""], ["1", "2", "3", "4"]]
        for format in [CSVFormat.standard, .russianExcel] {
            let data = CSVWriter.data(header: ["A", "B", "C", "D"], rows: rows, format: format)
            let table = CSVTable(data: data, delimiter: format.delimiter)
            #expect(table.header == ["A", "B", "C", "D"])
            #expect(table.rows == rows)
        }
    }

    @Test("BOM и десятичная запятая для русского Excel")
    func excelOptions() {
        let plain = CSVWriter.data(header: ["a"], rows: [["б"]], format: .standard)
        #expect(Array(plain.prefix(3)) != [0xEF, 0xBB, 0xBF])
        let excel = CSVWriter.data(header: ["a"], rows: [["б"]], format: .russianExcel)
        #expect(Array(excel.prefix(3)) == [0xEF, 0xBB, 0xBF])
        #expect(StatsExport.number(12.5, .russianExcel) == "12,5")
        #expect(StatsExport.number(12.5, .standard) == "12.5")
        #expect(StatsExport.number(30, .russianExcel) == "30")
    }

    // MARK: - Дни

    @Test("Сессия через полночь — по куску двум дням; в другом поясе — другие дни")
    func midnight() {
        let book = UUID()
        let start = Self.date(10, 10, hour: 23, minute: 30)
        let session = ReadingSession(bookID: book, startedAt: start, endedAt: start.addingTimeInterval(3600),
                                     activeSeconds: 3000, charactersRead: 18000)
        let slices = ReadingDiary.slices(session, calendar: Self.moscow)
        #expect(slices.count == 2)
        #expect(slices.map { ReadingDiary.key(for: $0.day, calendar: Self.moscow) } == ["2026-10-10", "2026-10-11"])
        #expect(abs(slices[0].share - 0.5) < 1e-9)
        #expect(slices[0].end == slices[1].start)

        let byDay = ReadingDiary.secondsByDay([session], calendar: Self.moscow)
        #expect(byDay.values.sorted() == [1500, 1500])

        // В Лос-Анджелесе это 13:30–14:30 того же дня: один кусок.
        let pacific = ReadingDiary.slices(session, calendar: Self.losAngeles)
        #expect(pacific.count == 1)
        #expect(ReadingDiary.key(for: pacific[0].day, calendar: Self.losAngeles) == "2026-10-10")

        // Дни совпадают с итогами года (почасовая раскладка ADR-083).
        var hourly: [Date: Double] = [:]
        for piece in YearRecap.hourPieces(session, calendar: Self.moscow) {
            hourly[Self.moscow.startOfDay(for: piece.start), default: 0] += session.activeSeconds * piece.share
        }
        for (day, seconds) in byDay { #expect(abs((hourly[day] ?? 0) - seconds) < 1e-6) }

        // Список дня: кусок с полуночи, половина страниц.
        let day = ReadingDiary.day(Self.date(10, 11, hour: 12), sessions: [session], books: [], annotations: [:],
                                   calendar: Self.moscow)
        #expect(day.entries.count == 1)
        #expect(day.entries[0].start == Self.moscow.startOfDay(for: Self.date(10, 11)))
        #expect(abs(day.seconds - 1500) < 1e-6)
        #expect(abs(day.pages - 5) < 1e-6)
    }

    @Test("Переход на зимнее время: в дне 25 часов, кусок сессии считается честно")
    func daylightSaving() {
        // В Лос-Анджелесе 1 ноября 2026 — 25-часовой день.
        let start = Self.date(11, 1, hour: 0, in: Self.losAngeles)
        let session = ReadingSession(bookID: UUID(), startedAt: start, endedAt: start.addingTimeInterval(26 * 3600),
                                     activeSeconds: 2600)
        let slices = ReadingDiary.slices(session, calendar: Self.losAngeles)
        #expect(slices.map { ReadingDiary.key(for: $0.day, calendar: Self.losAngeles) } == ["2026-11-01", "2026-11-02"])
        #expect(abs(slices[0].share - 25.0 / 26) < 1e-9)
    }

    @Test("Месяц: уровни цвета, записи и настроение; цитаты дня")
    func month() {
        let book = ShelfTests.book("Книга", "Автор", added: 1)
        let sessions = [
            ReadingSession(bookID: book.id, startedAt: Self.date(10, 3), endedAt: Self.date(10, 3, hour: 21),
                           activeSeconds: 40 * 60),
            ReadingSession(bookID: book.id, startedAt: Self.date(10, 5), endedAt: Self.date(10, 5, minute: 10),
                           activeSeconds: 10 * 60),
        ]
        let notes = [DayNote(day: "2026-10-05", text: "Хорошо пошло", mood: "😊"), DayNote(day: "2026-10-07", text: "", mood: "😴")]
        let cells = ReadingDiary.month(year: 2026, month: 10, sessions: sessions, notes: notes, calendar: Self.moscow)
        #expect(cells.count == 31)
        #expect(cells[2].level == 3)
        #expect(cells[4].level == 1)
        #expect(cells[4].hasNote && cells[4].mood == "😊")
        #expect(!cells[6].hasNote && cells[6].mood == "😴")
        #expect(cells[0].level == 0)
        #expect(ReadingDiary.level(seconds: 3600) == 4)
        #expect(ReadingDiary.level(seconds: 20 * 60) == 2)

        let highlight = Highlight(spineIndex: 0, startOffset: 0, endOffset: 5, text: "Цитата", createdAt: Self.date(10, 3, hour: 22))
        let other = Highlight(spineIndex: 0, startOffset: 6, endOffset: 9, text: "Другая", createdAt: Self.date(10, 4, hour: 1))
        let day = ReadingDiary.day(Self.date(10, 3), sessions: sessions, books: [book],
                                   annotations: [book.id: BookAnnotations(highlights: [other, highlight])], calendar: Self.moscow)
        #expect(day.highlights.map(\.highlight.text) == ["Цитата"])
        #expect(day.entries.map(\.kind) == [.reading])
    }

    @Test("Вид сессии: аудио, по слову, вслух, обычное чтение")
    func sessionKind() {
        var session = ReadingSession(bookID: UUID(), startedAt: Date(), activeSeconds: 600)
        #expect(session.kind(isAudio: true) == .listening)
        #expect(session.kind(isAudio: false) == .reading)
        session.rapidSeconds = 400
        #expect(session.kind(isAudio: false) == .rsvp)
        session.rapidSeconds = 100
        session.aloudSeconds = 450
        #expect(session.kind(isAudio: false) == .readAloud)

        // Трекер помечает время чтения вслух.
        let now = Date(timeIntervalSince1970: 1_000_000)
        var tracker = ReadingTracker(bookID: UUID(), progression: 0, now: now)
        tracker.activity(at: now.addingTimeInterval(60))
        tracker.readingAloud(true, at: now.addingTimeInterval(60))
        tracker.pageTurned(forward: true, characters: 1000, progression: 0.1, at: now.addingTimeInterval(180))
        tracker.readingAloud(false, at: now.addingTimeInterval(200))
        #expect(tracker.session.activeSeconds == 200)
        #expect(tracker.session.aloudSeconds == 140)
        #expect(tracker.session.kind(isAudio: false) == .readAloud)
    }

    // MARK: - Экспорт

    static func sample() -> StatsExport.Input {
        var finished = ShelfTests.book("Война и мир", "Лев Толстой", progress: 1, added: 1)
        finished.finishedAt = date(10, 11, hour: 0, minute: 20)
        finished.rating = 5
        finished.review = "Длинно,\nно \"хорошо\""
        finished.isbn = "978-5-389-07435-4"
        var audio = ShelfTests.book("Слушаю", "Чтец", progress: 0.3, added: 2)
        audio.format = .audio
        let later = ShelfTests.book("Не начата", "Автор", added: 3)
        let night = ReadingSession(bookID: finished.id, startedAt: date(10, 10, hour: 23, minute: 30),
                                   endedAt: date(10, 11, hour: 0, minute: 30), activeSeconds: 3600,
                                   pagesForward: 20, charactersRead: 36000, startProgression: 0.9, endProgression: 1)
        let listen = ReadingSession(bookID: audio.id, startedAt: date(10, 11, hour: 9),
                                    endedAt: date(10, 11, hour: 9, minute: 30), activeSeconds: 1800)
        let lastYear = ReadingSession(bookID: finished.id, startedAt: date(12, 31, hour: 23, year: 2025),
                                      endedAt: date(1, 1, hour: 1), activeSeconds: 7200, charactersRead: 3600)
        let history = ReadingHistoryEntry(title: "Мастер и Маргарита", authors: ["Михаил Булгаков"],
                                          finishedAt: date(3, 1, hour: 12), rating: 4, source: "Goodreads")
        let wish = WishlistItem(title: "Хочу", authors: ["Кто-то"], addedAt: date(9, 1))
        let highlight = Highlight(spineIndex: 0, startOffset: 0, endOffset: 4, text: "Мир", createdAt: date(10, 11, hour: 0, minute: 10))
        return StatsExport.Input(
            books: [finished, audio, later], sessions: [night, listen, lastYear], history: [history], wishlist: [wish],
            annotations: [finished.id: BookAnnotations(highlights: [highlight])],
            notes: [DayNote(day: "2026-10-11", text: "Дочитал; \"ура\"", mood: "🤩"), DayNote(day: "2026-10-12", text: "Без чтения")],
            deviceName: "iPhone"
        )
    }

    @Test("JSON по схеме v1: поля, пояс, период, дни через полночь, дневник")
    func jsonSchema() throws {
        let input = Self.sample()
        let document = StatsExport.document(input, period: .month(year: 2026, month: 10), now: Self.date(10, 12),
                                            calendar: Self.moscow)
        let data = try StatsExport.json(document)
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object["schema"] as? String == "mbook.reading-stats")
        #expect(object["schemaVersion"] as? Int == 1)
        #expect(object["timeZone"] as? String == "Europe/Moscow")
        #expect(object["device"] as? String == "iPhone")
        let period = try #require(object["period"] as? [String: Any])
        #expect(period["kind"] as? String == "month")
        #expect(period["start"] as? String == "2026-10-01T00:00:00+03:00")
        #expect(period["end"] as? String == "2026-11-01T00:00:00+03:00")
        for key in ["exportedAt", "sessions", "days", "books", "diary"] { #expect(object[key] != nil, "\(key)") }

        let sessions = try #require(object["sessions"] as? [[String: Any]])
        #expect(sessions.count == 2, "прошлогодняя сессия — не в октябре")
        let first = sessions[0]
        #expect(Set(first.keys) == ["id", "start", "end", "bookID", "title", "authors", "format", "kind", "activeMinutes",
                                    "rsvpMinutes", "readAloudMinutes", "characters", "conventionalPages", "pagesTurned",
                                    "startPercent", "endPercent", "device"])
        #expect(first["start"] as? String == "2026-10-10T23:30:00+03:00")
        #expect(first["kind"] as? String == "reading")
        #expect(first["conventionalPages"] as? Double == 20)
        #expect(sessions[1]["kind"] as? String == "listening")

        // Дни: полчаса 10-го и полчаса 11-го, прослушивание 11-го — отдельно.
        #expect(document.days.map(\.date) == ["2026-10-10", "2026-10-11", "2026-10-12"])
        #expect(document.days[0].readingMinutes == 30)
        #expect(document.days[1].readingMinutes == 30)
        #expect(document.days[1].listeningMinutes == 30)
        #expect(document.days[1].highlights == 1)
        #expect(document.days[1].mood == "🤩")
        #expect(document.days[1].books == ["Война и мир", "Слушаю"])
        #expect(document.days[2].sessions == 0 && document.days[2].note == "Без чтения")
        #expect(document.diary.map(\.date) == ["2026-10-11", "2026-10-12"])

        // Книги: «Не начата» в октябре не читалась — её нет; история — не в октябре.
        #expect(document.books.map(\.title) == ["Война и мир", "Слушаю"])
        #expect(document.books[0].status == "finished")
        #expect(document.books[0].minutes == 60)
        #expect(document.books[0].firstReadAt == "2025-12-31T23:00:00+03:00")

        // Тот же момент в другом поясе — другие дни.
        let pacific = StatsExport.document(input, period: .all, calendar: Self.losAngeles)
        #expect(pacific.sessions[1].start == "2026-10-10T13:30:00-07:00")
        #expect(pacific.timeZone == "America/Los_Angeles")
        // За всё время — вся полка и история.
        #expect(pacific.books.count == 4)
        #expect(pacific.books.last?.source == "Goodreads")
    }

    @Test("CSV сессий, дней и книг: заголовки и экранирование отзывов")
    func csvFiles() {
        let document = StatsExport.document(Self.sample(), period: .all, calendar: Self.moscow)
        let books = CSVTable(data: StatsExport.booksCSV(document, format: .russianExcel), delimiter: ";")
        #expect(books.header.first == "book_id")
        let row = books.rows.first { books.value($0, "title") == "Война и мир" }!
        #expect(books.value(row, "review") == "Длинно,\nно \"хорошо\"")
        #expect(books.value(row, "rating") == "5")
        let days = CSVTable(data: StatsExport.daysCSV(document, format: .standard), delimiter: ",")
        #expect(days.header == ["date", "reading_minutes", "listening_minutes", "sessions", "books", "conventional_pages",
                                "highlights", "mood", "note"])
        #expect(days.rows.contains { $0.last == "Дочитал; \"ура\"" })
        let sessions = CSVTable(data: StatsExport.sessionsCSV(document, format: .standard), delimiter: ",")
        #expect(sessions.rows.count == 3)
        #expect(sessions.rows.allSatisfy { sessions.value($0, "device") == "iPhone" })
    }

    @Test("Своё начало и конец периода — дни включительно")
    func customPeriod() {
        let interval = StatsExportPeriod.custom(from: Self.date(10, 12, hour: 15), through: Self.date(10, 10, hour: 9))
            .interval(calendar: Self.moscow)!
        #expect(interval.start == Self.moscow.startOfDay(for: Self.date(10, 10)))
        #expect(interval.end == Self.moscow.startOfDay(for: Self.date(10, 13)))
        #expect(StatsExportPeriod.all.interval(calendar: Self.moscow) == nil)
    }

    @Test("Библиотека для Goodreads: импорт истории (ADR-056) читает её и ничего не меняет")
    func goodreadsRoundTrip() throws {
        let input = Self.sample()
        let data = StatsExport.goodreadsCSV(input, calendar: .current)
        let table = CSVTable(data: data)
        #expect(table.header == StatsExport.goodreadsHeader)
        let export = try ReadingExport.parse(data, fileName: "mbook-goodreads.csv")
        #expect(export.service == .goodreads)
        #expect(export.books.count == 5)
        let war = try #require(export.books.first { $0.title == "Война и мир" })
        #expect(war.status == .read)
        #expect(war.rating == 5)
        #expect(war.review == "Длинно,\nно \"хорошо\"")
        #expect(war.isbn == "9785389074354")
        #expect(war.authors == ["Лев Толстой"])
        #expect(export.books.first { $0.title == "Слушаю" }?.status == .reading)
        #expect(export.books.first { $0.title == "Не начата" }?.status == .toRead)
        #expect(export.books.first { $0.title == "Хочу" }?.status == .toRead)

        // Обратно в ту же библиотеку — все книги узнаны, менять нечего.
        let plan = ReadingImporter.plan(export, books: input.books, wishlist: input.wishlist, history: input.history)
        #expect(plan.isEmpty)
        #expect(plan.matched.count == 3)
        #expect(plan.alreadyKnown == 2)

        // В пустую библиотеку: дочитанное — в историю, остальное — в «Хочу прочитать».
        let fresh = ReadingImporter.plan(export, books: [], wishlist: [], history: [])
        #expect(Set(fresh.history.map(\.title)) == ["Война и мир", "Мастер и Маргарита"])
        #expect(fresh.wishlist.count == 3)
        #expect(Calendar.current.isDate(fresh.history.first { $0.title == "Война и мир" }!.finishedAt!,
                                        inSameDayAs: input.books[0].finishedAt!))
    }

    @Test("Файлы экспорта пишутся в папку по выбору")
    func writeFiles() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("stats-export-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let urls = try StatsExport.write([.json, .days, .goodreads], input: Self.sample(), period: .year(2026),
                                         format: .standard, to: directory, calendar: Self.moscow)
        #expect(urls.map(\.lastPathComponent) == ["mbook-days.csv", "mbook-reading-stats.json", "mbook-goodreads.csv"])
        #expect(urls.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
    }

    // MARK: - Записи дня

    @Test("Запись дня: правка, пустая — удаление с меткой")
    func storeNotes() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("diary-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LibraryStore(root: root)
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        try await store.saveDayNote(day: "2026-10-11", text: "Первая", mood: nil, now: t0)
        try await store.saveDayNote(day: "2026-10-11", text: "Правка", mood: "😊", now: t0.addingTimeInterval(60))
        let notes = await store.dayNotes()
        #expect(notes.count == 1)
        #expect(notes[0].text == "Правка" && notes[0].mood == "😊")
        #expect(notes[0].createdAt == t0)
        #expect(notes[0].id == DayNote.id(for: "2026-10-11"))
        try await store.saveDayNote(day: "2026-10-11", text: "  ", mood: nil, now: t0.addingTimeInterval(120))
        #expect(await store.dayNotes().isEmpty)
        #expect(await store.deletedDayNotes()[DayNote.id(for: "2026-10-11")] == t0.addingTimeInterval(120))
    }

    @Test("Слияние дневника: по дню побеждает свежая правка, метки удаления")
    func mergeNotes() {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let phone = DayNote(day: "2026-10-11", text: "С телефона", createdAt: t0, updatedAt: t0.addingTimeInterval(10))
        let mac = DayNote(day: "2026-10-11", text: "С Mac", createdAt: t0, updatedAt: t0.addingTimeInterval(20))
        let other = DayNote(day: "2026-10-12", text: "Другой день", createdAt: t0)
        let merged = ReadingDiary.merged([[phone, other], [mac]], deleted: [[:], [:]])
        #expect(merged.notes.map(\.text) == ["С Mac", "Другой день"])
        #expect(ReadingDiary.merged([[mac], [phone, other]], deleted: [[:], [:]]).notes == merged.notes, "порядок копий не важен")

        // Удаление позже правки — день пуст; правка после удаления — вернулась.
        let deleted = ReadingDiary.merged([[mac]], deleted: [[mac.id: t0.addingTimeInterval(30)]])
        #expect(deleted.notes.isEmpty)
        var revived = mac
        revived.text = "Снова"
        revived.updatedAt = t0.addingTimeInterval(40)
        #expect(ReadingDiary.merged([[revived]], deleted: [[mac.id: t0.addingTimeInterval(30)]]).notes.map(\.text) == ["Снова"])

        // Через состояние синхронизации; у копий старых версий поля нет.
        let a = LibrarySyncState(deviceID: "a", deviceName: "iPhone", collections: [], deleted: [:], dayNotes: [phone])
        let b = LibrarySyncState(deviceID: "b", deviceName: "Mac", collections: [], deleted: [:], dayNotes: [mac])
        let old = LibrarySyncState(deviceID: "c", deviceName: "iPad", collections: [], deleted: [:])
        #expect(SyncMerge.dayNotes([a, b, old]).notes.map(\.text) == ["С Mac"])
    }

    @Test("Синхронизация дневника через общую папку: запись и удаление переезжают")
    func syncNotes() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("diary-sync-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let transport = FolderSyncTransport(root: base.appendingPathComponent("shared"))
        let phone = LibraryStore(root: base.appendingPathComponent("phone"))
        let mac = LibraryStore(root: base.appendingPathComponent("mac"))
        let phoneEngine = SyncEngine(store: phone, transport: transport, device: SyncDevice(id: "phone", name: "iPhone"))
        let macEngine = SyncEngine(store: mac, transport: transport, device: SyncDevice(id: "mac", name: "Mac"))

        try await phone.saveDayNote(day: "2026-10-11", text: "Читал в метро", mood: "😌", now: Date().addingTimeInterval(-20))
        try await phoneEngine.syncCollections()
        #expect(try await macEngine.syncCollections())
        #expect(await mac.dayNotes().map(\.text) == ["Читал в метро"])
        #expect(try await macEngine.syncCollections() == false, "второй проход — без изменений")

        try await mac.saveDayNote(day: "2026-10-11", text: "", mood: nil, now: Date().addingTimeInterval(-5))
        try await macEngine.syncCollections()
        try await phoneEngine.syncCollections()
        #expect(await phone.dayNotes().isEmpty)
    }

    @Test("Поиск по записям дневника")
    func search() {
        let notes = [DayNote(day: "2026-10-10", text: "Наташа танцует"), DayNote(day: "2026-10-11", text: "Про Наташу снова"),
                     DayNote(day: "2026-10-12", text: "Ничего")]
        let found = NoteSearch.diaryMatches(LibraryQuery("наташа"), in: notes)
        #expect(found.map(\.note.day) == ["2026-10-11", "2026-10-10"])
        #expect(!found[0].highlights.isEmpty)
    }

    @Test("Напоминание: выключено по умолчанию, порог, раз в день, не при готовой записи")
    @MainActor
    func reminder() {
        #expect(!DiaryReminder.shouldRemind(enabled: false, seconds: 3600, minutes: 20, hasNoteToday: false, lastDay: nil, today: "d"))
        #expect(DiaryReminder.shouldRemind(enabled: true, seconds: 1200, minutes: 20, hasNoteToday: false, lastDay: nil, today: "d"))
        #expect(!DiaryReminder.shouldRemind(enabled: true, seconds: 1100, minutes: 20, hasNoteToday: false, lastDay: nil, today: "d"))
        #expect(!DiaryReminder.shouldRemind(enabled: true, seconds: 3600, minutes: 20, hasNoteToday: true, lastDay: nil, today: "d"))
        #expect(!DiaryReminder.shouldRemind(enabled: true, seconds: 3600, minutes: 20, hasNoteToday: false, lastDay: "d", today: "d"))
    }
}
