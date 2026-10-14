import Foundation
import MBookLibrary
import MBookTypeset
import Observation
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// Настройки читалки живут в UserDefaults: их мало, они простые, и переживать
/// переустановку им не нужно.
@MainActor
@Observable
public final class ReaderSettingsStore {
    private static let key = "reader.settings"

    public var settings: ReaderSettings {
        didSet {
            persist()
            // Лента наборов для пассивной подсказки (ADR-106); пишет, только если она включена.
            TypographyCalibration.shared.note(settings)
        }
    }

    /// Тёмное ли сейчас оформление системы и который час — от них зависит
    /// ночная тема. Обновляются часами `startClock()`.
    public private(set) var systemIsDark = SystemAppearance.isDark
    public private(set) var now = Date()
    private var clock: Task<Void, Never>?

    /// То, что видит страница: тема по времени суток, тёплый оттенок ночью и ночной
    /// набор, подобранный калибровкой (ADR-106).
    public var effective: ReaderSettings {
        settings
            .withNightTypography(TypographyCalibration.shared.nightSet, systemIsDark: systemIsDark, now: now)
            .resolved(systemIsDark: systemIsDark, now: now).focused(by: FocusFilterState.shared.filter)
    }

    /// Пока открыта книга — сверяемся с системой и часами раз в 15 секунд:
    /// переключение в Пункте управления доезжает до страницы почти сразу.
    public func startClock() {
        refreshEnvironment()
        guard clock == nil else { return }
        clock = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(15))
                self?.refreshEnvironment()
            }
        }
    }

    public func stopClock() {
        clock?.cancel()
        clock = nil
    }

    public func refreshEnvironment() {
        let dark = SystemAppearance.isDark
        if dark != systemIsDark { systemIsDark = dark }
        // Минута сменилась — только тогда трогаем наблюдаемое значение.
        let date = Date()
        if Int(date.timeIntervalSince1970 / 60) != Int(now.timeIntervalSince1970 / 60) { now = date }
    }

    public init() {
        settings = Self.stored() ?? ReaderSettings()
        // Настройки вернули из резервной копии (ADR-095) — читалка берёт их сразу.
        NotificationCenter.default.addObserver(forName: .libraryDidRestore, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let stored = Self.stored(), stored != self.settings else { return }
                self.settings = stored
            }
        }
    }

    private static func stored() -> ReaderSettings? {
        UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode(ReaderSettings.self, from: $0) }
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(settings) else { return }
        UserDefaults.standard.set(data, forKey: Self.key)
    }
}

/// Оформление системы, а не окна: читалка сама красит окно в цвет темы книги,
/// и спрашивать окно было бы спрашивать себя.
@MainActor
public enum SystemAppearance {
    public static var isDark: Bool {
        #if os(iOS)
        UIScreen.main.traitCollection.userInterfaceStyle == .dark
        #elseif os(macOS)
        UserDefaults.standard.string(forKey: "AppleInterfaceStyle") == "Dark"
        #else
        false
        #endif
    }
}
