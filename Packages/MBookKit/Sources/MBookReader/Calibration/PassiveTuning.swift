import Foundation
import MBookLibrary
import MBookTypeset

/// Какой набор стоял с какого момента — для пассивной донастройки (ADR-106). Пишется
/// только при включённой подсказке и только на этом устройстве: настройки читалки
/// у каждого устройства свои.
public struct TypographyTimelineEntry: Codable, Hashable, Sendable {
    public var date: Date
    public var set: TypographySet
    /// Ночной набор, если включён: ночью на странице он, а не `set`.
    public var night: TypographySet?
    public var autoTheme: AutoTheme
    public var nightStart: Int
    public var nightEnd: Int

    public init(date: Date, settings: ReaderSettings, night: TypographySet?) {
        self.date = date
        set = TypographySet(settings)
        self.night = night
        autoTheme = settings.autoTheme
        nightStart = settings.nightStart
        nightEnd = settings.nightEnd
    }

    /// Те же ли это настройки для подбора — без даты.
    func sameTypography(as other: TypographyTimelineEntry) -> Bool {
        set == other.set && night == other.night && autoTheme == other.autoTheme
            && nightStart == other.nightStart && nightEnd == other.nightEnd
    }

    /// Набор на странице в момент `date`; nil — не узнать (ночь «как в системе»: было ли
    /// тёмное оформление, по сессии не понять).
    func set(at date: Date, calendar: Calendar) -> TypographySet? {
        guard let night, autoTheme != .off else { return set }
        guard autoTheme == .schedule else { return nil }
        var probe = ReaderSettings()
        probe.autoTheme = .schedule
        probe.nightStart = nightStart
        probe.nightEnd = nightEnd
        return probe.isNight(systemIsDark: false, now: date, calendar: calendar) ? night : set
    }
}

/// Подсказка по обычному чтению: «похоже, с интерлиньяжем 1,5 вы читаете быстрее».
public struct PassiveHint: Hashable, Sendable {
    public var axis: CalibrationAxis
    public var set: TypographySet
    /// Подпись нового значения: «1,5», «Charter».
    public var value: String
    public var current: String
    /// Темп относительно нынешнего: 0,07 — на 7 % быстрее.
    public var gain: Double
    public var sessions: Int

    public var text: String {
        let percent = Int((gain * 100).rounded())
        switch axis {
        case .fontSize:
            return String(localized: "Похоже, на кегле \(value) вы читаете быстрее, чем на \(current), — на \(percent) % по \(sessions) сессиям.")
        case .lineHeight:
            return String(localized: "Похоже, с интерлиньяжем \(value) вы читаете быстрее, чем с \(current), — на \(percent) % по \(sessions) сессиям.")
        case .margin:
            return String(localized: "Похоже, с полями \(value) вы читаете быстрее, чем с \(current), — на \(percent) % по \(sessions) сессиям.")
        case .font:
            return String(localized: "Похоже, гарнитурой \(value) вы читаете быстрее, чем \(current), — на \(percent) % по \(sessions) сессиям.")
        }
    }
}

/// Пассивная донастройка: темп обычных сессий чтения при разных наборах. Темп сессии
/// делится на свой обычный темп в этой книге — иначе выигрыш «кегля 21» был бы просто
/// тем, что на нём читалась лёгкая книга.
public enum PassiveTuning {
    /// Сколько сессий нужно на каждом из сравниваемых значений.
    public static let minSessions = 5
    /// И сколько чтения в них всего.
    public static let minSeconds = 15.0 * 60
    /// Выигрыш, о котором стоит сказать.
    public static let minGain = 0.05

    struct Observation {
        let set: TypographySet
        let logPace: Double
        let seconds: Double
    }

    /// Сессии, у которых известен набор: начались и кончились при одних настройках.
    static func observations(_ sessions: [ReadingSession], timeline: [TypographyTimelineEntry], calendar: Calendar) -> [Observation] {
        let timeline = timeline.sorted { $0.date < $1.date }
        guard let first = timeline.first else { return [] }
        var raw: [(bookID: UUID, set: TypographySet, pace: Double, seconds: Double)] = []
        for session in sessions where session.startedAt >= first.date {
            // Как у темпа ReadingStats: несколько страниц, минута чтения, не пролистывание.
            guard session.pagesForward >= 3, session.pagedSeconds >= 60, session.charactersRead > 0,
                  session.pagedSeconds / Double(session.pagesForward) >= 3 else { continue }
            guard let index = timeline.lastIndex(where: { $0.date <= session.startedAt }) else { continue }
            if index + 1 < timeline.count, timeline[index + 1].date < session.endedAt { continue }
            guard let set = timeline[index].set(at: session.startedAt, calendar: calendar) else { continue }
            raw.append((session.bookID, set, Double(session.charactersRead) / session.pagedSeconds, session.pagedSeconds))
        }
        // Темп относительно своего в этой книге; книги с одной сессией сравнивать не с чем.
        var result: [Observation] = []
        for (_, items) in Dictionary(grouping: raw, by: { $0.bookID }) where items.count >= 2 {
            guard let median = CalibrationScoring.median(items.map(\.pace)) else { continue }
            for item in items { result.append(Observation(set: item.set, logPace: log(item.pace / median), seconds: item.seconds)) }
        }
        return result
    }

