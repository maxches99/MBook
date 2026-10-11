import Foundation
import MBookWatchLink

/// «Где я уснул» (ADR-096): чистая логика, без часов, датчиков и экрана — всё,
/// что замечено, подаётся сигналами, решение — функция от них и времени.

/// Что звучало или листалось, когда слушатель уснул.
public enum SleepPlaybackKind: String, Codable, Sendable {
    case audiobook, readAloud, autoPage
}

/// Насколько быстро решать, что слушатель уснул: сколько минут тишины нужно ночью.
public enum SleepSensitivity: String, Codable, CaseIterable, Sendable {
    /// Осторожно — 25 минут: лежать и слушать, не трогая телефон, — обычное дело.
    case gentle
    case normal
    /// Чутко — 10 минут.
    case keen

    public var quietMinutes: Double {
        switch self {
        case .gentle: 25
        case .normal: 15
        case .keen: 10
        }
    }
}

/// Откуда известно, что слушатель уснул: от самого надёжного к самому скромному.
public enum SleepSource: String, Codable, Sendable {
    /// Рука на часах замерла, пульс опустился.
    case watch
    /// Сон из «Здоровья» — утром, задним числом.
    case health
    /// Телефон не двигался и его не трогали.
    case motion
    /// Только бездействие: датчиков нет (Mac) или они молчат. Честно: «без вас», а не «уснули».
    case inactivity

    /// Достаточно ли уверенно, чтобы ставить на паузу при настройке «Если уверены».
    public var isConfident: Bool { self == .watch || self == .health }
}

/// То, что заметили: касание или кнопка, движение телефона, минута с часов.
public enum SleepSignal: Sendable, Equatable {
    /// Касание экрана, кнопки, наушники, громкость, команда с часов, клавиатура и мышь Mac.
    case interaction(Date)
    /// Самый большой сдвиг вектора ускорения телефона за окно замеров, g.
    case phoneMotion(Date, Double)
    case wrist(WatchSleepSample)
}

public struct SleepEstimate: Codable, Hashable, Sendable {
    /// С какого момента, судя по сигналам, слушатель уже не слушал.
    public var onset: Date
    public var source: SleepSource

    public init(onset: Date, source: SleepSource) {
        self.onset = onset
        self.source = source
    }
}

/// Решает, уснул ли слушатель. Ночью или с таймером сна — после нескольких минут
/// тишины: никаких касаний и кнопок, телефон не двигается; часы, если есть, —
/// главнее телефона. Днём без таймера телефон сам по себе не решает: слушать
/// книгу, моя посуду, — то же бездействие.
public struct SleepDetector: Sendable {
    /// Телефон «двигался» — сдвиг вектора больше 0,04 g за секунду: взяли в руку,
    /// повернулись. Дыхание рядом на кровати столько не даёт.
    public static let phoneMotionThreshold = 0.04
    /// Ночь — с 21 до 7: тогда засыпают под книгу, и без таймера тоже.
    public static let nightHours: (start: Int, end: Int) = (21, 7)
    /// Минуты с часов старше трёх минут — связи нет, решаем без них.
    public static let wristFreshness: TimeInterval = 180
    /// Пульс «опустился» — на 7 % ниже, чем в начале прослушивания.
    public static let heartRateDrop = 0.93

    public var sensitivity: SleepSensitivity
    public let kind: SleepPlaybackKind
    public let startedAt: Date
    /// Есть ли у устройства датчик движения (у Mac — нет).
    public let hasMotion: Bool

    public private(set) var lastInteraction: Date
    public private(set) var lastPhoneMotion: Date?
    /// Минуты с часов за последние два часа, по времени.
    public private(set) var wrist: [WatchSleepSample] = []

    public init(sensitivity: SleepSensitivity, kind: SleepPlaybackKind, startedAt: Date, hasMotion: Bool) {
        self.sensitivity = sensitivity
        self.kind = kind
        self.startedAt = startedAt
        self.hasMotion = hasMotion
        lastInteraction = startedAt
    }

