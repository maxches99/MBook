import Foundation
import MBookDomain

/// Контрольная точка: где была книга в этот момент. Для аудиокниги — секунды
/// (`ReadingLocator.audio`), для текста — место чтения; глава — для подписи.
public struct SleepCheckpoint: Codable, Hashable, Sendable {
    public var at: Date
    public var locator: ReadingLocator
    public var chapter: String?

    public init(at: Date, locator: ReadingLocator, chapter: String?) {
        self.at = at
        self.locator = locator
        self.chapter = chapter
    }
}

/// След прослушивания: редкие контрольные точки — раз в 30 секунд, не чаще.
/// Длинную ночь не копим целиком: старшая половина прореживается вдвое — точность
/// нужна рядом с засыпанием, а не в начале вечера.
public struct SleepTrail: Codable, Hashable, Sendable {
    public static let interval: TimeInterval = 30
    public static let limit = 480
    /// Запас при откате: на две минуты раньше засыпания — что слышал сквозь сон, услышать снова.
    public static let margin: TimeInterval = 120

    public private(set) var points: [SleepCheckpoint] = []

    public init(points: [SleepCheckpoint] = []) {
        self.points = points
    }

    /// Точку пишем, если с прошлой прошло полминуты; `force` — всегда (пауза, конец).
    @discardableResult
    public mutating func record(_ point: SleepCheckpoint, force: Bool = false) -> Bool {
        if let last = points.last {
            guard point.at >= last.at else { return false }
            guard force || point.at.timeIntervalSince(last.at) >= Self.interval else { return false }
            if point.locator == last.locator, !force { return false }
        }
        points.append(point)
        if points.count > Self.limit { thin() }
        return true
    }

    private mutating func thin() {
        let half = points.count / 2
        let older = points[..<half].enumerated().filter { $0.offset % 2 == 0 }.map(\.element)
        points = older + points[half...]
    }

    /// Куда отматывать: последняя точка не позже засыпания минус запас. Засыпание
    /// раньше первой точки — к первой: раньше начала прослушивания отматывать некуда.
    public func rewindPoint(onset: Date, margin: TimeInterval = SleepTrail.margin) -> SleepCheckpoint? {
        let target = onset.addingTimeInterval(-margin)
        return points.last { $0.at <= target } ?? points.first
    }

    /// Не больше `count` точек для хранения в предложении: ближе к концу — все,
    /// раньше — через одну, пока не влезет.
    public func compacted(to count: Int) -> SleepTrail {
        var copy = self
        while copy.points.count > count, copy.points.count > 2 { copy.thin() }
        return copy
    }
}

/// Кто засыпал: книга и что именно звучало.
public struct SleepSubject: Codable, Hashable, Sendable {
    public var bookID: UUID
    public var title: String
    public var kind: SleepPlaybackKind

    public init(bookID: UUID, title: String, kind: SleepPlaybackKind) {
        self.bookID = bookID
        self.title = title
        self.kind = kind
    }
}

/// «Вы уснули — вернуть?»: где уснули (с запасом), докуда ушла книга, как узнали.
/// Хранится на устройстве, не синхронизируется: сон на iPhone — не повод
/// перематывать книгу на Mac.
public struct SleepOffer: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID
    public var subject: SleepSubject
    public var startedAt: Date
    public var estimate: SleepEstimate
    /// Куда вернуть: точка следа не позже засыпания минус запас.
    public var back: SleepCheckpoint
    /// Докуда ушла книга, пока слушатель спал.
    public var reached: SleepCheckpoint
    /// След — чтобы утром, узнав из «Здоровья» точное время, пересчитать `back`.
    public var trail: SleepTrail
    public var createdAt: Date

    public init(id: UUID = UUID(), subject: SleepSubject, startedAt: Date, estimate: SleepEstimate,
                back: SleepCheckpoint, reached: SleepCheckpoint, trail: SleepTrail, createdAt: Date) {
        self.id = id
        self.subject = subject
        self.startedAt = startedAt
        self.estimate = estimate
        self.back = back
        self.reached = reached
        self.trail = trail
        self.createdAt = createdAt
    }

    /// Предложение живёт полтора дня: через неделю «вчера вы уснули» уже не к месту.
    public static let lifetime: TimeInterval = 36 * 3600
    /// Меньше двух минут ушло — возвращать незачем.
    public static let minimumLoss: TimeInterval = 120

    public func isExpired(at now: Date) -> Bool { now.timeIntervalSince(createdAt) > Self.lifetime }

    /// Сколько прослушивания ушло — по часам между точками.
    public var lostSeconds: TimeInterval { max(reached.at.timeIntervalSince(back.at), 0) }

    /// Стоит ли показывать: книга ушла заметно дальше точки возврата.
    public var isWorthOffering: Bool { lostSeconds >= Self.minimumLoss && back.locator != reached.locator }

    /// Утром узнали точнее («Здоровье»): новое засыпание — новая точка возврата по следу.
    public func refined(with estimate: SleepEstimate) -> SleepOffer {
        var copy = self
        copy.estimate = estimate
        if let point = trail.rewindPoint(onset: estimate.onset), point.at <= reached.at { copy.back = point }
        return copy
    }
}

