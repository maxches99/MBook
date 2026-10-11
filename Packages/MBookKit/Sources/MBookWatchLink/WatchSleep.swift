import Foundation

/// Минута с запястья (ADR-096): насколько двигалась рука и пульс, если часы его
/// измерили. Часы шлют такие минуты на iPhone, пока идёт «Следить за сном»;
/// решает, уснул ли слушатель, iPhone — у него же и остальные сигналы.
/// Данные здоровья дальше iPhone не уходят и нигде, кроме памяти, не хранятся.
public struct WatchSleepSample: Codable, Hashable, Sendable {
    /// Конец минуты, к которой относится замер.
    public var at: Date
    /// Доля замеров акселерометра с заметным рывком, 0…1: спящая рука — почти ноль.
    public var movement: Double
    /// Средний пульс за минуту, уд/мин; часы не мерили — nil.
    public var heartRate: Double?

    public init(at: Date, movement: Double, heartRate: Double? = nil) {
        self.at = at
        self.movement = movement
        self.heartRate = heartRate
    }

    /// Рука двигалась: больше 2 % замеров с рывком — около дюжины в минуту
    /// при 10 замерах в секунду. Во сне рука почти не дёргается.
    public static let movingThreshold = 0.02
    public var isMoving: Bool { movement > Self.movingThreshold }
}

/// Счётчик движения руки за минуту: замеры акселерометра в g, рывок — изменение
/// вектора между соседними замерами больше порога. Чистая логика — часы только
/// подают замеры и забирают минуту.
public struct WristMotionMeter: Sendable {
    /// Рывок — больше 0,05 g между замерами: дыхание и пульс руку так не двигают.
    public static let joltThreshold = 0.05

    private var previous: (x: Double, y: Double, z: Double)?
    private var samples = 0
    private var jolts = 0

    public init() {}

    public mutating func add(x: Double, y: Double, z: Double) {
        defer { previous = (x, y, z) }
        guard let previous else { return }
        samples += 1
        let delta = ((x - previous.x) * (x - previous.x) + (y - previous.y) * (y - previous.y)
            + (z - previous.z) * (z - previous.z)).squareRoot()
        if delta > Self.joltThreshold { jolts += 1 }
    }

    /// Доля рывков с прошлой минуты; счёт начинается заново. Замеров не было — nil.
    public mutating func flush() -> Double? {
        defer { samples = 0; jolts = 0 }
        guard samples > 0 else { return nil }
        return Double(jolts) / Double(samples)
    }
}
