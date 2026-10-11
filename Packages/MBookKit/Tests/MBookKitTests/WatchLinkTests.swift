import Foundation
import Testing
@testable import MBookLibrary
@testable import MBookReader
@testable import MBookWatchLink

@Suite("Часы: снимок, сообщения, подписи, смарт-стопка")
struct WatchLinkTests {
    let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Moscow")!
        return calendar
    }()

    func date(_ day: Int, _ hour: Int = 10, _ minute: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: 10, day: day, hour: hour, minute: minute))!
    }

    func playback(playing: Bool = true, position: Double? = 100, at: Date) -> WatchSnapshot.Playback {
        WatchSnapshot.Playback(kind: .audiobook, bookID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!,
                               title: "Книга", author: "Автор", chapter: "Глава 1", isPlaying: playing,
                               position: position, duration: 1000, rate: 1.5, rates: [1, 1.5], asOf: at)
    }

    func word(_ term: String) -> WatchSnapshot.Word {
        WatchSnapshot.Word(id: UUID(), term: term, translation: "перевод", context: "A \(term).", title: "Книга")
    }

    // MARK: - Сообщения

    @Test("Снимок, команда и ответ проходят через словарь WatchConnectivity без потерь")
    func roundTrip() throws {
        let snapshot = WatchSnapshot(
            playback: playback(at: date(11)),
            reading: .init(title: "Книга", progression: 0.42, secondsLeft: 1500, todaySeconds: 600, goalMinutes: 30,
                           streak: 4, day: "2026-10-11"),
            picks: [.init(day: "2026-10-11", word: word("serendipity"), quote: .init(text: "Цитата", title: "Книга", author: "Автор"))],
            updatedAt: date(11)
        )
        let messages: [WatchMessage] = [
            .snapshot(snapshot),
            .command(.togglePlay), .command(.skip(forward: false)), .command(.chapter(forward: true)),
            .command(.setRate(1.25)), .command(.sleep(.minutes(30))), .command(.sleep(.endOfChapter)),
            .command(.sleep(.off)), .command(.refresh),
            .answer(WatchAnswer(wordID: UUID(), remembered: true, at: date(11))),
        ]
        for message in messages {
            let dictionary = try message.encoded()
            // Только plist-типы: иначе WatchConnectivity откажется отправлять.
            #expect(PropertyListSerialization.propertyList(dictionary, isValidFor: .binary))
            #expect(WatchMessage.decode(dictionary) == message)
        }
    }

    @Test("Чужая версия, чужой вид и испорченное тело — nil, а не падение")
    func rejectsForeign() throws {
        var dictionary = try WatchMessage.command(.togglePlay).encoded()
        dictionary["v"] = WatchMessage.version + 1
        #expect(WatchMessage.decode(dictionary) == nil)
        #expect(WatchMessage.decode(["v": WatchMessage.version, "kind": "command", "body": Data("{}".utf8)]) == nil)
        #expect(WatchMessage.decode(["v": WatchMessage.version, "kind": "other", "body": Data()]) == nil)
        #expect(WatchMessage.decode([:]) == nil)
    }

    @Test("Снимок не влезает — сначала уходит обложка, потом дальние дни")
    func fitted() throws {
        var snapshot = WatchSnapshot(playback: playback(at: date(11)), updatedAt: date(11))
        snapshot.playback?.cover = Data(repeating: 7, count: 30_000)
        snapshot.picks = (11...13).map { .init(day: "2026-10-\($0)", word: word(String(repeating: "x", count: 3_000))) }
        let small = try #require(WatchMessage.decode(try WatchMessage.fitted(snapshot, limit: 20_000)))
        guard case .snapshot(let fitted) = small else { Issue.record("не снимок"); return }
        #expect(fitted.playback?.cover == nil)
        #expect(fitted.picks.count == 3)
        let tiny = try #require(WatchMessage.decode(try WatchMessage.fitted(snapshot, limit: 5_000)))
        guard case .snapshot(let cut) = tiny else { Issue.record("не снимок"); return }
        #expect(cut.picks.map(\.day) == ["2026-10-11"])
        // Влезает — ничего не трогаем.
        let whole = try #require(WatchMessage.decode(try WatchMessage.fitted(snapshot, limit: 1_000_000)))
        #expect(whole == .snapshot(snapshot))
    }

    // MARK: - Проигрыватель

    @Test("Место досчитывается по времени и скорости, на паузе стоит, дальше конца не уходит")
    func extrapolates() {
        let start = date(11)
        let playing = playback(at: start)
        #expect(playing.position(at: start.addingTimeInterval(10)) == 115)
        #expect(playing.position(at: start.addingTimeInterval(10_000)) == 1000)
        #expect(playback(playing: false, at: start).position(at: start.addingTimeInterval(10)) == 100)
        #expect(playback(position: nil, at: start).position(at: start) == nil)
    }

    @Test("Тиканье времени — не повод слать снимок, перемотка и пауза — повод")
    func noticeable() {
        let start = date(11)
        let old = playback(at: start)
        var ticked = old
        ticked.asOf = start.addingTimeInterval(20)
        ticked.position = 130
        #expect(!ticked.differsNoticeably(from: old))
        var seeked = ticked
        seeked.position = 400
        #expect(seeked.differsNoticeably(from: old))
        var paused = ticked
        paused.isPlaying = false
        #expect(paused.differsNoticeably(from: old))
        var chapter = ticked
        chapter.chapter = "Глава 2"
        #expect(chapter.differsNoticeably(from: old))
        #expect(old.differsNoticeably(from: nil))

        let snapshot = WatchSnapshot(playback: old, updatedAt: start)
        var later = WatchSnapshot(playback: ticked, updatedAt: start.addingTimeInterval(20))
        #expect(!later.differsNoticeably(from: snapshot))
        later.playback = nil
        #expect(later.differsNoticeably(from: snapshot))
        later.reading.todaySeconds = 60
        #expect(later.complicationsDiffer(from: snapshot))
        #expect(WatchSnapshot.empty.differsNoticeably(from: nil))
    }

    @Test("Таймер сна с часов — тот же таймер, что в меню iPhone")
    func sleepRequest() {
        #expect(WatchCommand.SleepRequest.minutes(45).timer == .minutes(45))
        #expect(WatchCommand.SleepRequest.endOfChapter.timer == .endOfChapter)
        #expect(WatchCommand.SleepRequest.off.timer == nil)
    }

    @MainActor
    @Test("Пульт командует тем, кто заиграл последним; закрытый — больше никем")
    func center() {
        final class Fake: PlaybackRemote {
            var commands: [WatchCommand] = []
            var remoteState: WatchSnapshot.Playback? { nil }
            func perform(_ command: WatchCommand) { commands.append(command) }
        }
        let center = PlaybackCenter()
        var changes = 0
        center.onChange = { changes += 1 }
        let first = Fake(), second = Fake()
        #expect(!center.perform(.togglePlay))
        center.activate(first)
        center.activate(second)
        center.changed(first) // не он играет — молчим
        #expect(center.perform(.skip(forward: true)))
        #expect(second.commands == [.skip(forward: true)] && first.commands.isEmpty)
        center.resign(first) // не он — ничего
        #expect(center.current === second)
        center.resign(second)
        #expect(center.current == nil)
        #expect(changes == 3)
    }

    // MARK: - Сборка из снимка виджетов

    @Test("Снимок для часов: книга, цель, серия и выбор дня — из снимка виджетов")
    func makeFromWidget() throws {
        let bookID = UUID()
        let wordA = WidgetSnapshot.Word(id: UUID(), term: "alpha", translation: "альфа", context: "Alpha.", title: "Книга", bookID: bookID)
        let wordB = WidgetSnapshot.Word(id: UUID(), term: "beta", translation: nil, context: "Beta.", title: "Книга", bookID: bookID)
        let quote = WidgetSnapshot.Quote(text: "Цитата", note: nil, title: "Книга", author: "Автор", bookID: bookID)
        let widget = WidgetSnapshot(
            current: WidgetSnapshot.Book(id: bookID, title: "Книга", author: "Автор", progression: 0.42, coverFile: nil, secondsLeft: 1500),
            todaySeconds: 900, goalMinutes: 30, streak: 6, quotes: [quote],
            dailyWords: ["2026-10-11": wordA, "2026-10-12": wordB], updatedAt: date(11, 9)
        )
        let snapshot = WatchSnapshot.make(widget: widget, playback: nil, now: date(11, 22), calendar: calendar)
        #expect(snapshot.reading == .init(bookID: bookID, title: "Книга", author: "Автор", progression: 0.42, secondsLeft: 1500,
                                          todaySeconds: 900, goalMinutes: 30, streak: 6, day: "2026-10-11"))
        #expect(snapshot.picks.map(\.day) == ["2026-10-11", "2026-10-12", "2026-10-13"])
        #expect(snapshot.picks[0].word?.term == "alpha")
        #expect(snapshot.picks[1].word?.term == "beta")
        #expect(snapshot.picks.allSatisfy { $0.quote?.text == "Цитата" })
        #expect(snapshot.pick(for: date(12, 1), calendar: calendar)?.word?.term == "beta")
        // iPhone неделю молчал — последний известный день, а не пусто.
        #expect(snapshot.pick(for: date(20), calendar: calendar)?.day == "2026-10-13")
    }

    // MARK: - Подписи

    @Test("Минуты сегодня — ноль, если снимок вчерашний; серия жива день, потом обнуляется")
    func dayRollover() {
        let reading = WatchSnapshot.Reading(todaySeconds: 1200, goalMinutes: 20, streak: 3, day: "2026-10-11")
        #expect(reading.todaySeconds(at: date(11, 23), calendar: calendar) == 1200)
        #expect(reading.todaySeconds(at: date(12, 0, 5), calendar: calendar) == 0)
        #expect(reading.streak(at: date(12), calendar: calendar) == 3)
        #expect(reading.streak(at: date(13), calendar: calendar) == 0)
        #expect(WatchGlance(reading, at: date(11), calendar: calendar).isGoalReached)
        #expect(!WatchGlance(reading, at: date(12), calendar: calendar).isGoalReached)
    }

    @Test("«42 % · ~25 мин до конца», без оценки — только проценты")
    func progressLine() {
        let reading = WatchSnapshot.Reading(title: "Книга", progression: 0.42, secondsLeft: 1500, todaySeconds: 0, day: nil)
        let glance = WatchGlance(reading, calendar: calendar)
        #expect(glance.percent == 42)
        #expect(glance.progressLine == "42 % · ~25 мин до конца")
        #expect(WatchGlance(.init(title: "Книга", progression: 0.5, secondsLeft: 3 * 3600 + 300), calendar: calendar).leftText == "~3 ч 5 мин до конца")
        #expect(WatchGlance(.init(title: "Книга", progression: 0.99, secondsLeft: 20), calendar: calendar).leftText == "меньше минуты до конца")
        #expect(WatchGlance(.init(title: "Книга", progression: 0.1), calendar: calendar).progressLine == "10 %")
        #expect(WatchGlance(.init(todaySeconds: 18 * 60, goalMinutes: 30), calendar: calendar).goalText == "18 из 30 мин")
        #expect(WatchGlance(.init(), calendar: calendar).inlineBook == "Цель: 0/20 мин")
    }

    // MARK: - Смарт-стопка

    @Test("Цель: вечером без цели — выше, серия под угрозой — выше всего, набрана — внизу")
    func readingRelevance() {
        func snapshot(_ minutes: Double, streak: Int) -> WatchSnapshot {
            WatchSnapshot(reading: .init(title: "Книга", todaySeconds: minutes * 60, goalMinutes: 30, streak: streak, day: "2026-10-11"),
                          updatedAt: date(11))
        }
        #expect(WatchRelevance.reading(snapshot(30, streak: 2), at: date(11, 21), calendar: calendar) == 0.1)
        #expect(WatchRelevance.reading(snapshot(0, streak: 2), at: date(11, 21), calendar: calendar) == 1)
        #expect(WatchRelevance.reading(snapshot(10, streak: 2), at: date(11, 19), calendar: calendar) == 0.7)
        #expect(WatchRelevance.reading(snapshot(10, streak: 2), at: date(11, 10), calendar: calendar) == 0.3)
    }

    @Test("Слово: утром без ответа — заметно, с ответом и без слова — нет")
    func wordRelevance() {
        let snapshot = WatchSnapshot(picks: [.init(day: "2026-10-11", word: word("alpha"))], updatedAt: date(11))
        #expect(WatchRelevance.word(snapshot, answered: false, at: date(11, 8), calendar: calendar) == 0.7)
        #expect(WatchRelevance.word(snapshot, answered: false, at: date(11, 15), calendar: calendar) == 0.25)
        #expect(WatchRelevance.word(snapshot, answered: true, at: date(11, 8), calendar: calendar) == 0.05)
        #expect(WatchRelevance.word(.empty, answered: false, at: date(11, 8), calendar: calendar) == 0)
    }

    @Test("Таймлайн: сейчас, потом 18, 20, полночь и утро следующих дней — по возрастанию")
    func timeline() {
        let points = WatchRelevance.timeline(from: date(11, 12, 30), days: 1, calendar: calendar)
        let hours = points.map { calendar.dateComponents([.day, .hour, .minute], from: $0) }.map { "\($0.day!) \($0.hour!):\($0.minute!)" }
        #expect(hours == ["11 12:30", "11 18:0", "11 20:0", "12 0:0", "12 7:0", "12 11:0", "12 18:0", "12 20:0"])
    }
}
