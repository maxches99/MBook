import Foundation

/// Когда кончить диктовку заметки (ADR-117): по тишине после речи, по молчанию с
/// самого начала или по пределу длины. Второе нажатие кончает её снаружи.
///
/// Тишина — относительно шума вокруг: порог речи — «пол» шума плюс `margin` дБ, пол
/// сразу опускается к тихому и медленно (за `floorRise` секунд) поднимается к
/// громкому — ровный шум улицы становится полом, голос над ним — речью. Новые слова
/// от распознавателя — тоже речь: в шуме, где уровень не падает, конец находит текст,
/// который перестал расти.
public struct DictationEndpointer: Sendable {
    public struct Rule: Equatable, Sendable {
        /// Предел длины заметки, секунды.
        public var maxDuration: Double = 60
        /// Тишина после речи, после которой заметка кончена.
        public var silence: Double = 2
        /// Если с начала так и не заговорили — закладка без заметки.
        public var noSpeech: Double = 7
        /// Речь — громче пола шума на столько дБ…
        public var margin: Double = 12
        /// …и не тише этого уровня (дБ полной шкалы): в тихой комнате пол очень низко.
        public var minimumLevel: Double = -50
        /// Сколько секунд громко подряд, чтобы это была речь, а не стук.
        public var speechToStart: Double = 0.25
        /// Постоянная подъёма пола к громкому, секунды.
        public var floorRise: Double = 8

        public init() {}
        public static let standard = Rule()
    }

    public enum Reason: String, Equatable, Sendable {
        /// Сказали и замолчали.
        case silence
        /// Так ничего и не сказали.
        case noSpeech
        /// Дошли до предела длины.
        case limit
    }

    public enum Decision: Equatable, Sendable {
        case keepGoing
        case finish(Reason)
    }

    public let rule: Rule
    public private(set) var heardSpeech = false
    /// Пол шума, дБ; nil — уровней ещё не было.
    public private(set) var floor: Double?
    private var lastActivity: Double = 0
    private var loudFor: Double = 0
    private var lastTime: Double?

    public init(rule: Rule = .standard) {
        self.rule = rule
    }

    /// Уровень звука `level` (дБ полной шкалы) в момент `time` (секунды с начала).
    public mutating func feed(level: Double, at time: Double) -> Decision {
        let dt = lastTime.map { max(0, time - $0) } ?? 0
        lastTime = time
        let floor = self.floor ?? level
        let threshold = max(floor + rule.margin, rule.minimumLevel)
        if level >= threshold {
            loudFor += dt
            if loudFor >= rule.speechToStart { heardSpeech = true }
            if heardSpeech { lastActivity = time }
        } else {
            loudFor = 0
        }
        // Вниз — сразу, вверх — медленно.
        if level < floor {
            self.floor = level
        } else {
            self.floor = floor + (level - floor) * (1 - exp(-dt / max(rule.floorRise, 0.1)))
        }
        return decide(at: time)
    }

    /// Распознаватель выдал новые слова — человек говорит.
    public mutating func noteText(at time: Double) {
        heardSpeech = true
        lastActivity = max(lastActivity, time)
    }

    /// Решение без нового уровня — по таймеру, если буферы микрофона не идут.
    public func decide(at time: Double) -> Decision {
        if time >= rule.maxDuration { return .finish(.limit) }
        if heardSpeech, time - lastActivity >= rule.silence { return .finish(.silence) }
        if !heardSpeech, time >= rule.noSpeech { return .finish(.noSpeech) }
        return .keepGoing
    }
}

/// Уровень звука для конца по тишине и индикатора.
public enum DictationLevel {
    /// Среднеквадратичный уровень отсчётов в дБ полной шкалы, от −100 до 0.
    public static func decibels(_ samples: UnsafeBufferPointer<Float>) -> Double {
        guard !samples.isEmpty else { return -100 }
        var sum: Double = 0
        for sample in samples { sum += Double(sample) * Double(sample) }
        let rms = (sum / Double(samples.count)).squareRoot()
        guard rms > 0 else { return -100 }
        return min(max(20 * log10(rms), -100), 0)
    }

    public static func decibels(_ samples: [Float]) -> Double {
        samples.withUnsafeBufferPointer { decibels($0) }
    }

    /// Для индикатора: −60…0 дБ → 0…1.
    public static func meter(_ decibels: Double) -> Double {
        min(max((decibels + 60) / 60, 0), 1)
    }
}
