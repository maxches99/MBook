import Foundation
import MBookDomain
import Testing
@testable import MBookLibrary
@testable import MBookSharedUI

@Suite("Итоги года")
struct YearRecapTests {
    static let calendar = zone("Europe/Moscow")

    static func zone(_ identifier: String) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: identifier)!
        calendar.firstWeekday = 2
        return calendar
    }

    static func date(_ month: Int, _ day: Int, year: Int = 2026, hour: Int = 20, minute: Int = 0,
                     in calendar: Calendar = calendar) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
    }

    static func session(_ book: UUID, _ date: Date, minutes: Double, end: Double = 0.5, characters: Int? = nil,
                        spans: [ReadingSpan]? = nil) -> ReadingSession {
        ReadingSession(bookID: book, startedAt: date, endedAt: date.addingTimeInterval(minutes * 60),
                       activeSeconds: minutes * 60, pagesForward: Int(minutes),
                       charactersRead: characters ?? Int(minutes) * 900, endProgression: end, spans: spans)
    }

    static func book(_ title: String, _ author: String = "Автор", progress: Double = 0.5, language: String? = "ru",
                     format: BookFormat = .fb2) -> BookRecord {
        var book = ShelfTests.book(title, author, progress: progress, added: 1)
        book.language = language
        book.format = format
        return book
    }

    @Test("Дочитанные, время по месяцам, самый длинный день, серия, авторы, цитаты")
    func recap() {
        var marked = ShelfTests.book("Отмеченная", "Анна Ахматова", progress: 1, added: 1)
        marked.finishedAt = Self.date(3, 10)
        marked.rating = 5
        // Дочитана до отметок: дата — по сессии, где прогресс перевалил за порог.
        let old = ShelfTests.book("Старая", "Анна Ахматова", progress: 1, added: 2)
        let lastYear = { () -> BookRecord in
            var book = ShelfTests.book("Прошлогодняя", "Лев Толстой", progress: 1, added: 3)
            book.finishedAt = Self.date(12, 30, year: 2025)
            return book
        }()
        let sessions = [
            Self.session(marked.id, Self.date(3, 8), minutes: 30),
            Self.session(marked.id, Self.date(3, 9), minutes: 90),
            Self.session(old.id, Self.date(3, 10), minutes: 20),
            Self.session(old.id, Self.date(7, 1), minutes: 40, end: 0.99),
            Self.session(lastYear.id, Self.date(12, 30, year: 2025), minutes: 500),
        ]
        let quote = Highlight(spineIndex: 0, startOffset: 0, endOffset: 5, text: "Мне голос был", note: "про выбор", createdAt: Self.date(3, 9))
        let recap = YearRecap.make(year: 2026, books: [marked, old, lastYear], sessions: sessions,
                                   highlights: [marked.id: [quote]], goal: 4, calendar: Self.calendar)
        #expect(recap.finished.map(\.book.title) == ["Отмеченная", "Старая"])
        #expect(recap.goalFraction == 0.5)
        #expect(abs(recap.totalSeconds - 180 * 60) < 0.001, "прошлый год не считается")
        #expect(recap.bestMonth == 2, "март")
        #expect(abs((recap.longestDay?.seconds ?? 0) - 5400) < 0.001)
        #expect(recap.longestStreak == 3, "8, 9 и 10 марта")
        #expect(recap.daysRead == 4)
        #expect(recap.topBook?.book.title == "Отмеченная")
        #expect(recap.topAuthors.first?.name == "Анна Ахматова" && recap.topAuthors.first?.books == 2)
        #expect(recap.longestQuote?.text == "Мне голос был")
        #expect(recap.quoteCount == 1)
        #expect(recap.started == 2, "прошлогодняя начата в прошлом году")
    }

    @Test("Сессия через полночь делится между днями, через Новый год — между годами")
    func midnightAndNewYear() {
        let book = Self.book("Ночная")
        // 23:30 — 00:30, час активного времени: по полчаса двум дням.
        let night = Self.session(book.id, Self.date(5, 4, hour: 23, minute: 30), minutes: 60)
        let may = YearRecap.make(period: .month(year: 2026, month: 5), books: [book], sessions: [night], calendar: Self.calendar)
        #expect(may.daysRead == 2)
        #expect(may.longestStreak == 2)
        #expect(abs((may.longestDay?.seconds ?? 0) - 1800) < 0.5)
        #expect(may.busiestTimeOfDay == .night)

        // 31 декабря 23:00 — 1 января 01:00: по часу каждому году; начата — в старом.
        let newYear = Self.session(book.id, Self.date(12, 31, hour: 23), minutes: 120)
        let old = YearRecap.make(period: .year(2026), books: [book], sessions: [newYear], calendar: Self.calendar)
        let new = YearRecap.make(period: .year(2027), books: [book], sessions: [newYear], calendar: Self.calendar)
        #expect(abs(old.totalSeconds - 3600) < 0.5)
        #expect(abs(new.totalSeconds - 3600) < 0.5)
        #expect(old.started == 1 && new.started == 0)
        #expect(old.bestMonth == 11 && new.bestMonth == 0)
        // Страницы — тоже пополам: 120 мин × 900 знаков / 1800 = 60 условных страниц.
        #expect(old.pages == 30 && new.pages == 30)
    }

    @Test("Год и день — по часовому поясу календаря")
    func timeZones() {
        let book = Self.book("Поясная")
        // 1 января 2027, 02:00 в Москве — ещё 31 декабря 2026, 15:00 в Лос-Анджелесе.
        let moment = Self.date(1, 1, year: 2027, hour: 2)
        let sessions = [Self.session(book.id, moment, minutes: 30)]
        let moscow = YearRecap.make(period: .year(2026), books: [book], sessions: sessions, calendar: Self.calendar)
        let losAngeles = YearRecap.make(period: .year(2026), books: [book], sessions: sessions,
                                        calendar: Self.zone("America/Los_Angeles"))
        #expect(moscow.totalSeconds == 0)
        #expect(abs(losAngeles.totalSeconds - 1800) < 0.5)
        #expect(losAngeles.busiestTimeOfDay == .day)
        #expect(losAngeles.busiestWeekday == 5, "четверг")
        #expect(RecapPeriod.year(2026).contains(Self.date(1, 1, year: 2027, hour: 0), calendar: Self.calendar) == false)
    }

    @Test("Ритм: день недели, время суток, серия не рвётся месяцем")
    func rhythm() {
        let book = Self.book("Ритм")
        // Пн 26 — вт 27 — ср 28 октября 2026 вечером, 1 — 2 ноября утром; пропуск 29–31.
        let sessions = [
            Self.session(book.id, Self.date(10, 26, hour: 21), minutes: 40),
            Self.session(book.id, Self.date(10, 27, hour: 21), minutes: 40),
            Self.session(book.id, Self.date(10, 28, hour: 21), minutes: 40),
            Self.session(book.id, Self.date(11, 1, hour: 8), minutes: 20),
            Self.session(book.id, Self.date(11, 2, hour: 8), minutes: 20),
            Self.session(book.id, Self.date(11, 2, hour: 9), minutes: 0.5),
        ]
        let recap = YearRecap.make(period: .year(2026), books: [book], sessions: sessions, calendar: Self.calendar)
        #expect(recap.longestStreak == 3)
        #expect(recap.daysRead == 5)
        #expect(recap.busiestTimeOfDay == .evening)
        #expect(recap.busiestWeekday == 2, "понедельник: 40 мин + 20 мин 2 ноября")
        let november = YearRecap.make(period: .month(year: 2026, month: 11), books: [book], sessions: sessions,
                                      calendar: Self.calendar)
        #expect(november.longestStreak == 2)
        #expect(november.busiestTimeOfDay == .morning)
        #expect(november.goal == 0 && november.monthlyPace.isEmpty)
    }

    @Test("Книги: начато, по форматам, длинная и быстрая, авторы, языки")
    func books() {
        var long = Self.book("Длинная", "Толстой", progress: 1)
        long.finishedAt = Self.date(4, 20)
        var quick = Self.book("Быстрая", "Чехов", progress: 1, language: "ru-RU")
        quick.finishedAt = Self.date(5, 2)
        var english = Self.book("English", "Woolf", progress: 1, language: "en")
        english.finishedAt = Self.date(6, 10)
        var comic = Self.book("Комикс", "Мур", progress: 1, language: nil, format: .cbz)
        comic.finishedAt = Self.date(6, 11)
        let audio = Self.book("Аудио", "Чехов", progress: 0.3, format: .audio)
        var fanfic = Self.book("Фанфик", "Ник")
        fanfic.sourceURL = URL(string: "https://ficbook.net/readfic/1")
        var article = Self.book("Статья", "Журналист")
        article.isArticle = true
        let books = [long, quick, english, comic, audio, fanfic, article]
        let sessions = [
            Self.session(long.id, Self.date(1, 10), minutes: 300),
            Self.session(long.id, Self.date(4, 20), minutes: 300, end: 1),
            Self.session(quick.id, Self.date(5, 1), minutes: 60),
            Self.session(quick.id, Self.date(5, 2), minutes: 60, end: 1),
            Self.session(english.id, Self.date(6, 1), minutes: 60),
            Self.session(comic.id, Self.date(6, 11), minutes: 30, characters: 0),
            Self.session(audio.id, Self.date(6, 12), minutes: 90, characters: 0),
            Self.session(fanfic.id, Self.date(6, 13), minutes: 15),
            Self.session(article.id, Self.date(6, 14), minutes: 5),
        ]
        let outlines = [
            long.id: BookOutline(spineCharacters: [1_800_000], toc: []),
            quick.id: BookOutline(spineCharacters: [90_000], toc: []),
        ]
        let recap = YearRecap.make(period: .year(2026), books: books, sessions: sessions, outlines: outlines,
                                   calendar: Self.calendar)
        #expect(recap.started == 7)
        #expect(recap.finished.count == 4)
        #expect(abs(recap.listeningSeconds - 90 * 60) < 0.5)
        #expect(abs(recap.readingSeconds - (300 + 300 + 60 + 60 + 60 + 30 + 15 + 5) * 60) < 0.5)
        #expect(recap.longestBook?.book.title == "Длинная" && recap.longestBook?.pages == 1000)
        #expect(recap.fastestBook?.book.title == "Комикс" && recap.fastestBook?.days == 1)
        #expect(recap.kinds.map(\.kind) == [.book, .comic, .audio, .article, .fanfic])
        #expect(recap.kinds.first?.finished == 3)
        #expect(recap.kinds.first { $0.kind == .comic }?.finished == 1)
        #expect(recap.topAuthors.count == 3)
        #expect(recap.languages.first == YearRecap.Language(code: "ru", books: 5), "аудио, статья и фанфик тоже на русском")
        #expect(recap.languages.contains(YearRecap.Language(code: "en", books: 1)))
        // Комикс без текста: страницы — перелистанные, не знаки.
        let comicOnly = YearRecap.make(period: .month(year: 2026, month: 6), books: [comic],
                                       sessions: [sessions[5]], calendar: Self.calendar)
        #expect(comicOnly.pages == 30)
        #expect(comicOnly.longestBook == nil && comicOnly.fastestBook == nil, "одна книга — не рекорд")
    }

    @Test("Темп года и по месяцам; аудио темп не портит")
    func pace() {
        let book = Self.book("Темп")
        let audio = Self.book("Слушаю", format: .audio)
        let sessions = [
            Self.session(book.id, Self.date(2, 1), minutes: 30, characters: 30 * 60 * 10),
            Self.session(book.id, Self.date(3, 1), minutes: 30, characters: 30 * 60 * 20),
            Self.session(audio.id, Self.date(3, 2), minutes: 60, characters: 0),
        ]
        let recap = YearRecap.make(period: .year(2026), books: [book, audio], sessions: sessions, calendar: Self.calendar)
        #expect(abs((recap.pace ?? 0) - 15) < 0.001)
        #expect(recap.monthlyPace.map(\.month) == [2, 3])
        #expect(abs((recap.monthlyPace.last?.pace ?? 0) - 20) < 0.001)
        #expect(recap.cards.contains(.pace))
    }

    @Test("Тепловая карта: где шло медленнее, куда возвращались — только в прочитанном")
    func heatmap() {
        var book = Self.book("Карта", progress: 0.2)
        book.language = "ru"
        var spans = (10..<20).map { ReadingSpan(bin: $0, seconds: 120, characters: 1200) }
        spans[5] = ReadingSpan(bin: 15, seconds: 120, characters: 300)
        spans[2] = ReadingSpan(bin: 12, seconds: 120, characters: 1200, rereadSeconds: 30, returns: 3)
        let characters = spans.reduce(0) { $0 + $1.characters }
        let session = ReadingSession(bookID: book.id, startedAt: Self.date(8, 1), endedAt: Self.date(8, 1).addingTimeInterval(1200),
                                     activeSeconds: 1200, pagesForward: 20, charactersRead: characters,
                                     startProgression: 0.1, endProgression: 0.2, spans: spans)
        let outline = BookOutline(spineCharacters: [100, 100], toc: [
            TOCEntry(title: "Первая", spineIndex: 0), TOCEntry(title: "Вторая", spineIndex: 1),
        ])
        let recap = YearRecap.make(period: .year(2026), books: [book], sessions: [session], outlines: [book.id: outline],
                                   calendar: Self.calendar)
        let slow = recap.slowestSpot
        #expect(slow != nil)
        #expect(abs((slow?.start ?? 0) - 0.15) < 0.0001)
        #expect(slow?.chapter == "Первая")
        #expect((slow?.relativePace ?? 1) < 0.92)
        #expect(abs((recap.returnSpot?.start ?? 0) - 0.12) < 0.0001)
        #expect(recap.returnSpot?.returns == 3)
        #expect(recap.cards.contains(.heatmap))

        // Год, где книгу не читали, места не показывает.
        let other = YearRecap.make(period: .year(2025), books: [book], sessions: [session], calendar: Self.calendar)
        #expect(other.slowestSpot == nil && other.returnSpot == nil)
    }

    @Test("Цитаты: самая длинная, последняя, три случайные — одни и те же при каждом расчёте; слова")
    func quotesAndWords() {
        let book = Self.book("Цитатная")
        let highlights = (1...8).map { index in
            Highlight(spineIndex: 0, startOffset: index, endOffset: index + 1,
                      text: String(repeating: "слово ", count: index == 4 ? 30 : index), createdAt: Self.date(index, 3))
        } + [Highlight(spineIndex: 0, startOffset: 0, endOffset: 1, text: "прошлогодняя", createdAt: Self.date(5, 5, year: 2025))]
        var learned = VocabularyWord(term: "ubiquitous", context: "", spineIndex: 0, characterOffset: 0, createdAt: Self.date(2, 1))
        learned.card = ReviewCard(repetitions: 4, interval: 40, lastReviewedAt: Self.date(9, 1))
        var fresh = VocabularyWord(term: "serendipity", context: "", spineIndex: 0, characterOffset: 0, createdAt: Self.date(9, 2))
        fresh.card = ReviewCard(repetitions: 1, interval: 1, lastReviewedAt: Self.date(9, 3))
        let oldLearned = { () -> VocabularyWord in
            var word = VocabularyWord(term: "old", context: "", spineIndex: 0, characterOffset: 0, createdAt: Self.date(2, 1, year: 2025))
            word.card = ReviewCard(repetitions: 6, interval: 90, lastReviewedAt: Self.date(3, 1, year: 2025))
            return word
        }()
        let annotations = [book.id: BookAnnotations(highlights: highlights, words: [learned, fresh, oldLearned])]
        let make = { YearRecap.make(period: .year(2026), books: [book], sessions: [], annotations: annotations, calendar: Self.calendar) }
        let recap = make()
        #expect(recap.quoteCount == 8)
        #expect(recap.longestQuote?.createdAt == Self.date(4, 3))
        #expect(recap.lastQuote?.createdAt == Self.date(8, 3))
        #expect(recap.randomQuotes.count == 3)
        #expect(Set(recap.randomQuotes.map(\.id)).isDisjoint(with: [recap.longestQuote!.id, recap.lastQuote!.id]))
        #expect(make().randomQuotes.map(\.id) == recap.randomQuotes.map(\.id))
        #expect(recap.wordsAdded == 2)
        #expect(recap.wordsLearned == 1, "выученное в прошлом году и свежее — не в счёт")
        #expect(recap.cards == [.quotes, .words, .summary])
    }

    @Test("История без файла: в книгах с пометкой, во времени, темпе и «начато» — нет")
    func importedHistory() {
        let date = Self.date(6, 1, hour: 12)
        let history = [
            ReadingHistoryEntry(title: "Мы", authors: ["Евгений Замятин"], finishedAt: date, rating: 5, source: "LiveLib"),
            ReadingHistoryEntry(title: "Solaris", authors: ["Stanisław Lem"], finishedAt: Self.date(7, 1, hour: 12), source: "Goodreads"),
            ReadingHistoryEntry(title: "Без даты", authors: [], source: "LiveLib"),
        ]
        let recap = YearRecap.make(period: .year(2026), books: [], sessions: [], history: history, goal: 4,
                                   calendar: Self.calendar)
        #expect(recap.finished.count == 2)
        #expect(recap.importedFinished == 2)
        #expect(recap.importedSources == ["Goodreads", "LiveLib"])
        #expect(recap.totalSeconds == 0 && recap.pages == 0 && recap.started == 0 && recap.pace == nil)
        #expect(recap.daysRead == 0 && recap.longestStreak == 0)
        #expect(recap.kinds == [YearRecap.KindTotal(kind: .book, finished: 2, seconds: 0)])
        #expect(recap.longestBook == nil && recap.fastestBook == nil)
        #expect(recap.cards == [.books, .kinds, .summary])
        #expect(recap.goalFraction == 0.5)
    }

    @Test("Пусто — ни одной карточки")
    func empty() {
        let recap = YearRecap.make(period: .year(2026), books: [], sessions: [], calendar: Self.calendar)
        #expect(!recap.hasData)
        #expect(recap.cards.isEmpty)
    }

    @Test("Плашка на полке: в декабре — этот год, в январе — прошлый")
    func banner() {
        #expect(YearRecap.bannerYear(now: Self.date(12, 1, hour: 0), calendar: Self.calendar) == 2026)
        #expect(YearRecap.bannerYear(now: Self.date(1, 31, year: 2027, hour: 23), calendar: Self.calendar) == 2026)
        #expect(YearRecap.bannerYear(now: Self.date(2, 1, year: 2027, hour: 0), calendar: Self.calendar) == nil)
        #expect(YearRecap.bannerYear(now: Self.date(11, 30, hour: 23), calendar: Self.calendar) == nil)
        #expect(RecapPeriod.previousMonth(before: Self.date(1, 15, year: 2027), calendar: Self.calendar) == .month(year: 2026, month: 12))
    }

    @Test("Месяцы года с чтением и дочитанным")
    func months() {
        let book = Self.book("Месяцы")
        let history = [ReadingHistoryEntry(title: "Мы", authors: [], finishedAt: Self.date(9, 1, hour: 12), source: "LiveLib")]
        let sessions = [Self.session(book.id, Self.date(3, 1), minutes: 10), Self.session(book.id, Self.date(3, 1, year: 2025), minutes: 10)]
        #expect(YearRecap.months(year: 2026, books: [book], sessions: sessions, history: history, calendar: Self.calendar) == [3, 9])
    }

    @Test("Отрывок у места: с начала слова, по целым словам")
    func excerpt() {
        let text = "Он долго стоял у окна. Потом медленно вышел из комнаты и закрыл за собой дверь, не оглядываясь."
        let offset = (text as NSString).range(of: "дленно").location
        let piece = YearRecap.excerpt(in: text, at: offset, limit: 40)
        #expect(piece == "медленно вышел из комнаты и закрыл за…")
        #expect(YearRecap.excerpt(in: text, at: 0, limit: 500) == "Он долго стоял у окна. Потом медленно вышел из комнаты и закрыл за собой дверь, не оглядываясь")
        #expect(YearRecap.excerpt(in: "", at: 0) == nil)
    }

    @Test("Карточка итогов рисуется картинкой: сторис 1080×1920 и квадрат 1080×1080")
    @MainActor
    func shareCard() throws {
        let book = Self.book("Тайная книга")
        let recap = YearRecap.make(period: .year(2026), books: [book], sessions: [Self.session(book.id, Self.date(3, 1), minutes: 90)],
                                   goal: 12, calendar: Self.calendar)
        for shape in RecapShareCard.Shape.allCases {
            let image = try #require(RecapShareCard(recap: recap, shape: shape, hidesTitles: true).cgImage())
            #expect(image.width == 1080)
            #expect(image.height == (shape == .story ? 1920 : 1080))
        }
        let url = try #require(RecapShareCard(recap: recap, shape: .story, hidesTitles: false).pngFile())
        #expect(FileManager.default.fileExists(atPath: url.path))
    }
}