/// Одно прослушивание, от «играть» до паузы: детектор, след и решение. Чистая
/// логика — центр подаёт ей сигналы, такты и точки и исполняет то, что она вернула.
public struct SleepSession: Sendable {
    public enum Action: Equatable, Sendable {
        /// Уснул: запомнить предложение; если настройка велит — тихо остановить.
        case fellAsleep(SleepOffer)
        /// Книга идёт дальше, слушатель спит: докуда ушла.
        case update(SleepOffer)
        /// Ложная тревога: слушатель дал о себе знать вскоре после решения.
        case withdraw(UUID)
    }

    /// Дал о себе знать за пять минут после решения — значит, не спал.
    public static let wakeGrace: TimeInterval = 300
    /// Таймер сна остановил книгу, а слушатель молчал столько — предложить вернуться,
    /// даже если до порога детектора не дотянули.
    public static let timerQuiet: TimeInterval = 300

    public let subject: SleepSubject
    public private(set) var detector: SleepDetector
    public private(set) var trail = SleepTrail()
    public private(set) var offer: SleepOffer?
    /// Когда решили, что уснул.
    public private(set) var decidedAt: Date?
    /// Проснулся позже — книгу дальше не отслеживаем: что звучало, он слышал.
    public private(set) var woke = false

    public init(subject: SleepSubject, sensitivity: SleepSensitivity, startedAt: Date, hasMotion: Bool) {
        self.subject = subject
        detector = SleepDetector(sensitivity: sensitivity, kind: subject.kind, startedAt: startedAt, hasMotion: hasMotion)
    }

    public var startedAt: Date { detector.startedAt }

    public mutating func record(_ signal: SleepSignal) -> Action? {
        detector.record(signal)
        guard let offer, !woke, let decidedAt, signal.isWakeful else { return nil }
        let at = signal.date
        guard at > decidedAt else { return nil }
        if at.timeIntervalSince(decidedAt) <= Self.wakeGrace {
            self.offer = nil
            self.decidedAt = nil
            return .withdraw(offer.id)
        }
        woke = true
        return nil
    }

    /// Такт: новая точка и, если ещё не решили, — решение.
    public mutating func tick(at now: Date, checkpoint: SleepCheckpoint?, timerIsSet: Bool,
                              calendar: Calendar = .current) -> Action? {
        if let checkpoint { trail.record(checkpoint) }
        if var offer {
            guard !woke, let checkpoint else { return nil }
            offer.reached = checkpoint
            offer.trail = trail
            self.offer = offer
            return .update(offer)
        }
        guard let estimate = detector.verdict(at: now, timerIsSet: timerIsSet, calendar: calendar),
              let made = makeOffer(estimate: estimate, reached: checkpoint, at: now) else { return nil }
        offer = made
        decidedAt = now
        return .fellAsleep(made)
    }

