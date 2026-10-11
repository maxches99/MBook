import Foundation
import Testing
@testable import MBookLibrary

@Suite("Виджеты: экран блокировки, StandBy, слово дня")
struct WidgetGlanceTests {
    let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Moscow")!
        return calendar
    }()

    func date(_ day: Int, _ hour: Int = 10) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: 10, day: day, hour: hour))!
    }

    func book(_ title: String, progression: Double = 0.42, secondsLeft: Double? = nil,
              traits: WidgetSnapshot.Book.Traits? = nil) -> WidgetSnapshot.Book {
        WidgetSnapshot.Book(id: UUID(), title: title, author: "", progression: progression, coverFile: nil,
                            secondsLeft: secondsLeft, traits: traits)
    }

    func session(_ bookID: UUID, minutes: Double, from: Double, to: Double, at: Date) -> ReadingSession {
        ReadingSession(bookID: bookID, startedAt: at, endedAt: at.addingTimeInterval(minutes * 60),
                       activeSeconds: minutes * 60, startProgression: from, endProgression: to)
    }

    // MARK: - Сколько осталось

    @Test("Осталось — по темпу в этой книге: 30 минут на 10 % → 52 % книги за 156 минут")
    func secondsLeft() throws {
        let id = UUID()
        let sessions = [
            session(id, minutes: 20, from: 0.32, to: 0.38, at: date(1)),
            session(id, minutes: 10, from: 0.38, to: 0.42, at: date(2)),
        ]
        let left = try #require(WidgetSnapshot.secondsLeft(progression: 0.48, sessions: sessions))
        #expect(abs(left - 0.52 * 1800 / 0.10) < 0.001)
    }

    @Test("Мало данных, назад по книге и дочитанная — оценки нет")
    func secondsLeftUnknown() {
        let id = UUID()
        #expect(WidgetSnapshot.secondsLeft(progression: 0.5, sessions: []) == nil)
        #expect(WidgetSnapshot.secondsLeft(progression: 0.5, sessions: [session(id, minutes: 3, from: 0.1, to: 0.2, at: date(1))]) == nil,
                "три минуты — не темп")
        #expect(WidgetSnapshot.secondsLeft(progression: 0.5, sessions: [session(id, minutes: 30, from: 0.6, to: 0.2, at: date(1))]) == nil,
                "листали назад — это не чтение")
        #expect(WidgetSnapshot.secondsLeft(progression: 0.99, sessions: [session(id, minutes: 30, from: 0.1, to: 0.3, at: date(1))]) == nil)
    }

    @Test("Снимок: оценка, признаки для фокуса и недавние книги")
    func makeRecent() {
        let now = date(10)
        var article = ShelfTests.book("Статья", "А", progress: 0.1, added: 1, opened: now.timeIntervalSince1970 - 60)
        article.isArticle = true
        var fic = ShelfTests.book("Фанфик", "Б", progress: 0.2, added: 2, opened: now.timeIntervalSince1970 - 120)
        fic.sourceURL = URL(string: "https://ficbook.net/readfic/1")
        let novel = ShelfTests.book("Роман", "В", progress: 0.5, added: 3, opened: now.timeIntervalSince1970 - 180)
        let done = ShelfTests.book("Дочитанная", "Г", progress: 1, added: 4, opened: now.timeIntervalSince1970 - 240)
        let snapshot = WidgetSnapshot.make(
            books: [article, fic, novel, done],
            sessions: [session(novel.id, minutes: 20, from: 0.4, to: 0.5, at: now.addingTimeInterval(-7200))],
            highlights: [:], goalMinutes: 30, now: now, calendar: calendar
        )
        #expect(snapshot.current?.title == "Статья")
        #expect(snapshot.current?.traits == .init(article: true))
        #expect(snapshot.recent?.map(\.title) == ["Фанфик", "Роман"], "дочитанная в запас не идёт")
        #expect(snapshot.recent?.first?.traits == .init(fanfic: true, download: true))
        #expect(abs((snapshot.recent?.last?.secondsLeft ?? 0) - 0.5 * 1200 / 0.1) < 0.001)
    }

    @Test("Старый снимок без новых полей читается")
    func oldSnapshotDecodes() throws {
        let json = """
        {"current":{"id":"\(UUID().uuidString)","title":"Книга","author":"","progression":0.3},
         "todaySeconds":60,"goalMinutes":20,"streak":1,"quotes":[],"updatedAt":"2026-10-01T10:00:00Z"}
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let snapshot = try decoder.decode(WidgetSnapshot.self, from: Data(json.utf8))
        #expect(snapshot.current?.secondsLeft == nil)
        #expect(snapshot.recent == nil && snapshot.dailyWords == nil)
    }

    // MARK: - Фокус

    @Test("Фокус скрывает статью — виджет берёт следующую недавнюю; всё скрыто — без книги")
    func focus() {
        var snapshot = WidgetSnapshot(current: book("Статья", traits: .init(article: true)), todaySeconds: 0, goalMinutes: 20,
                                      streak: 0, quotes: [], updatedAt: Date())
        snapshot.recent = [book("Загрузка", traits: .init(download: true)), book("Роман", traits: .init())]
        #expect(snapshot.reading(under: nil)?.title == "Статья")
        #expect(snapshot.reading(under: FocusFilter(forceDark: true))?.title == "Статья", "тема книгу не прячет")
        #expect(snapshot.reading(under: FocusFilter(hideArticles: true))?.title == "Загрузка")
        #expect(snapshot.reading(under: FocusFilter(hideArticles: true, hideDownloads: true))?.title == "Роман")
        snapshot.recent = nil
        #expect(snapshot.reading(under: FocusFilter(hideArticles: true)) == nil)
        let glance = ReadingGlance(snapshot, focus: FocusFilter(hideArticles: true))
        #expect(glance.effective(.book) == .goal, "без книги кольцо — цель дня")
    }

    @Test("Виджеты перезагружаются от фокуса, только если поменялся отбор книг")
    func focusRelevance() {
        #expect(!FocusFilter.widgetsDiffer(nil, FocusFilter(forceDark: true, warmth: 0.5)))
        #expect(!FocusFilter.widgetsDiffer(FocusFilter(shelf: .collection(UUID())), nil))
        #expect(FocusFilter.widgetsDiffer(nil, FocusFilter(hideFanfics: true)))
        #expect(!FocusFilter.widgetsDiffer(FocusFilter(hideFanfics: true), FocusFilter(hideFanfics: true, mutedNotices: [.inbox])))
    }

    // MARK: - Что показать

    @Test("Кольцо, прямоугольник и строка: книга и цель дня")
    func glance() {
        let glance = ReadingGlance(book: book("Мастер и Маргарита", progression: 0.42, secondsLeft: 3 * 3600 + 25 * 60),
                                   todaySeconds: 18 * 60 + 40, goalMinutes: 30)
        #expect(glance.fraction(.book) == 0.42)
        #expect(glance.fraction(.goal) == 0.6)
        #expect(glance.ringValue(.book) == "42")
        #expect(glance.ringValue(.goal) == "18")
        #expect(glance.minutesLeft == 205)
        #expect(glance.detail(.book) == "42 % · осталось ~3 ч 25 мин")
        #expect(glance.goalText == "18 из 30 мин")
        #expect(glance.inline(.book) == "Мастер и Маргарита · 42 %")
        #expect(glance.inline(.goal) == "Цель: 18/30 мин")
        #expect(!glance.isGoalReached)
    }

    @Test("Без оценки — только проценты; цель выполнена — кольцо полное, не больше")
    func glanceEdges() {
        let glance = ReadingGlance(book: book("Книга", progression: 0.1), todaySeconds: 45 * 60, goalMinutes: 30)
        #expect(glance.detail(.book) == "10 %")
        #expect(glance.fraction(.goal) == 1)
        #expect(glance.isGoalReached)
        let almost = ReadingGlance(book: book("Книга", progression: 0.96, secondsLeft: 20), todaySeconds: 0, goalMinutes: 0)
        #expect(almost.leftText == "осталось меньше минуты")
        #expect(almost.fraction(.goal) == 0, "цели нет — кольцо пустое, без деления на ноль")
    }

    // MARK: - Что перезагружать

    @Test("Перезагружаются только виджеты, чьи данные поменялись")
    func changedKinds() {
        let base = WidgetSnapshot(current: book("Книга"), todaySeconds: 60, goalMinutes: 20, streak: 1, quotes: [], updatedAt: Date())
        #expect(WidgetSnapshot.changedKinds(from: base, to: base).isEmpty)
        var moved = base
        moved.todaySeconds = 120
        #expect(WidgetSnapshot.changedKinds(from: base, to: moved) == [.continueReading])
        var goal = base
        goal.goalMinutes = 30
        #expect(WidgetSnapshot.changedKinds(from: base, to: goal) == [.continueReading])
        var quotes = base
        quotes.quotes = [.init(text: "Ц", note: nil, title: "", author: "", bookID: UUID())]
        #expect(WidgetSnapshot.changedKinds(from: base, to: quotes) == [.quoteOfTheDay, .wordOfTheDay])
        var words = base
        words.dailyWords = ["2026-10-10": .init(id: UUID(), term: "w", translation: nil, context: "", title: "", bookID: UUID())]
        #expect(WidgetSnapshot.changedKinds(from: base, to: words) == [.wordOfTheDay])
    }

    // MARK: - Слово дня

    func word(_ term: String, translation: String? = nil, due: Date? = nil, reviewed: Bool = false) -> WordOfTheDay.Candidate {
        let card = ReviewCard(repetitions: reviewed ? 1 : 0, interval: reviewed ? 6 : 0, due: due,
                              lastReviewedAt: reviewed ? date(1) : nil)
        return WordOfTheDay.Candidate(
            VocabularyWord(term: term, context: "… \(term) …", spineIndex: 0, characterOffset: 0, translation: translation, card: card),
            title: "Книга", bookID: UUID()
        )
    }

    @Test("Слово дня детерминированно: утром и вечером одно, неделя без повторов")
    func wordPlan() {
        let words = (0..<10).map { word("w\($0)", translation: "п\($0)") }
        let morning = WordOfTheDay.plan(words, from: date(10, 8), calendar: calendar)
        let evening = WordOfTheDay.plan(words, from: date(10, 23), calendar: calendar)
        #expect(morning == evening)
        #expect(morning.count == 7)
        #expect(Set(morning.values.map(\.id)).count == 7, "за неделю — без повторов, пока хватает слов")
        #expect(morning.keys.sorted().first == "2026-10-10")
    }

    @Test("Первым — слово, которое пора повторять, с переводом выше слов без перевода")
    func wordPriority() {
        let notDue = word("later", translation: "позже", due: date(20), reviewed: true)
        let bare = word("bare")
        let due = word("due", translation: "пора", due: date(9), reviewed: true)
        let plan = WordOfTheDay.plan([notDue, bare, due], from: date(10), days: 1, calendar: calendar)
        #expect(plan["2026-10-10"]?.term == "due")
        let noTranslation = WordOfTheDay.plan([notDue, bare], from: date(10), days: 1, calendar: calendar)
        #expect(noTranslation["2026-10-10"]?.term == "bare", "срок важнее перевода")
    }

    @Test("Два дня подряд — разные слова, если есть из чего выбрать; одно слово — каждый день")
    func wordNoRepeat() {
        let plan = WordOfTheDay.plan([word("a", translation: "а"), word("b")], from: date(10), days: 6, calendar: calendar)
        let ordered = plan.keys.sorted().map { plan[$0]!.term }
        for (a, b) in zip(ordered, ordered.dropFirst()) { #expect(a != b) }
        let single = WordOfTheDay.plan([word("only")], from: date(10), days: 3, calendar: calendar)
        #expect(single.values.map(\.term) == ["only", "only", "only"])
        #expect(WordOfTheDay.plan([], from: date(10), calendar: calendar).isEmpty)
    }

    @Test("Виджет берёт слово из плана, а после конца плана — по кругу, одно на весь день")
    func wordForDate() {
        let words = (0..<3).map { word("w\($0)", translation: "п") }
        var snapshot = WidgetSnapshot.empty
        #expect(snapshot.word(for: date(10), calendar: calendar) == nil)
        snapshot.dailyWords = WordOfTheDay.plan(words, from: date(10), calendar: calendar)
        #expect(snapshot.word(for: date(11, 22), calendar: calendar) == snapshot.dailyWords?["2026-10-11"])
        let late = snapshot.word(for: date(25, 8), calendar: calendar)
        #expect(late != nil)
        #expect(late == snapshot.word(for: date(25, 23), calendar: calendar))
    }
}
