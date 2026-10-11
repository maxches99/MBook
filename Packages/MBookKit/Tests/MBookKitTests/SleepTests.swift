import Foundation
import Testing
@testable import MBookDomain
@testable import MBookReader
@testable import MBookWatchLink

@Suite("Где я уснул: детектор, след, откат, предложения")
@MainActor
struct SleepTests {
    let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Moscow")!
        return calendar
    }()

    func date(_ hour: Int, _ minute: Int = 0, _ second: Int = 0, day: Int = 10) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: 10, day: day, hour: hour, minute: minute, second: second))!
    }

    func detector(at start: Date, kind: SleepPlaybackKind = .audiobook, motion: Bool = true,
                  sensitivity: SleepSensitivity = .normal) -> SleepDetector {
        SleepDetector(sensitivity: sensitivity, kind: kind, startedAt: start, hasMotion: motion)
    }

    func point(_ at: Date, seconds: Double, chapter: String? = "Глава 1") -> SleepCheckpoint {
        SleepCheckpoint(at: at, locator: .audio(seconds: seconds, duration: 36_000), chapter: chapter)
    }

    let subject = SleepSubject(bookID: UUID(uuidString: "00000000-0000-0000-0000-0000000000AA")!, title: "Книга", kind: .audiobook)

    // MARK: - Детектор

    @Test("Ночью: 15 минут без касаний и движения — уснул с последнего касания")
    func nightQuiet() {
        var detector = detector(at: date(23, 0))
        detector.record(.interaction(date(23, 10)))
        #expect(detector.verdict(at: date(23, 24), timerIsSet: false, calendar: calendar) == nil)
        let estimate = detector.verdict(at: date(23, 25), timerIsSet: false, calendar: calendar)
        #expect(estimate == SleepEstimate(onset: date(23, 10), source: .motion))
    }

    @Test("Днём без таймера телефон сам не решает; с таймером — раньше, на четверть")
    func dayNeedsTimer() {
        let detector = detector(at: date(14, 0))
        #expect(detector.verdict(at: date(15, 30), timerIsSet: false, calendar: calendar) == nil)
        #expect(detector.verdict(at: date(14, 11), timerIsSet: true, calendar: calendar) == nil)
        #expect(detector.verdict(at: date(14, 11, 15), timerIsSet: true, calendar: calendar)?.onset == date(14, 0))
    }

    @Test("Телефон двигался — тишина заново; дрожь ниже порога не в счёт")
    func phoneMotion() {
        var detector = detector(at: date(23, 0))
        detector.record(.phoneMotion(date(23, 5), 0.01))
        #expect(detector.verdict(at: date(23, 15), timerIsSet: false, calendar: calendar)?.onset == date(23, 0))
        detector.record(.phoneMotion(date(23, 12), 0.3))
        #expect(detector.verdict(at: date(23, 20), timerIsSet: false, calendar: calendar) == nil)
        #expect(detector.verdict(at: date(23, 27), timerIsSet: false, calendar: calendar)?.onset == date(23, 12))
    }

    @Test("Без датчика движения (Mac) — дольше и честно «без вас»; автолистанию — в полтора раза дольше")
    func fewerSignals() {
        let mac = detector(at: date(23, 0), motion: false)
        #expect(mac.requiredQuiet(timerIsSet: false) == 15 * 60 * 1.25)
        #expect(mac.verdict(at: date(23, 15), timerIsSet: false, calendar: calendar) == nil)
        #expect(mac.verdict(at: date(23, 19), timerIsSet: false, calendar: calendar)?.source == .inactivity)
        let pages = detector(at: date(23, 0), kind: .autoPage)
        #expect(pages.requiredQuiet(timerIsSet: false) == 15 * 60 * 1.5)
        #expect(SleepSensitivity.gentle.quietMinutes > SleepSensitivity.normal.quietMinutes)
        #expect(SleepSensitivity.keen.quietMinutes < SleepSensitivity.normal.quietMinutes)
    }

    @Test("Ночь — с 21 до 7")
    func night() {
        #expect(SleepDetector.isNight(date(21, 0), calendar: calendar))
        #expect(SleepDetector.isNight(date(3, 0), calendar: calendar))
        #expect(!SleepDetector.isNight(date(7, 0), calendar: calendar))
        #expect(!SleepDetector.isNight(date(20, 59), calendar: calendar))
    }

    @Test("Часы на связи: рука двигается — не спит, что бы ни думал телефон")
    func wristMoving() {
        var detector = detector(at: date(23, 0))
        for minute in 1...30 {
            detector.record(.wrist(WatchSleepSample(at: date(23, minute), movement: minute == 30 ? 0.2 : 0)))
        }
        #expect(detector.verdict(at: date(23, 30, 30), timerIsSet: false, calendar: calendar) == nil)
    }

    @Test("Рука замерла — уснул с последней минуты движения; пульс упал — раньше, и днём тоже")
    func wristStill() {
        var detector = detector(at: date(23, 0))
        detector.record(.wrist(WatchSleepSample(at: date(23, 1), movement: 0.3)))
        for minute in 2...16 { detector.record(.wrist(WatchSleepSample(at: date(23, minute), movement: 0.005))) }
        #expect(detector.verdict(at: date(23, 15), timerIsSet: false, calendar: calendar) == nil)
        #expect(detector.verdict(at: date(23, 16), timerIsSet: false, calendar: calendar) == SleepEstimate(onset: date(23, 1), source: .watch))

        var nap = self.detector(at: date(14, 0))
        for minute in 1...20 {
            nap.record(.wrist(WatchSleepSample(at: date(14, minute), movement: minute == 10 ? 0.3 : 0, heartRate: minute <= 10 ? 70 : 60)))
        }
        #expect(nap.heartRateDropped)
        // Девять минут неподвижности после 14:10 — меньше 15, но пульс упал: 0,6 от порога.
        #expect(nap.verdict(at: date(14, 19), timerIsSet: false, calendar: calendar)?.source == .watch)
    }

    @Test("Часы замолчали — решает телефон")
    func wristStale() {
        var detector = detector(at: date(23, 0))
        detector.record(.wrist(WatchSleepSample(at: date(23, 2), movement: 0.5)))
        #expect(detector.verdict(at: date(23, 20), timerIsSet: false, calendar: calendar)?.source == .motion)
    }

    // MARK: - След и откат

    @Test("Точки — не чаще раза в 30 секунд; пауза пишется всегда; та же точка — нет")
    func trailInterval() {
        var trail = SleepTrail()
        let result1 = trail.record(point(date(23, 0), seconds: 0))
        #expect(result1)
        let result2 = trail.record(point(date(23, 0, 10), seconds: 10))
        #expect(!result2)
        let result3 = trail.record(point(date(23, 0, 30), seconds: 30))
        #expect(result3)
        let result4 = trail.record(point(date(23, 1, 30), seconds: 30))
        #expect(!result4)
        let result5 = trail.record(point(date(23, 0, 40), seconds: 40), force: true)
        #expect(result5)
        #expect(trail.points.count == 3)
    }

    @Test("Откат — к последней точке не позже засыпания минус две минуты; раньше начала — к первой")
    func rewind() {
        var trail = SleepTrail()
        for step in 0..<40 { trail.record(point(date(23, 0).addingTimeInterval(Double(step) * 30), seconds: Double(step) * 30)) }
        let back = trail.rewindPoint(onset: date(23, 10))
        #expect(back?.at == date(23, 8))
        #expect(back?.locator.audioSeconds == 480)
        #expect(trail.rewindPoint(onset: date(22, 0))?.at == date(23, 0))
        #expect(SleepTrail().rewindPoint(onset: date(23, 0)) == nil)
    }

    @Test("Длинная ночь прореживается в начале, конец — целиком")
    func thinning() {
        var trail = SleepTrail()
        for step in 0..<(SleepTrail.limit + 1) {
            trail.record(point(date(20, 0).addingTimeInterval(Double(step) * 30), seconds: Double(step)))
        }
        #expect(trail.points.count < SleepTrail.limit)
        #expect(trail.points.first?.at == date(20, 0))
        let last = trail.points.suffix(10).map(\.at)
        #expect(zip(last, last.dropFirst()).allSatisfy { $1.timeIntervalSince($0) == 30 })
        #expect(trail.compacted(to: 100).points.count <= 100)
    }

    // MARK: - Прослушивание

    func session(at start: Date) -> SleepSession {
        SleepSession(subject: subject, sensitivity: .normal, startedAt: start, hasMotion: true)
    }

    /// Такты раз в 30 секунд от `from` до `to`, место идёт вместе со временем.
    func run(_ session: inout SleepSession, from: Date, to: Date, start: Date, timer: Bool = false) -> [SleepSession.Action] {
        var actions: [SleepSession.Action] = []
        var at = from
        while at <= to {
            if let action = session.tick(at: at, checkpoint: point(at, seconds: at.timeIntervalSince(start)),
                                         timerIsSet: timer, calendar: calendar) {
                actions.append(action)
            }
            at = at.addingTimeInterval(30)
        }
        return actions
    }

    @Test("Уснул — предложение с откатом от засыпания, дальше точка «докуда ушла» растёт")
    func fallsAsleep() throws {
        let start = date(23, 0)
        var session = session(at: start)
        _ = session.record(.interaction(date(23, 5)))
        let actions = run(&session, from: start, to: date(23, 40), start: start)
        guard case .fellAsleep(let offer)? = actions.first(where: { if case .fellAsleep = $0 { true } else { false } }) else {
            Issue.record("засыпания нет")
            return
        }
        #expect(offer.estimate == SleepEstimate(onset: date(23, 5), source: .motion))
        #expect(offer.back.at == date(23, 3))
        #expect(offer.back.locator.audioSeconds == 180)
        let final = try #require(session.offer)
        #expect(final.reached.at == date(23, 40))
        #expect(final.lostSeconds == 37 * 60)
        #expect(final.isWorthOffering)
    }

    @Test("Нажал кнопку вскоре после решения — ложная тревога; позже — проснулся, книгу дальше не тянем")
    func wakes() {
        let start = date(23, 0)
        var early = session(at: start)
        _ = run(&early, from: start, to: date(23, 16), start: start)
        let id = early.offer?.id
        #expect(id != nil)
        let result6 = early.record(.interaction(date(23, 18))) == .withdraw(id!)
        #expect(result6)
        #expect(early.offer == nil)

        var late = session(at: start)
        _ = run(&late, from: start, to: date(23, 16), start: start)
        let result7 = late.record(.interaction(date(23, 40)))
        #expect(result7 == nil)
        #expect(late.woke)
        let reached = late.offer?.reached
        _ = run(&late, from: date(23, 41), to: date(23, 50), start: start)
        #expect(late.offer?.reached == reached)
        // Движение после решения — ворочаются во сне, это не пробуждение.
        var turning = session(at: start)
        _ = run(&turning, from: start, to: date(23, 16), start: start)
        let result8 = turning.record(.phoneMotion(date(23, 17), 0.5))
        #expect(result8 == nil)
        #expect(!turning.woke)
    }

    @Test("Таймер сна остановил после долгой тишины — тоже предложение; после короткой или без таймера — нет")
    func timerFinish() {
        let start = date(14, 0)
        var quiet = session(at: start)
        // Днём без таймера в такт детектор молчит: до 14:07 тишина меньше 11¼ минуты с таймером.
        _ = run(&quiet, from: start, to: date(14, 7), start: start, timer: true)
        let action = quiet.finish(at: date(14, 7), checkpoint: point(date(14, 7), seconds: 420), byTimer: true)
        if case .fellAsleep(let offer)? = action {
            #expect(offer.estimate.onset == start)
            #expect(offer.reached.locator.audioSeconds == 420)
        } else {
            Issue.record("нет предложения после таймера")
        }

        var short = session(at: start)
        _ = run(&short, from: start, to: date(14, 3), start: start, timer: true)
        let result9 = short.finish(at: date(14, 3), checkpoint: point(date(14, 3), seconds: 180), byTimer: true)
        #expect(result9 == nil)

        var paused = session(at: start)
        _ = run(&paused, from: start, to: date(14, 7), start: start)
        let result10 = paused.finish(at: date(14, 7), checkpoint: point(date(14, 7), seconds: 420), byTimer: false)
        #expect(result10 == nil)
        #expect(paused.unresolved(endedAt: date(14, 7))?.trail.points.count ?? 0 >= 2)
    }

    // MARK: - «Здоровье»

    @Test("Сон из «Здоровья»: первая стадия сна в прослушивании; «в кровати» и «не спит» — не сон")
    func healthOnset() {
        let start = date(23, 0), end = date(1, 0, day: 11)
        let intervals = [
            SleepHealthMath.Interval(start: date(22, 30), end: date(23, 50), isAsleep: false),
            SleepHealthMath.Interval(start: date(23, 20), end: date(23, 50), isAsleep: true),
            SleepHealthMath.Interval(start: date(23, 50), end: date(23, 55), isAsleep: false),
            SleepHealthMath.Interval(start: date(23, 55), end: date(6, 0, day: 11), isAsleep: true),
        ]
        #expect(SleepHealthMath.onset(in: intervals, from: start, to: end) == date(23, 20))
        // Уже спал за пять минут до начала — засыпание с начала прослушивания.
        let early = [SleepHealthMath.Interval(start: date(22, 55), end: date(6, 0, day: 11), isAsleep: true)]
        #expect(SleepHealthMath.onset(in: early, from: start, to: end) == start)
        // Спал ещё днём — не про это прослушивание.
        let nap = [SleepHealthMath.Interval(start: date(14, 0), end: date(15, 0), isAsleep: true)]
        #expect(SleepHealthMath.onset(in: nap, from: start, to: end) == nil)
    }

    @Test("Уточнение по «Здоровью» пересчитывает точку возврата по следу")
    func refine() throws {
        let start = date(23, 0)
        var session = session(at: start)
        _ = run(&session, from: start, to: date(23, 40), start: start)
        let offer = try #require(session.offer)
        let refined = offer.refined(with: SleepEstimate(onset: date(23, 30), source: .health))
        #expect(refined.estimate.source == .health)
        #expect(refined.back.at == date(23, 28))
        #expect(refined.reached == offer.reached)
    }

    @Test("Прослушивание без решения: «Здоровье» знает засыпание — предложение; уснул под самый конец — нет")
    func unresolvedOffer() throws {
        let start = date(23, 0)
        var session = session(at: start)
        _ = session.record(.phoneMotion(date(23, 5), 1))
        _ = run(&session, from: start, to: date(23, 18), start: start)
        _ = session.record(.interaction(date(23, 18)))
        _ = session.finish(at: date(23, 30), checkpoint: point(date(23, 30), seconds: 1800), byTimer: false)
        let unresolved = try #require(session.unresolved(endedAt: date(23, 30)))
        let offer = try #require(unresolved.offer(onset: date(23, 12), now: date(7, 0, day: 11)))
        #expect(offer.estimate.source == .health)
        #expect(offer.back.at == date(23, 10))
        #expect(offer.reached.locator.audioSeconds == 1800)
        #expect(unresolved.offer(onset: date(23, 29), now: date(7, 0, day: 11)) == nil)
    }

    // MARK: - Хранение, пауза, подписи

    @Test("Новое предложение вытесняет прежнее той же книги, просроченное и пустое не показываются")
    func ledger() throws {
        let start = date(23, 0)
        var session = session(at: start)
        _ = run(&session, from: start, to: date(23, 40), start: start)
        var offer = try #require(session.offer)
        var ledger = SleepLedger()
        ledger.insert(offer, now: date(23, 40))
        var newer = offer
        newer.id = UUID()
        newer.createdAt = date(23, 50)
        ledger.insert(newer, now: date(23, 50))
        #expect(ledger.offers.map(\.id) == [newer.id])
        #expect(ledger.offer(for: subject.bookID, now: date(8, 0, day: 11))?.id == newer.id)
        #expect(ledger.offer(for: subject.bookID, now: date(12, 0, day: 12)) == nil)
        offer.reached = offer.back
        #expect(!offer.isWorthOffering)
    }

    @Test("Пауза: «Если уверены» — по часам или с таймером сна")
    func pauseMode() {
        #expect(!SleepPauseMode.never.shouldPause(source: .watch, timerIsSet: true))
        #expect(SleepPauseMode.always.shouldPause(source: .inactivity, timerIsSet: false))
        #expect(SleepPauseMode.confident.shouldPause(source: .watch, timerIsSet: false))
        #expect(SleepPauseMode.confident.shouldPause(source: .motion, timerIsSet: true))
        #expect(!SleepPauseMode.confident.shouldPause(source: .motion, timerIsSet: false))
    }

    @Test("Подписи: «уснули» — по датчикам, «без вас» — по бездействию; главы или сколько ушло")
    func text() throws {
        let start = date(23, 0)
        var session = session(at: start)
        _ = run(&session, from: start, to: date(23, 40), start: start)
        var offer = try #require(session.offer)
        #expect(SleepOfferText.headline(offer, calendar: calendar).hasPrefix("Вы уснули около"))
        #expect(SleepOfferText.detail(offer).hasPrefix("Книга ушла дальше на"))
        offer.reached.chapter = "Глава 3"
        #expect(SleepOfferText.detail(offer) == "На «Глава 1» — книга ушла до «Глава 3»")
        offer.estimate.source = .inactivity
        #expect(SleepOfferText.headline(offer, calendar: calendar).hasPrefix("Без вас с"))
        #expect(SleepOfferText.shelfHeadline(offer, calendar: calendar).contains("«Книга»"))
    }

    // MARK: - Часы

    @Test("Минуты с запястья проходят через словарь WatchConnectivity; старый снимок — без флага")
    func watchMessage() throws {
        let samples = [WatchSleepSample(at: date(23, 1), movement: 0.01, heartRate: 58), WatchSleepSample(at: date(23, 2), movement: 0.3)]
        let dictionary = try WatchMessage.sleep(samples).encoded()
        #expect(PropertyListSerialization.propertyList(dictionary, isValidFor: .binary))
        #expect(WatchMessage.decode(dictionary) == .sleep(samples))
        #expect(!samples[0].isMoving && samples[1].isMoving)

        let playback = WatchSnapshot.Playback(kind: .audiobook, bookID: UUID(), title: "К", author: "А", isPlaying: true,
                                              asOf: date(23, 0), detectsSleep: true)
        var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(playback)) as! [String: Any]
        #expect(json["detectsSleep"] as? Bool == true)
        json["detectsSleep"] = nil
        let old = try JSONDecoder().decode(WatchSnapshot.Playback.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(old.detectsSleep == nil)
    }

    @Test("Счётчик руки: рывки — доля замеров, покой — ноль, пустая минута — nil")
    func wristMeter() {
        var meter = WristMotionMeter()
        let result11 = meter.flush()
        #expect(result11 == nil)
        for _ in 0..<11 { meter.add(x: 0, y: 0, z: -1) }
        let result12 = meter.flush()
        #expect(result12 == 0)
        meter.add(x: 0.3, y: 0, z: -1)
        meter.add(x: 0.3, y: 0, z: -1)
        let result13 = meter.flush()
        #expect(result13 == 0.5)
    }

    // MARK: - Центр

    @MainActor
    final class FakeHost: SleepHost {
        var seconds: Double = 0
        var faded = 0
        var now: () -> Date
        let subject: SleepSubject
        init(subject: SleepSubject, now: @escaping () -> Date) {
            self.subject = subject
            self.now = now
        }
        var sleepSubject: SleepSubject { subject }
        var sleepTimerIsSet: Bool { true }
        func sleepCheckpoint() -> SleepCheckpoint? {
            SleepCheckpoint(at: now(), locator: .audio(seconds: seconds, duration: 36_000), chapter: "Глава 1")
        }
        func fadeOutForSleep() { faded += 1 }
        func cancelSleepFade() {}
    }

    @Test("Центр: уснул с таймером — тихая пауза, предложение на диске, «Вернуть» отдаёт место")
    func center() throws {
        let defaults = try #require(UserDefaults(suiteName: "sleep-tests-\(UUID().uuidString)"))
        var clock = date(14, 0)
        let center = SleepCenter(defaults: defaults)
        center.now = { clock }
        let host = FakeHost(subject: subject) { clock }
        center.begin(host)
        #expect(center.isWatching(host))
        for _ in 0..<30 {
            clock = clock.addingTimeInterval(30)
            host.seconds += 30
            center.tickNow()
        }
        #expect(host.faded == 1)
        center.end(host)
        #expect(!center.isWatching(host))
        let offer = try #require(center.offer(for: subject.bookID))
        #expect(offer.reached.locator.audioSeconds == 900)
        #expect(SleepCenter(defaults: defaults).ledger.offers.map(\.id) == [offer.id])
        #expect(center.accept(offer) == offer.back.locator)
        #expect(center.offer(for: subject.bookID) == nil)
    }
}