    /// Прослушивание кончилось: пауза, таймер, закрыли книгу. Таймер сна при долгой
    /// тишине — тоже повод предложить вернуться: уснул раньше, чем таймер сработал.
    public mutating func finish(at now: Date, checkpoint: SleepCheckpoint?, byTimer: Bool) -> Action? {
        if let checkpoint { trail.record(checkpoint, force: true) }
        if var offer {
            guard !woke, let checkpoint else { return nil }
            offer.reached = checkpoint
            offer.trail = trail
            self.offer = offer
            return .update(offer)
        }
        guard byTimer else { return nil }
        let since = detector.lastPhoneActivity
        guard now.timeIntervalSince(since) >= Self.timerQuiet else { return nil }
        let source: SleepSource = detector.hasMotion ? .motion : .inactivity
        guard let made = makeOffer(estimate: SleepEstimate(onset: since, source: source), reached: checkpoint, at: now) else {
            return nil
        }
        offer = made
        decidedAt = now
        return .fellAsleep(made)
    }

    private func makeOffer(estimate: SleepEstimate, reached: SleepCheckpoint?, at now: Date) -> SleepOffer? {
        guard let reached = reached ?? trail.points.last, let back = trail.rewindPoint(onset: estimate.onset) else { return nil }
        return SleepOffer(subject: subject, startedAt: startedAt, estimate: estimate, back: back, reached: reached,
                          trail: trail.compacted(to: 160), createdAt: now)
    }

    /// Прослушивание без решения — для «Здоровья»: утром оно может знать, что слушатель
    /// уснул, хотя телефон этого не понял.
    public func unresolved(endedAt: Date) -> SleepUnresolved? {
        guard offer == nil, trail.points.count >= 2 else { return nil }
        return SleepUnresolved(subject: subject, startedAt: startedAt, endedAt: endedAt, trail: trail.compacted(to: 160))
    }
}

/// Последнее прослушивание, в котором засыпания не заметили, — на утро.
public struct SleepUnresolved: Codable, Hashable, Sendable {
    public var subject: SleepSubject
    public var startedAt: Date
    public var endedAt: Date
    public var trail: SleepTrail

    /// «Здоровье» говорит: уснул в `onset`. Раньше конца прослушивания хотя бы на
    /// запас — предложение; иначе книга остановилась, пока он ещё слушал.
    public func offer(onset: Date, now: Date) -> SleepOffer? {
        guard onset >= startedAt.addingTimeInterval(-SleepHealthMath.leadIn),
              onset <= endedAt.addingTimeInterval(-SleepOffer.minimumLoss),
              let back = trail.rewindPoint(onset: onset), let reached = trail.points.last else { return nil }
        let offer = SleepOffer(subject: subject, startedAt: startedAt, estimate: SleepEstimate(onset: max(onset, startedAt), source: .health),
                               back: back, reached: reached, trail: trail, createdAt: now)
        return offer.isWorthOffering ? offer : nil
    }
}

/// Сон из «Здоровья»: отрезки «спит» (любая стадия) и «не спит» — засыпание
/// во время прослушивания — начало первого отрезка сна, который ещё не кончился
/// к началу прослушивания. «В кровати» сном не считается.
public enum SleepHealthMath {
    public struct Interval: Sendable, Equatable {
        public var start: Date
        public var end: Date
        public var isAsleep: Bool

        public init(start: Date, end: Date, isAsleep: Bool) {
            self.start = start
            self.end = end
            self.isAsleep = isAsleep
        }
    }

    /// Уже спал за 15 минут до начала — тоже засчитываем: часы пишут сон с запаздыванием.
    public static let leadIn: TimeInterval = 900

    public static func onset(in intervals: [Interval], from start: Date, to end: Date) -> Date? {
        intervals
            .filter { $0.isAsleep && $0.end > start && $0.start <= end && $0.start >= start.addingTimeInterval(-leadIn) }
            .map { max($0.start, start) }
            .min()
    }
}

extension SleepSignal {
    var date: Date {
        switch self {
        case .interaction(let date), .phoneMotion(let date, _): date
        case .wrist(let sample): sample.at
        }
    }

    /// Говорит ли сигнал, что слушатель не спит, уже после решения. Только касание и
    /// кнопки: во сне ворочаются — и телефон на кровати, и рука с часами двигаются.
    var isWakeful: Bool {
        if case .interaction = self { return true }
        return false
    }
}
