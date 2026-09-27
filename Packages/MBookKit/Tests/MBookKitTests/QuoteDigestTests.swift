import Foundation
import Testing
@testable import MBookLibrary

@Suite("Подборка цитат дня")
struct QuoteDigestTests {
    static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Moscow")!
        return calendar
    }()

    static func day(_ number: Int, hour: Int = 9) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: 9, day: number, hour: hour))!
    }

    /// Книги по `perBook` цитат, созданных за месяц до сентября.
    static func library(books: Int, perBook: Int, marked: Set<Int> = []) -> [QuoteDigest.Candidate] {
        var result: [QuoteDigest.Candidate] = []
        for book in 0..<books {
            let bookID = UUID()
            for index in 0..<perBook {
                let number = book * perBook + index
                result.append(QuoteDigest.Candidate(
                    id: UUID(), bookID: bookID, isMarked: marked.contains(number),
                    createdAt: calendar.date(from: DateComponents(year: 2026, month: 8, day: 1 + number % 28))!
                ))
            }
        }
        return result
    }

    @Test("Детерминированно по дате: утром и вечером одно и то же, из разных книг")
    func deterministic() {
        let quotes = Self.library(books: 6, perBook: 4)
        let morning = QuoteDigest.select(quotes, history: .init(), on: Self.day(10, hour: 8), calendar: Self.calendar)
        let evening = QuoteDigest.select(quotes, history: .init(), on: Self.day(10, hour: 23), calendar: Self.calendar)
        #expect(morning.count == QuoteDigest.defaultCount)
        #expect(morning == evening)
        #expect(QuoteDigest.select(quotes.reversed(), history: .init(), on: Self.day(10), calendar: Self.calendar) == morning,
                "порядок цитат на входе не важен")
        let books = Set(morning.compactMap { id in quotes.first { $0.id == id }?.bookID })
        #expect(books.count == morning.count, "по одной из книги, пока книг хватает")

        // Одна книга — всё равно пять цитат.
        let single = Self.library(books: 1, perBook: 8)
        #expect(QuoteDigest.select(single, history: .init(), on: Self.day(10), calendar: Self.calendar).count == 5)
    }

    @Test("Записанная подборка дня не меняется, даже если появились новые цитаты")
    func stableDay() {
        var quotes = Self.library(books: 3, perBook: 3)
        var history = QuoteDigest.History()
        let today = QuoteDigest.select(quotes, history: history, on: Self.day(10), calendar: Self.calendar)
        history.record(today, day: QuoteDigest.dayKey(Self.day(10), calendar: Self.calendar))
        quotes += Self.library(books: 2, perBook: 2, marked: [0, 1, 2, 3])
        #expect(QuoteDigest.select(quotes, history: history, on: Self.day(10, hour: 20), calendar: Self.calendar) == today)
    }

    @Test("Без повторов подряд; показанная возвращается не раньше интервала")
    func noRepeats() {
        let quotes = Self.library(books: 4, perBook: 3) // 12 цитат
        let plan = QuoteDigest.plan(quotes, history: .init(), from: Self.day(1), days: 21, calendar: Self.calendar)
        #expect(plan.count == 21)
        for (yesterday, today) in zip(plan, plan.dropFirst()) {
            #expect(Set(yesterday.ids).isDisjoint(with: today.ids), "\(today.day): повтор со вчера")
        }
        // Первые дни: 12 цитат по 5 — неделю никто не повторяется, пока есть не показанные.
        let firstTwo = plan[0].ids + plan[1].ids
        #expect(Set(firstTwo).count == 10)
        // Подборка не пустеет, пока цитат больше, чем вчерашних.
        #expect(plan.allSatisfy { !$0.ids.isEmpty })

        // Маленькая библиотека: три цитаты — через день, но не подряд.
        let few = Self.library(books: 1, perBook: 3)
        let small = QuoteDigest.plan(few, history: .init(), from: Self.day(1), days: 4, calendar: Self.calendar)
        for (yesterday, today) in zip(small, small.dropFirst()) {
            #expect(Set(yesterday.ids).isDisjoint(with: today.ids))
        }
    }

    @Test("Интервалы растут; «реже» — втрое")
    func intervals() {
        #expect(QuoteDigest.interval(timesShown: 0, frequency: .normal) == 0)
        #expect(QuoteDigest.interval(timesShown: 1, frequency: .normal) == 7)
        #expect(QuoteDigest.interval(timesShown: 2, frequency: .normal) == 14)
        #expect(QuoteDigest.interval(timesShown: 3, frequency: .normal) == 30)
        #expect(QuoteDigest.interval(timesShown: 99, frequency: .normal) == 240)
        #expect(QuoteDigest.interval(timesShown: 1, frequency: .less) == 21)
    }

    @Test("«Больше не показывать» — никогда, и из сегодняшней подборки тоже")
    func never() {
        let quotes = Self.library(books: 5, perBook: 2)
        var history = QuoteDigest.History()
        let today = QuoteDigest.select(quotes, history: history, on: Self.day(10), calendar: Self.calendar)
        let key = QuoteDigest.dayKey(Self.day(10), calendar: Self.calendar)
        history.record(today, day: key)
        let banned = today[0]
        history.setFrequency(.never, for: banned)
        #expect(!QuoteDigest.select(quotes, history: history, on: Self.day(10), calendar: Self.calendar).contains(banned))
        let plan = QuoteDigest.plan(quotes, history: history, from: Self.day(11), days: 30, calendar: Self.calendar)
        #expect(!plan.contains { $0.ids.contains(banned) })
    }

    @Test("«Реже»: при равных условиях — позже обычных")
    func less() {
        // Одного возраста — порядок решает только «случай» дня и «реже».
        let created = Self.day(1)
        let quotes = (0..<10).map { _ in QuoteDigest.Candidate(id: UUID(), bookID: UUID(), isMarked: false, createdAt: created) }
        var history = QuoteDigest.History()
        // Обычный порядок первого дня — и та же первая цитата, но «реже».
        let normal = QuoteDigest.select(quotes, history: history, on: Self.day(10), count: 10, calendar: Self.calendar)
        history.setFrequency(.less, for: normal[0])
        let slower = QuoteDigest.select(quotes, history: history, on: Self.day(10), count: 10, calendar: Self.calendar)
        #expect(slower.firstIndex(of: normal[0])! > 0)

        // Показанная «реже» не возвращается через неделю, обычная — возвращается.
        let two = Self.library(books: 2, perBook: 1)
        var h = QuoteDigest.History()
        h.setFrequency(.less, for: two[0].id)
        h.record([two[0].id, two[1].id], day: QuoteDigest.dayKey(Self.day(1), calendar: Self.calendar))
        let week = QuoteDigest.select(two, history: h, on: Self.day(9), count: 1, calendar: Self.calendar)
        #expect(week == [two[1].id])
    }

    @Test("Отмеченные цветом или заметкой — раньше неотмеченных")
    func marked() {
        let quotes = Self.library(books: 10, perBook: 1, marked: [7])
        let picked = QuoteDigest.select(quotes, history: .init(), on: Self.day(10), count: 1, calendar: Self.calendar)
        #expect(picked == [quotes[7].id])
        let highlight = Highlight(spineIndex: 0, startOffset: 0, endOffset: 1, text: "a", color: .green)
        #expect(QuoteDigest.Candidate(highlight, bookID: UUID()).isMarked)
        let plain = Highlight(spineIndex: 0, startOffset: 0, endOffset: 1, text: "a", note: "  ")
        #expect(!QuoteDigest.Candidate(plain, bookID: UUID()).isMarked)
    }

    @Test("История пишется и читается; хранит две недели подборок")
    func history() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("digest-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        var history = QuoteDigest.History()
        for day in 1...20 { history.record([UUID()], day: QuoteDigest.dayKey(Self.day(day), calendar: Self.calendar)) }
        #expect(history.days.count == 14)
        try QuoteDigest.save(history, to: url)
        #expect(QuoteDigest.load(from: url) == history)
    }

    @Test("Виджет берёт цитату дня из подборки, если она есть на этот день")
    func widget() {
        let quote = WidgetSnapshot.Quote(text: "Из подборки", note: nil, title: "", author: "", bookID: UUID())
        let other = WidgetSnapshot.Quote(text: "Старая ротация", note: nil, title: "", author: "", bookID: UUID())
        let key = QuoteDigest.dayKey(Self.day(10), calendar: Self.calendar)
        let snapshot = WidgetSnapshot(current: nil, todaySeconds: 0, goalMinutes: 20, streak: 0, quotes: [other],
                                      daily: [key: quote], updatedAt: Date())
        #expect(snapshot.quote(for: Self.day(10, hour: 22), calendar: Self.calendar)?.text == "Из подборки")
        #expect(snapshot.quote(for: Self.day(11), calendar: Self.calendar)?.text == "Старая ротация")
    }
}
