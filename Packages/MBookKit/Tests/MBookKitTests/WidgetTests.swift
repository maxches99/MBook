import Foundation
import Testing
@testable import MBookLibrary

@Suite("Виджеты: снимок")
struct WidgetTests {
    @Test("Текущая книга — последняя открытая недочитанная; сегодня, серия, цитаты")
    func make() {
        let now = Date(timeIntervalSince1970: 1_790_000_000)
        let finished = ShelfTests.book("Прочитанная", "А", progress: 1, added: 1, opened: now.timeIntervalSince1970 - 60)
        let reading = ShelfTests.book("Читаю", "Б", progress: 0.3, added: 2, opened: now.timeIntervalSince1970 - 3600)
        let session = ReadingSession(bookID: reading.id, startedAt: now.addingTimeInterval(-600), startProgression: 0.2)
        var today = session
        today.activeSeconds = 900
        let quote = Highlight(spineIndex: 0, startOffset: 0, endOffset: 3, text: "Короткая цитата")
        let long = Highlight(spineIndex: 0, startOffset: 0, endOffset: 3, text: String(repeating: "я", count: 500))
        let snapshot = WidgetSnapshot.make(books: [finished, reading], sessions: [today],
                                           highlights: [reading.id: [quote, long]], goalMinutes: 30, now: now)
        #expect(snapshot.current?.title == "Читаю")
        #expect(snapshot.todaySeconds == 900)
        #expect(snapshot.goalFraction == 0.5)
        #expect(snapshot.quotes.map(\.text) == ["Короткая цитата"], "длинные цитаты в виджет не лезут")
        #expect(snapshot.quote(for: now)?.text == "Короткая цитата")
    }

    @Test("Цитата дня одна весь день и меняется назавтра")
    func quoteOfDay() {
        let quotes = (0..<10).map { WidgetSnapshot.Quote(text: "Ц\($0)", note: nil, title: "", author: "", bookID: UUID()) }
        let snapshot = WidgetSnapshot(current: nil, todaySeconds: 0, goalMinutes: 20, streak: 0, quotes: quotes, updatedAt: Date())
        let calendar = Calendar(identifier: .gregorian)
        let morning = calendar.date(from: DateComponents(year: 2026, month: 9, day: 24, hour: 8))!
        let evening = calendar.date(from: DateComponents(year: 2026, month: 9, day: 24, hour: 23))!
        let tomorrow = calendar.date(from: DateComponents(year: 2026, month: 9, day: 25, hour: 8))!
        #expect(snapshot.quote(for: morning, calendar: calendar) == snapshot.quote(for: evening, calendar: calendar))
        #expect(snapshot.quote(for: morning, calendar: calendar) != snapshot.quote(for: tomorrow, calendar: calendar))
    }

    @Test("Снимок пишется только когда изменился")
    func saveOnlyChanges() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("widget-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        var snapshot = WidgetSnapshot(current: nil, todaySeconds: 60, goalMinutes: 20, streak: 1, quotes: [], updatedAt: Date())
        #expect(try snapshot.save(to: directory))
        snapshot.updatedAt = Date().addingTimeInterval(100)
        #expect(try !snapshot.save(to: directory), "поменялось только время — перезагружать виджеты незачем")
        snapshot.todaySeconds = 120
        #expect(try snapshot.save(to: directory))
        #expect(WidgetSnapshot.load(from: directory).todaySeconds == 120)
    }
}
