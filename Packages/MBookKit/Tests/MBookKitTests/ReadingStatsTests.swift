import Foundation
import Testing
@testable import MBookLibrary

@Suite("Статистика чтения")
struct ReadingStatsTests {
    static let book = UUID()
    static let start = Date(timeIntervalSince1970: 1_790_000_000)

    @Test("Время между событиями считается, простой — только до предела")
    func idleCap() {
        var tracker = ReadingTracker(bookID: Self.book, progression: 0.1, now: Self.start)
        tracker.pageTurned(forward: true, characters: 700, progression: 0.11, at: Self.start + 60)
        tracker.pageTurned(forward: true, characters: 650, progression: 0.12, at: Self.start + 110)
        // Отошёл на полчаса и вернулся — засчитывается не больше предела.
        tracker.pageTurned(forward: true, characters: 680, progression: 0.13, at: Self.start + 110 + 1800)
        let session = tracker.session
        #expect(session.activeSeconds == 60 + 50 + ReadingTracker.idleCap)
        #expect(session.pagesForward == 3)
        #expect(session.charactersRead == 2030)
        #expect(session.endProgression == 0.13)
    }

    @Test("Назад — не прочитанная страница, фон — не время чтения")
    func backwardsAndBackground() {
        var tracker = ReadingTracker(bookID: Self.book, progression: 0, now: Self.start)
        tracker.pageTurned(forward: false, characters: 500, progression: 0, at: Self.start + 30)
        tracker.pause(at: Self.start + 40)
        tracker.activity(at: Self.start + 3000)   // событие в фоне не засчитывается
        tracker.resume(at: Self.start + 5000)
        tracker.pageTurned(forward: true, characters: 500, progression: 0.01, at: Self.start + 5045)
        #expect(tracker.session.activeSeconds == 40 + 45)
        #expect(tracker.session.pagesForward == 1)
    }

    static func session(daysAgo: Int, minutes: Double, now: Date, pages: Int = 10, characters: Int = 7000) -> ReadingSession {
        let date = Calendar.current.date(byAdding: .day, value: -daysAgo, to: now)!
        return ReadingSession(bookID: Self.book, startedAt: date, activeSeconds: minutes * 60,
                              pagesForward: pages, charactersRead: characters)
    }

    @Test("Дни за неделю и серия")
    func daysAndStreak() {
        let now = Calendar.current.date(bySettingHour: 12, minute: 0, second: 0, of: Self.start)!
        let sessions = [
            Self.session(daysAgo: 0, minutes: 10, now: now),
            Self.session(daysAgo: 0, minutes: 5, now: now),
            Self.session(daysAgo: 1, minutes: 20, now: now),
            Self.session(daysAgo: 2, minutes: 3, now: now),
            Self.session(daysAgo: 4, minutes: 30, now: now),
        ]
        let days = ReadingStats.days(sessions, count: 7, now: now)
        #expect(days.count == 7)
        #expect(days.last?.seconds == Double(15 * 60))
        #expect(days.map(\.seconds).reduce(0, +) == 68 * 60)
        #expect(ReadingStats.streak(sessions, now: now) == 3)

        // Сегодня ещё не читали — серия со вчерашнего дня не обрывается.
        #expect(ReadingStats.streak(Array(sessions.dropFirst(2)), now: now) == 2)
        #expect(ReadingStats.streak([], now: now) == 0)
    }

    @Test("Темп не портят пролистанные главы и короткие сессии")
    func pace() {
        let now = Self.start
        let reading = Self.session(daysAgo: 0, minutes: 10, now: now, pages: 10, characters: 6000)
        let skimming = Self.session(daysAgo: 0, minutes: 1, now: now, pages: 40, characters: 28000)
        let tiny = Self.session(daysAgo: 0, minutes: 0.5, now: now, pages: 3, characters: 2000)
        #expect(ReadingStats.charactersPerSecond([reading, skimming, tiny]) == 10)
        #expect(ReadingStats.charactersPerSecond([skimming, tiny]) == nil)
    }

    @Test("Длительность по-человечески")
    func duration() {
        #expect(ReadingStats.duration(20) == "меньше минуты")
        #expect(ReadingStats.duration(12 * 60) == "12 мин")
        #expect(ReadingStats.duration(65 * 60) == "1 ч 5 мин")
        #expect(ReadingStats.duration(120 * 60) == "2 ч")
    }

    @Test("Сессии сохраняются; пустая не пишется")
    func persistence() async {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("stats-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LibraryStore(root: root)
        var session = ReadingSession(bookID: Self.book, startedAt: Self.start, activeSeconds: 5)
        await store.record(session)
        #expect(await store.readingSessions().isEmpty)
        session.activeSeconds = 90
        session.pagesForward = 2
        await store.record(session)
        session.activeSeconds = 120
        await store.record(session)
        #expect(await LibraryStore(root: root).readingSessions().map(\.activeSeconds) == [120])
    }
}
