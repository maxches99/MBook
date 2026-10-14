import Foundation
import Observation

/// Настройки «Читалка видит читателя» (ADR-103). Живут отдельно от `ReaderSettings`:
/// они про это устройство (калибровка — про его камеру и экран), не синхронизируются и
/// не влияют на вёрстку сами по себе.
public struct GazeSettings: Codable, Hashable, Sendable {
    /// Главный выключатель. По умолчанию выключено: камера без явного согласия не включается.
    public var isEnabled = false
    public var autoTurn = true
    public var returnToLine = true
    public var rereadHints = true
    /// Кегль по расстоянию до лица меняет вёрстку — по умолчанию выключен.
    public var constantSize = false
    /// Сколько секунд смотреть мимо экрана, чтобы при возвращении подсветить строку.
    public var awaySeconds = 3.0
    public var calibration: GazeCalibration?

    public init() {}

    public var features: GazeFeatures {
        GazeFeatures(autoTurn: autoTurn, returnToLine: returnToLine, rereadHints: rereadHints,
                     constantSize: constantSize, awaySeconds: awaySeconds)
    }

    /// Камера нужна: включено, и хоть одной включённой возможности есть с чем работать
    /// (взгляду на экран без калибровки — не с чем).
    public var needsCamera: Bool {
        guard isEnabled else { return false }
        return constantSize || (features.needsGaze && calibration != nil)
    }

    enum CodingKeys: String, CodingKey {
        case isEnabled, autoTurn, returnToLine, rereadHints, constantSize, awaySeconds, calibration
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = GazeSettings()
        isEnabled = try c.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? defaults.isEnabled
        autoTurn = try c.decodeIfPresent(Bool.self, forKey: .autoTurn) ?? defaults.autoTurn
        returnToLine = try c.decodeIfPresent(Bool.self, forKey: .returnToLine) ?? defaults.returnToLine
        rereadHints = try c.decodeIfPresent(Bool.self, forKey: .rereadHints) ?? defaults.rereadHints
        constantSize = try c.decodeIfPresent(Bool.self, forKey: .constantSize) ?? defaults.constantSize
        awaySeconds = try c.decodeIfPresent(Double.self, forKey: .awaySeconds) ?? defaults.awaySeconds
        calibration = try c.decodeIfPresent(GazeCalibration.self, forKey: .calibration)
    }
}

/// Хранилище настроек взгляда — UserDefaults, одно на приложение.
@MainActor
@Observable
public final class GazeSettingsStore {
    public static let shared = GazeSettingsStore()
    static let key = "gaze.settings"
    private let defaults: UserDefaults

    public var settings: GazeSettings {
        didSet {
            guard settings != oldValue, let data = try? JSONEncoder().encode(settings) else { return }
            defaults.set(data, forKey: Self.key)
        }
    }

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        settings = defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode(GazeSettings.self, from: $0) } ?? GazeSettings()
    }
}

/// Когда камеру не держим, даже если всё включено (ADR-103).
public struct GazePowerPolicy: Hashable, Sendable {
    public var isLowPowerMode = false
    /// Заряд 0…1; nil — неизвестен (симулятор, Mac).
    public var batteryLevel: Double?
    public var isCharging = false
    /// `ProcessInfo.ThermalState.rawValue`: 2 — serious, 3 — critical.
    public var thermalState = 0

    public init(isLowPowerMode: Bool = false, batteryLevel: Double? = nil, isCharging: Bool = false, thermalState: Int = 0) {
        self.isLowPowerMode = isLowPowerMode
        self.batteryLevel = batteryLevel
        self.isCharging = isCharging
        self.thermalState = thermalState
    }

    /// Ниже этого заряда без зарядки камера не нужна: читать важнее, чем листать взглядом.
    public static let lowBattery = 0.2

    public enum Reason: Equatable, Sendable { case lowPower, lowBattery, hot }

    /// Почему камера сейчас на паузе; nil — можно.
    public var pauseReason: Reason? {
        if isLowPowerMode { return .lowPower }
        if thermalState >= 2 { return .hot }
        if let batteryLevel, batteryLevel >= 0, batteryLevel < Self.lowBattery, !isCharging { return .lowBattery }
        return nil
    }
}
