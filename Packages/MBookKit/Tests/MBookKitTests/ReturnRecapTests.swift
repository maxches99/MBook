import Foundation
@testable import MBookLibrary
@testable import MBookReader
@testable import MBookTypeset
import Testing

@Suite("Напомнить перед чтением")
struct ReturnRecapTests {
    static let book = UUID()

    static var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Moscow")!
        return calendar
    }

    static func date(_ day: Int, _ hour: Int, month: Int = 10) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: month, day: day, hour: hour))!
    }

    // MARK: - Перерыв

    @Test("Перерыв считается от последней сессии этой книги")
    func lastReadFromSessions() {
        let now = Self.date(20, 10)
        let sessions = [
            ReadingSession(bookID: Self.book, startedAt: Self.date(1, 20), endedAt: Self.date(1, 21)),
            ReadingSession(bookID: Self.book, startedAt: Self.date(8, 22), endedAt: Self.date(8, 23)),
            // Другая книга — не в счёт.
            ReadingSession(bookID: UUID(), startedAt: Self.date(19, 9), endedAt: Self.date(19, 10)),
            // Нынешнее открытие уже пишет сессию — тоже не в счёт.
            ReadingSession(bookID: Self.book, startedAt: Self.date(20, 10), endedAt: Self.date(20, 11)),
        ]
        let last = ReturnGap.lastRead(bookID: Self.book, sessions: sessions, progressUpdatedAt: nil,
                                      openedAt: Self.date(19, 12), before: now)
        #expect(last == Self.date(8, 23))
        #expect(ReturnGap.days(from: last!, to: now, calendar: Self.calendar) == 12)
    }

    @Test("Читали на другом устройстве — перерыв короче")
    func syncedProgressWins() {
        let now = Self.date(20, 10)
        let sessions = [ReadingSession(bookID: Self.book, startedAt: Self.date(1, 20), endedAt: Self.date(1, 21))]
        let last = ReturnGap.lastRead(bookID: Self.book, sessions: sessions, progressUpdatedAt: Self.date(17, 9),
                                      openedAt: nil, before: now)
        #expect(last == Self.date(17, 9))
        #expect(ReturnGap.days(from: last!, to: now, calendar: Self.calendar) == 3)
    }

    @Test("Ни сессий, ни времени места — время открытия; ничего — nil")
    func fallbackToOpened() {
        let now = Self.date(20, 10)
        #expect(ReturnGap.lastRead(bookID: Self.book, sessions: [], progressUpdatedAt: nil, openedAt: Self.date(2, 10), before: now)
            == Self.date(2, 10))
        #expect(ReturnGap.lastRead(bookID: Self.book, sessions: [], progressUpdatedAt: nil, openedAt: nil, before: now) == nil)
    }

    @Test("Дни — календарные, порог включительно, 0 — выключено")
    func daysAndThreshold() {
        #expect(ReturnGap.days(from: Self.date(9, 23), to: Self.date(10, 8), calendar: Self.calendar) == 1)
        #expect(ReturnGap.days(from: Self.date(10, 8), to: Self.date(10, 22), calendar: Self.calendar) == 0)
        #expect(ReturnGap.isLongBreak(days: 7, threshold: 7))
        #expect(!ReturnGap.isLongBreak(days: 6, threshold: 7))
        #expect(!ReturnGap.isLongBreak(days: 100, threshold: 0))
    }

    @Test("Уведомление — через порог, в час чтения, но не ночью")
    func reminderDate() {
        #expect(ReturnGap.reminderDate(after: Self.date(1, 20), threshold: 7, calendar: Self.calendar) == Self.date(8, 20))
        #expect(ReturnGap.reminderDate(after: Self.date(1, 23), threshold: 3, calendar: Self.calendar) == Self.date(4, 21))
        #expect(ReturnGap.reminderDate(after: Self.date(1, 2), threshold: 14, calendar: Self.calendar) == Self.date(15, 9))
        #expect(ReturnGap.reminderDate(after: Self.date(1, 20), threshold: 0, calendar: Self.calendar) == nil)
    }

    @Test("Настройка: неизвестное значение — по умолчанию 7")
    func settingsDefault() {
        let key = ReturnRecapSettings.daysKey
        let saved = UserDefaults.standard.object(forKey: key)
        defer { UserDefaults.standard.set(saved, forKey: key) }
        UserDefaults.standard.removeObject(forKey: key)
        #expect(ReturnRecapSettings.days == 7)
        ReturnRecapSettings.days = 5
        #expect(ReturnRecapSettings.days == 7)
        ReturnRecapSettings.days = 0
        #expect(ReturnRecapSettings.days == 0)
    }

    // MARK: - Карточка

    static let spoiler = "SPOILER"

    /// Глава 0 — пролог, глава 1 — место чтения посреди, глава 2 — впереди.
    static let chapters: [String] = [
        "Пролог. Анна Петровна встретила Ивана у ворот.\nИван кивнул Анне и ушёл.\nПотом Анна долго смотрела ему вслед.",
        "Короткий абзац.\nДлинный абзац про то, как Анна и Иван шли по городу, и Иван рассказывал Анне о Петре, а Пётр ждал их у моста.\nЗдесь место чтения. "
            + "Дальше \(spoiler): Злодей Мордред пришёл. Мордред, Мордред, Мордред убил Ивана.",
        "Мордред и Мордред. \(spoiler) \(spoiler).",
    ]

    static let text: ReturnRecapBuilder.ChapterText = { index in
        chapters.indices.contains(index) ? chapters[index] : ""
    }

    static func offset(of marker: String, in spine: Int) -> Int {
        (chapters[spine] as NSString).range(of: marker).location
    }

    static var limit: RecapLimit {
        RecapLimit(spineIndex: 1, offset: offset(of: "Дальше", in: 1))
    }

    @Test("Последний абзац — до места чтения, короткий — вместе с предыдущим")
    func lastParagraphs() async {
        let stop = RecapLimit(spineIndex: 1, offset: Self.offset(of: "Здесь место", in: 1))
        let result = await ReturnRecapBuilder.lastParagraphs(before: stop, text: Self.text)
        #expect(result?.spine == 1)
        #expect(result?.text.hasPrefix("Короткий абзац.\nДлинный абзац") == true)
        #expect(result?.text.contains("Здесь") == false)
        #expect(result?.text.contains(Self.spoiler) == false)

        let short = ReturnRecapBuilder.lastParagraphs(of: "Первый.\nВторой короткий.")
        #expect(short == "Первый.\nВторой короткий.")
        let long = ReturnRecapBuilder.lastParagraphs(of: String(repeating: "слово ", count: 300))
        #expect((long as NSString).length <= ReturnRecapBuilder.paragraphLimit + 1)
        #expect(long.hasPrefix("…"))
    }

    @Test("Место в начале главы — конец предыдущей")
    func lastParagraphsAtChapterStart() async {
        let result = await ReturnRecapBuilder.lastParagraphs(before: RecapLimit(spineIndex: 1, offset: 0), text: Self.text)
        #expect(result?.spine == 0)
        #expect(result?.text.contains("вслед") == true)
    }

    @Test("Цитаты — только целиком прочитанные, ближайшие первыми, не больше трёх")
    func notes() {
        func highlight(_ spine: Int, _ start: Int, _ end: Int, note: String? = nil) -> Highlight {
            Highlight(spineIndex: spine, startOffset: start, endOffset: end, text: "Ц\(spine)-\(start)", note: note)
        }
        let limit = Self.limit
        let items = [
            highlight(0, 0, 10),
            highlight(0, 20, 30, note: "  мысль  "),
            highlight(1, 5, 15),
            highlight(1, 20, 25),
            highlight(1, limit.offset - 2, limit.offset + 5),  // заходит за место чтения
            highlight(2, 0, 5),                               // впереди
        ]
        let notes = ReturnRecapBuilder.notes(items, upTo: limit) { "Глава \($0)" }
        #expect(notes.map(\.text) == ["Ц1-20", "Ц1-5", "Ц0-20"])
        #expect(notes.last?.note == "мысль")
        #expect(notes.first?.chapter == "Глава 1")
    }

    @Test("Кто встречался недавно — по прочитанному, без имён из будущего")
    func people() async {
        let all = Self.chapters.enumerated().map { (spine: $0.offset, text: $0.element) }
        let names = NameIndex.names(in: all)
        // Мордред по всей книге встречается чаще всех, но только после места чтения.
        #expect(names.first?.name == "Мордред")
        let people = await ReturnRecapBuilder.people(names, upTo: Self.limit, text: Self.text)
        let found = people.map(\.name)
        #expect(!found.contains("Мордред"))
        #expect(found.first == "Анна" || found.first == "Иван")
        #expect(found.contains("Анна") && found.contains("Иван"))
        // Частота — только в прочитанном: ни одно упоминание после места чтения не считается.
        let ivan = people.first { $0.name == "Иван" }
        #expect(ivan?.recent == 4)
    }

    @Test("Имя, впервые встреченное за местом чтения, не показывается")
    func peopleFirstAfterLimit() async {
        let entry = NameIndex.Entry(name: "Пётр", stem: "Пётр", count: 10, firstSpine: 2, firstOffset: 0)
        let people = await ReturnRecapBuilder.people([entry], upTo: Self.limit, text: Self.text)
        #expect(people.isEmpty)
    }

    @Test("«Кто это?» — строчка с первым упоминанием обрезана по месту чтения")
    func snippet() {
        let text = "Начало главы. Здесь впервые появляется Мордред, и дальше идёт \(Self.spoiler) про него."
        let at = (text as NSString).range(of: "Мордред").location
        let cut = (text as NSString).range(of: Self.spoiler).location
        let snippet = ReturnRecapBuilder.snippet(in: text, at: at, spine: 3, limit: RecapLimit(spineIndex: 3, offset: cut))
        #expect(snippet.contains("Мордред"))
        #expect(!snippet.contains(Self.spoiler))
        // Глава позади — целиком доступна.
        let whole = ReturnRecapBuilder.snippet(in: text, at: at, spine: 2, limit: RecapLimit(spineIndex: 3, offset: 0))
        #expect(whole.contains(Self.spoiler))
    }

    @Test("Пустая карточка не показывается")
    func emptyCard() {
        var card = ReturnRecapCard(days: 9, chapterTitle: "Глава")
        #expect(card.isEmpty)
        card.summary = .unavailable("Модель не понимает язык книги")
        #expect(card.isEmpty)
        card.summary = .preparing
        #expect(!card.isEmpty)
        card.summary = .none
        card.lastParagraphs = "Абзац."
        #expect(!card.isEmpty)
    }

    // MARK: - Готовый пересказ

    @Test("Ключ готового пересказа — от прочитанного; пересказ не видит текста за местом")
    func returnKeyAndRecap() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("return-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let model = FakeRecapModel()
        let cache = RecapCache(book: "book", root: root)
        let chapters = Self.chapters
        let book = RecapBook(key: "book", chapterCount: chapters.count, titles: ["Пролог", "Первая", "Вторая"],
                             language: "ru", text: { chapters[$0] })
        let engine = RecapEngine(book: book, model: model, cache: cache, answerLanguage: "ru")
        let stop = Self.limit
        let key = await RecapController.returnKey(engine: engine, stop: stop, language: "ru")
        let part = RecapText.prefix(chapters[1], utf16: stop.offset)
        #expect(key == RecapCache.key(.returnRecap, spine: 1, text: "ru|" + part))
        let moved = await RecapController.returnKey(engine: engine, stop: RecapLimit(spineIndex: 1, offset: stop.offset - 3),
                                                    language: "ru")
        #expect(moved != key)
        let other = await RecapController.returnKey(engine: engine, stop: stop, language: "en")
        #expect(other != key)

        _ = try await engine.recap(upTo: stop, mode: .brief)
        #expect(!model.requests.isEmpty)
        #expect(model.requests.allSatisfy { !$0.prompt.contains(Self.spoiler) && !$0.prompt.contains("Мордред") })
    }
}