    public mutating func record(_ signal: SleepSignal) {
        switch signal {
        case .interaction(let date):
            lastInteraction = max(lastInteraction, date)
        case .phoneMotion(let date, let magnitude):
            guard magnitude > Self.phoneMotionThreshold else { return }
            lastPhoneMotion = max(lastPhoneMotion ?? date, date)
        case .wrist(let sample):
            guard sample.at >= startedAt.addingTimeInterval(-60) else { return }
            if let index = wrist.firstIndex(where: { $0.at > sample.at }) {
                wrist.insert(sample, at: index)
            } else {
                wrist.append(sample)
            }
            if let last = wrist.last { wrist.removeAll { $0.at < last.at.addingTimeInterval(-7200) } }
        }
    }

    /// Последнее, что говорит о живом слушателе: касание, движение телефона или старт.
    public var lastPhoneActivity: Date {
        max(lastInteraction, lastPhoneMotion ?? startedAt)
    }

    /// Сколько нужно тишины: чувствительность, с таймером — на четверть меньше
    /// (слушатель сам собрался спать), у автолистания — в полтора раза больше
    /// (читать, не касаясь экрана, — и есть автолистание), без датчика движения —
    /// ещё на четверть больше: сигналов меньше, торопиться нельзя.
    public func requiredQuiet(timerIsSet: Bool) -> TimeInterval {
        var minutes = sensitivity.quietMinutes
        if timerIsSet { minutes *= 0.75 }
        if kind == .autoPage { minutes *= 1.5 }
        if !hasMotion { minutes *= 1.25 }
        return minutes * 60
    }

    public static func isNight(_ date: Date, calendar: Calendar = .current) -> Bool {
        let hour = calendar.component(.hour, from: date)
        return hour >= nightHours.start || hour < nightHours.end
    }

    /// Уснул ли к `now`. nil — не похоже.
    public func verdict(at now: Date, timerIsSet: Bool, calendar: Calendar = .current) -> SleepEstimate? {
        let required = requiredQuiet(timerIsSet: timerIsSet)
        // Часы на связи — решают они, и телефону не переспорить: рука надёжнее тумбочки.
        switch wristCall(at: now, required: required) {
        case .asleep(let estimate)?: return estimate
        case .moving?, .waiting?: return nil
        case nil: break
        }
        guard timerIsSet || Self.isNight(now, calendar: calendar) else { return nil }
        let since = lastPhoneActivity
        guard now.timeIntervalSince(since) >= required else { return nil }
        return SleepEstimate(onset: since, source: hasMotion ? .motion : .inactivity)
    }

    /// Часы на связи — решают они: рука двигалась — не спит, что бы ни думал телефон;
    /// замерла — спит, и раньше, если пульс опустился. Днём тоже: уснуть под книгу
    /// можно и после обеда, а рука — надёжнее телефона на тумбочке.
    private enum WristCall { case moving, waiting, asleep(SleepEstimate) }

    private func wristCall(at now: Date, required: TimeInterval) -> WristCall? {
        guard let latest = wrist.last, let first = wrist.first,
              now.timeIntervalSince(latest.at) <= Self.wristFreshness else { return nil }
        if latest.isMoving { return .moving }
        // Тишина руки — с конца последней минуты, где она двигалась; касание телефона тоже будит.
        let lastMove = wrist.last(where: \.isMoving).map(\.at) ?? max(startedAt, first.at.addingTimeInterval(-60))
        let still = max(lastMove, lastInteraction)
        let need = heartRateDropped ? required * 0.6 : required
        guard now.timeIntervalSince(still) >= need else { return .waiting }
        return .asleep(SleepEstimate(onset: still, source: .watch))
    }

    /// Пульс за последние 10 минут ниже начального на 7 %. Пульса мало — false.
    public var heartRateDropped: Bool {
        guard let first = wrist.first, let last = wrist.last else { return false }
        let early = wrist.filter { $0.at <= first.at.addingTimeInterval(600) }.compactMap(\.heartRate)
        let late = wrist.filter { $0.at >= last.at.addingTimeInterval(-600) }.compactMap(\.heartRate)
        guard early.count >= 2, late.count >= 2, last.at.timeIntervalSince(first.at) >= 900,
              let baseline = Self.median(early), let recent = Self.median(late) else { return false }
        return recent <= baseline * Self.heartRateDrop
    }

    static func median(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        let middle = sorted.count / 2
        return sorted.count % 2 == 0 ? (sorted[middle - 1] + sorted[middle]) / 2 : sorted[middle]
    }
}
