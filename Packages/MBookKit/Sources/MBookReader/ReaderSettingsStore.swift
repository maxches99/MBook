import Foundation
import MBookTypeset
import Observation

/// Настройки читалки живут в UserDefaults: их мало, они простые, и переживать
/// переустановку им не нужно.
@MainActor
@Observable
public final class ReaderSettingsStore {
    private static let key = "reader.settings"

    public var settings: ReaderSettings {
        didSet { persist() }
    }

    public init() {
        if let data = UserDefaults.standard.data(forKey: Self.key),
           let decoded = try? JSONDecoder().decode(ReaderSettings.self, from: data) {
            settings = decoded
        } else {
            settings = ReaderSettings()
        }
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(settings) else { return }
        UserDefaults.standard.set(data, forKey: Self.key)
    }
}
