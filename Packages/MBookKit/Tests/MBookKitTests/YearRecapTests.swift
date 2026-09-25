import Foundation
import Testing
@testable import MBookLibrary
@testable import MBookSharedUI

@Suite("Итоги года")
struct YearRecapTests {
    static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Moscow")!
        return calendar
    }()

    static func date(_ month: Int, _ day: Int, year: Int = 2026) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: 20))!
    }

    static func session(_ book: UUID, _ date: Date, minutes: Double, end: Double = 0.5) -> ReadingSession {
        ReadingSession(bookID: book, startedAt: date, endedAt: date.addingTimeInterval(minutes * 60),
                       activeSeconds: minutes * 60, pagesForward: Int(minutes), endProgression: end)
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
        #expect(recap.totalSeconds == 180 * 60, "прошлый год не считается")
        #expect(recap.bestMonth == 2, "март")
        #expect(abs((recap.longestDay?.seconds ?? 0) - 5400) < 0.001)
        #expect(recap.longestStreak == 3, "8, 9 и 10 марта")
        #expect(recap.topBook?.book.title == "Отмеченная")
        #expect(recap.topAuthors.first?.name == "Анна Ахматова" && recap.topAuthors.first?.books == 2)
        #expect(recap.quotes.first?.text == "Мне голос был")
    }

    @Test("Карточка итогов рисуется картинкой")
    @MainActor
    func shareCard() throws {
        let recap = YearRecap.make(year: 2026, books: [], sessions: [], highlights: [:], goal: 12)
        let url = try #require(YearRecapView.renderShareCard(recap))
        #expect(FileManager.default.fileExists(atPath: url.path))
    }
}