    /// Лучшая подсказка или nil: значение оси, на котором темп заметно и устойчиво выше,
    /// чем на нынешнем.
    public static func hint(
        sessions: [ReadingSession], timeline: [TypographyTimelineEntry], current: TypographySet, calendar: Calendar = .current
    ) -> PassiveHint? {
        let observations = observations(sessions, timeline: timeline, calendar: calendar)
        var best: PassiveHint?
        for axis in CalibrationAxis.allCases {
            let groups = Dictionary(grouping: observations) { value(axis, of: $0.set) }
            guard let base = groups[value(axis, of: current)], usable(base) else { continue }
            for (key, group) in groups where key != value(axis, of: current) && usable(group) {
                let difference = mean(group) - mean(base)
                let error = sqrt(variance(group) / Double(group.count) + variance(base) / Double(base.count))
                let gain = exp(difference) - 1
                guard gain >= minGain, difference >= 2 * error else { continue }
                if gain > (best?.gain ?? 0) {
                    best = PassiveHint(
                        axis: axis, set: replacing(axis, in: current, with: group[0].set),
                        value: label(axis, of: group[0].set), current: label(axis, of: current),
                        gain: gain, sessions: group.count
                    )
                }
            }
        }
        return best
    }

    private static func usable(_ group: [Observation]) -> Bool {
        group.count >= minSessions && group.reduce(0) { $0 + $1.seconds } >= minSeconds
    }

    private static func mean(_ group: [Observation]) -> Double {
        group.reduce(0) { $0 + $1.logPace } / Double(group.count)
    }

    /// Выборочная дисперсия с полом: на пяти почти одинаковых сессиях она бывает
    /// нулевой, и любая разница казалась бы надёжной.
    private static func variance(_ group: [Observation]) -> Double {
        let m = mean(group)
        let sum = group.reduce(0) { $0 + pow($1.logPace - m, 2) }
        return max(sum / Double(max(group.count - 1, 1)), 0.05 * 0.05)
    }

    private static func value(_ axis: CalibrationAxis, of set: TypographySet) -> String {
        switch axis {
        case .fontSize: String(format: "%.1f", set.fontSize)
        case .lineHeight: String(format: "%.2f", set.lineHeightMultiple)
        case .margin: String(format: "%.0f", set.horizontalMargin)
        case .font: set.fontFamily
        }
    }

    private static func label(_ axis: CalibrationAxis, of set: TypographySet) -> String {
        switch axis {
        case .fontSize: TypographySet.number(set.fontSize)
        case .lineHeight: TypographySet.number(set.lineHeightMultiple)
        case .margin: TypographySet.number(set.horizontalMargin)
        case .font: set.fontFamily
        }
    }

    /// Нынешний набор с одним значением из другого.
    static func replacing(_ axis: CalibrationAxis, in current: TypographySet, with other: TypographySet) -> TypographySet {
        var result = current
        switch axis {
        case .fontSize: result.fontSize = other.fontSize
        case .lineHeight: result.lineHeightMultiple = other.lineHeightMultiple
        case .margin: result.horizontalMargin = other.horizontalMargin
        case .font: result.fontFamily = other.fontFamily
        }
        return result
    }
}

// MARK: - Ночной набор поверх настроек

extension ReaderSettings {
    /// Ночью — ночной набор (ADR-106), если он включён: страница пересоберётся при
    /// смене дня и ночи, как и задумано. Днём и при выключенной автосмене — как было.
    public func withNightTypography(_ night: TypographySet?, systemIsDark: Bool, now: Date = Date()) -> ReaderSettings {
        guard let night, autoTheme != .off, isNight(systemIsDark: systemIsDark, now: now) else { return self }
        return applying(night)
    }
}
