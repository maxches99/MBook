import Foundation

/// Что и какими словами показать на часах и циферблатах (ADR-093): доли колец,
/// подписи, «42 % · ~25 мин до конца». Без SwiftUI и WidgetKit — приложение
/// часов и их виджеты только раскладывают.
public struct WatchGlance: Hashable, Sendable {
    public let reading: WatchSnapshot.Reading
    public let todayMinutes: Int
    public let streak: Int

    public init(_ reading: WatchSnapshot.Reading, at date: Date = Date(), calendar: Calendar = .current) {
        self.reading = reading
        todayMinutes = Int(max(reading.todaySeconds(at: date, calendar: calendar), 0) / 60)
        streak = reading.streak(at: date, calendar: calendar)
    }

    public var goalMinutes: Int { reading.goalMinutes }
    public var hasBook: Bool { reading.title != nil }

    public var goalFraction: Double {
        goalMinutes > 0 ? min(Double(todayMinutes) / Double(goalMinutes), 1) : 0
    }

    public var isGoalReached: Bool { goalMinutes > 0 && todayMinutes >= goalMinutes }

    public var bookFraction: Double { min(max(reading.progression ?? 0, 0), 1) }
    public var percent: Int { Int((bookFraction * 100).rounded()) }

    /// «42 %».
    public var percentText: String { String(localized: "\(percent) %") }

    /// «~25 мин до конца», «~3 ч 5 мин до конца»; оценки нет — nil.
    public var leftText: String? {
        guard let seconds = reading.secondsLeft else { return nil }
        if seconds < 60 { return String(localized: "меньше минуты до конца") }
        return String(localized: "~\(Self.duration(seconds)) до конца")
    }

    /// «42 % · ~25 мин до конца» или просто «42 %».
    public var progressLine: String {
        leftText.map { "\(percentText) · \($0)" } ?? percentText
    }

    /// «18 из 30 мин».
    public var goalText: String { String(localized: "\(todayMinutes) из \(goalMinutes) мин") }

    /// Строка над часами: «Название · 42 %» или «Цель: 18/30 мин».
    public var inlineBook: String {
        guard let title = reading.title else { return inlineGoal }
        return "\(title) · \(percentText)"
    }

    public var inlineGoal: String { String(localized: "Цель: \(todayMinutes)/\(goalMinutes) мин") }

    /// «3 ч 5 мин», «25 мин», «меньше минуты» — как в статистике iPhone.
    public static func duration(_ seconds: Double) -> String {
        let minutes = Int((seconds / 60).rounded())
        if minutes < 1 { return String(localized: "меньше минуты") }
        if minutes < 60 { return String(localized: "\(minutes) мин") }
        let hours = minutes / 60, rest = minutes % 60
        return rest == 0 ? String(localized: "\(hours) ч") : String(localized: "\(hours) ч \(rest) мин")
    }

    /// «1,25×» — скорость на кнопке.
    public static func rate(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(0...2))) + "×"
    }
}

// MARK: - Смарт-стопка

/// Насколько виджет часов к месту сейчас (Smart Stack, `TimelineEntryRelevance`):
/// 0 — не поднимать, 1 — очень к месту. Чистые функции от снимка и времени.
public enum WatchRelevance {
    /// Кольцо цели и книга: вечером, пока цель не набрана, — выше, серия под
    /// угрозой (вчера читали, сегодня ещё нет, уже поздно) — выше всего; цель
    /// набрана — почти не поднимать.
    public static func reading(_ snapshot: WatchSnapshot, at date: Date, calendar: Calendar = .current) -> Float {
        let glance = WatchGlance(snapshot.reading, at: date, calendar: calendar)
        let hour = calendar.component(.hour, from: date)
        if glance.isGoalReached { return 0.1 }
        if glance.streak > 0, glance.todayMinutes == 0, hour >= 20 { return 1 }
        if hour >= 18 { return 0.7 }
        if snapshot.playback?.isPlaying == true { return 0.5 }
        return glance.hasBook ? 0.3 : 0.2
    }

    /// Слово дня: утром, пока на него не ответили, — заметно; ответили или
    /// слова нет — не поднимать.
    public static func word(_ snapshot: WatchSnapshot, answered: Bool, at date: Date, calendar: Calendar = .current) -> Float {
        guard snapshot.pick(for: date, calendar: calendar)?.word != nil else { return 0 }
        if answered { return 0.05 }
        let hour = calendar.component(.hour, from: date)
        return (7..<11).contains(hour) ? 0.7 : 0.25
    }

    /// Когда меняется то, что выше, — моменты для записей таймлайна: 7, 11, 18,
    /// 20 часов и полночь каждого дня, начиная с `date`, на `days` дней вперёд.
    public static func timeline(from date: Date, days: Int = 2, calendar: Calendar = .current) -> [Date] {
        let start = calendar.startOfDay(for: date)
        var result = [date]
        for day in 0...days {
            guard let base = calendar.date(byAdding: .day, value: day, to: start) else { continue }
            for hour in [0, 7, 11, 18, 20] {
                guard let point = calendar.date(bySettingHour: hour, minute: 0, second: 0, of: base), point > date else { continue }
                result.append(point)
            }
        }
        return result
    }
}
