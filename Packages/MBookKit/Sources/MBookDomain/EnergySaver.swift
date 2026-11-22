import Foundation

/// Бережёт батарею (ADR-122): как часто приложению можно просыпаться само, без
/// действия читателя. Режим энергосбережения или горячий телефон — реже.
public enum EnergySaver {
    /// Включён режим энергосбережения или устройство греется.
    public static var isConstrained: Bool {
        let info = ProcessInfo.processInfo
        return info.isLowPowerModeEnabled || info.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue
    }

    /// Интервал фоновой сверки, пока приложение на экране: обычный или, при
    /// экономии, впятеро реже.
    public static func interval(_ normal: Duration) -> Duration {
        isConstrained ? normal * 5 : normal
    }

    /// Допуск для таймера: система может сдвинуть пробуждение и объединить его с
    /// чужими — процессор просыпается один раз, а не несколько. Десятая часть
    /// интервала, не больше минуты.
    public static func tolerance(for interval: Duration) -> Duration {
        min(interval / 10, .seconds(60))
    }

    /// Поспать между пробуждениями периодической работы.
    public static func sleep(_ normal: Duration) async throws {
        let interval = interval(normal)
        try await Task.sleep(for: interval, tolerance: tolerance(for: interval))
    }
}
