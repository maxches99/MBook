import Foundation

/// Итог калибровки словами (ADR-106): что поменять и почему — «на кегле 21 вы
/// читаете на 12 % быстрее без потерь в понимании».
public struct CalibrationReport: Codable, Hashable, Sendable {
    /// Что поменялось по одной оси.
    public struct Change: Codable, Hashable, Sendable {
        public var axis: CalibrationAxis
        public var from: String
        public var to: String
        /// Темп относительно исходного: 0,12 — на 12 % быстрее.
        public var speedGain: Double
        /// Доля верных ответов на новом уровне и на исходном (nil — не с чем сравнить).
        public var accuracy: Double?
        public var startAccuracy: Double?
        /// Средняя оценка удобства на новом уровне минус на исходном.
        public var comfortGain: Double
    }

    public var start: TypographySet
    public var result: TypographySet
    public var changes: [Change]
    /// Темп итогового набора относительно исходного (по модели темпа).
    public var speedGain: Double
    /// Доля верных ответов: на отрывках итогового набора и исходного.
    public var accuracy: Double?
    public var startAccuracy: Double?
    /// Сколько отрывков пошло в подбор и сколько отброшено.
    public var validTrials: Int
    public var rejectedTrials: Int
    /// Вопросы были хотя бы к одному отрывку.
    public var hadQuestions: Bool

    public var isUnchanged: Bool { changes.isEmpty }

    /// Собрать итог по отрывкам.
    public static func make(planner: CalibrationPlanner, trials: [CalibrationTrial]) -> CalibrationReport {
        let valid = planner.valid(trials)
        let recommended = planner.recommendation(trials)
        let speed = planner.speedFit(trials)
        let grid = planner.grid, start = planner.start

        func accuracy(_ match: (CalibrationVariant) -> Bool) -> Double? {
            let values = valid.filter { match($0.variant) }.compactMap(\.accuracy)
            return values.isEmpty ? nil : values.reduce(0, +) / Double(values.count)
        }
        func comfort(_ match: (CalibrationVariant) -> Bool) -> Double {
            let values = valid.filter { match($0.variant) }.compactMap(\.comfort).map { Double($0.rawValue) }
            return values.isEmpty ? 0 : values.reduce(0, +) / Double(values.count)
        }

        var changes: [Change] = []
        for axis in CalibrationAxis.allCases where recommended[axis] != start[axis] {
            let level = recommended[axis], base = start[axis]
            changes.append(Change(
                axis: axis, from: grid.label(axis, base), to: grid.label(axis, level),
                speedGain: exp(speed.effect(axis, level) - speed.effect(axis, base)) - 1,
                accuracy: accuracy { $0[axis] == level }, startAccuracy: accuracy { $0[axis] == base },
                comfortGain: comfort { $0[axis] == level } - comfort { $0[axis] == base }
            ))
        }
        let total = exp(speed.predicted(recommended) - speed.predicted(start)) - 1
        // Понимание итогового набора — по отрывкам, где все поменянные оси уже на новом
        // уровне; исходного — где все на старом.
        let changed = changes.map(\.axis)
        let resultAccuracy = changed.isEmpty ? nil : accuracy { variant in changed.allSatisfy { variant[$0] == recommended[$0] } }
        let startAccuracy = changed.isEmpty ? nil : accuracy { variant in changed.allSatisfy { variant[$0] == start[$0] } }
        return CalibrationReport(
            start: grid.set(for: start), result: grid.set(for: recommended), changes: changes,
            speedGain: changes.isEmpty ? 0 : total,
            accuracy: resultAccuracy, startAccuracy: startAccuracy,
            validTrials: valid.count, rejectedTrials: trials.count - valid.count - trials.filter(\.warmup).count,
            hadQuestions: trials.contains { $0.answers?.isEmpty == false }
        )
    }

    // MARK: - Слова

    /// «на 12 % быстрее», «с той же скоростью», «на 4 % медленнее».
    static func speedPhrase(_ gain: Double) -> String {
        let percent = Int((abs(gain) * 100).rounded())
        if percent < 2 { return String(localized: "с той же скоростью") }
        return gain > 0 ? String(localized: "на \(percent) % быстрее") : String(localized: "на \(percent) % медленнее")
    }

    /// «без потерь в понимании», «и понимаете лучше», «но ответы хуже» — или пусто.
    static func understandingPhrase(_ accuracy: Double?, _ base: Double?) -> String? {
        guard let accuracy, let base else { return nil }
        if accuracy > base + 0.05 { return String(localized: "и отвечаете на вопросы точнее") }
        if accuracy < base - 0.05 { return String(localized: "но отвечаете на вопросы хуже") }
        return String(localized: "без потерь в понимании")
    }

    /// Строка про одну ось: «На кегле 21 вместо 19 вы читаете на 12 % быстрее без
    /// потерь в понимании».
    public static func sentence(_ change: Change) -> String {
        let speed = speedPhrase(change.speedGain)
        let understanding = understandingPhrase(change.accuracy, change.startAccuracy)
        let tail = understanding.map { " " + $0 } ?? ""
        let comfort = abs(change.speedGain) < 0.02 && change.comfortGain > 0 ? String(localized: ", и читать удобнее") : ""
        switch change.axis {
        case .fontSize:
            return String(localized: "На кегле \(change.to) вместо \(change.from) вы читаете \(speed)\(tail)\(comfort).")
        case .lineHeight:
            return String(localized: "С интерлиньяжем \(change.to) вместо \(change.from) вы читаете \(speed)\(tail)\(comfort).")
        case .margin:
            return String(localized: "С полями \(change.to) вместо \(change.from) вы читаете \(speed)\(tail)\(comfort).")
        case .font:
            return String(localized: "Гарнитурой \(change.to) вместо \(change.from) вы читаете \(speed)\(tail)\(comfort).")
        }
    }

    /// Главная строка итога.
    public var headline: String {
        if isUnchanged {
            return String(localized: "Ваши нынешние настройки — лучшие из проверенных: другие варианты заметной разницы не дали.")
        }
        let speed = Self.speedPhrase(speedGain)
        if let understanding = Self.understandingPhrase(accuracy, startAccuracy) {
            return String(localized: "С этим набором вы читаете \(speed) \(understanding).")
        }
        return String(localized: "С этим набором вы читаете \(speed).")
    }

    /// Строки по осям — подробности под главной.
    public var details: [String] { changes.map(Self.sentence) }

    /// Оговорка о точности: сколько отрывков и почему что-то не учтено.
    public var footnote: String {
        var parts = [String(localized: "Учтено отрывков: \(validTrials).")]
        if rejectedTrials > 0 {
            parts.append(String(localized: "Не учтено: \(rejectedTrials) — прерванные или слишком быстрые и медленные для вас."))
        }
        if !hadQuestions {
            parts.append(String(localized: "Вопросов не было — понимание не сравнивалось, только темп и удобство."))
        }
        return parts.joined(separator: " ")
    }
}
