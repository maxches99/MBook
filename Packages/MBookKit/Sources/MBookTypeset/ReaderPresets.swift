import Foundation
import MBookDomain

/// Именованное оформление: «Ночь в постели», «Mac, крупно». Сохраняются текущие
/// настройки целиком, а применяется только оформление — см. `applying(_:)`. Пресеты
/// синхронизируются профилем (ADR-074): по id, свежая правка побеждает.
public struct ReaderPreset: Codable, Hashable, Identifiable, Sendable {
    public let id: UUID
    public var name: String
    public var settings: ReaderSettings
    public var modifiedAt: Date

    public init(id: UUID = UUID(), name: String, settings: ReaderSettings, modifiedAt: Date = Date()) {
        self.id = id
        self.name = name
        self.settings = settings
        self.modifiedAt = modifiedAt
    }
}

extension ReaderSettings {
    /// Оформление пресета поверх этих настроек: шрифт, кегль, поля, абзацы, темы и
    /// их расписание. Листание, зоны тапов, приглушение и линейка — привычки
    /// устройства, а не оформление: остаются как были.
    public func applying(_ preset: ReaderSettings) -> ReaderSettings {
        var result = preset
        result.transition = transition
        result.tapZones = tapZones
        result.swipeToTurn = swipeToTurn
        result.transitionDuration = transitionDuration
        result.dimming = dimming
        result.readingRuler = readingRuler
        // Именованный пресет заменяет оформление целиком — «Лёгкое чтение» (ADR-112)
        // им выключается: возвращать настройки до него больше не к месту.
        result.easyReading = nil
        return result
    }
}

public actor ReaderPresetStore {
    public static let shared = ReaderPresetStore(root: ProfileFiles.defaultRoot())

    private struct File: Codable {
        var presets: [ReaderPreset] = []
        var deleted: [UUID: Date] = [:]
    }

    private let url: URL
    private var cache: File?

    /// Файл подменили в обход хранилища (восстановление резервной копии, ADR-095):
    /// перечитать его при следующем обращении.
    public func dropCache() {
        cache = nil
    }

    public init(root: URL) {
        url = root.appendingPathComponent("reader-presets.json")
    }

    private var file: File {
        if let cache { return cache }
        let loaded = ProfileFiles.read(File.self, from: url) ?? File()
        cache = loaded
        return loaded
    }

    /// По имени.
    public func presets() -> [ReaderPreset] {
        file.presets.sorted { ($0.name.localizedLowercase, $0.id.uuidString) < ($1.name.localizedLowercase, $1.id.uuidString) }
    }

    public func deleted() -> [UUID: Date] { file.deleted }

    public func save(_ preset: ReaderPreset, at date: Date = Date()) throws {
        var file = file
        var preset = preset
        preset.modifiedAt = max(date, preset.modifiedAt)
        if let index = file.presets.firstIndex(where: { $0.id == preset.id }) { file.presets[index] = preset } else { file.presets.append(preset) }
        try write(file)
        ProfileFiles.announce()
    }

    public func delete(_ id: UUID, at date: Date = Date()) throws {
        var file = file
        file.presets.removeAll { $0.id == id }
        file.deleted[id] = date
        try write(file)
        ProfileFiles.announce()
    }

    /// Итог слияния с другими устройствами.
    public func replace(_ presets: [ReaderPreset], deleted: [UUID: Date]) throws {
        try write(File(presets: presets, deleted: deleted))
    }

    private func write(_ file: File) throws {
        try ProfileFiles.write(file, to: url)
        cache = file
    }
}
