import Foundation

// MARK: - Подстрочник: настройки и кэш (ADR-107)

/// Настройки подстрочника. Включён ли — на книгу (как подсказки Word Wise: книге на
/// родном языке он не нужен), плотность — читателя вообще. Уровень — общий с Word Wise.
public struct GlossSettings: Hashable, Sendable {
    public var isEnabled: Bool
    public var density: GlossDensity

    public init(isEnabled: Bool = false, density: GlossDensity = .everyWord) {
        self.isEnabled = isEnabled
        self.density = density
    }

    private static let densityKey = "gloss.density"
    private static func key(for book: UUID) -> String { "gloss.book.\(book.uuidString)" }

    public static func load(book: UUID, defaults: UserDefaults = .standard) -> GlossSettings {
        let density = defaults.object(forKey: densityKey) == nil
            ? GlossDensity.everyWord
            : GlossDensity(rawValue: defaults.integer(forKey: densityKey)) ?? .everyWord
        return GlossSettings(isEnabled: defaults.bool(forKey: key(for: book)), density: density)
    }

    public func save(book: UUID, defaults: UserDefaults = .standard) {
        defaults.set(isEnabled, forKey: Self.key(for: book))
        defaults.set(density.rawValue, forKey: Self.densityKey)
    }
}

/// Что известно о предложении после перевода: его перевод, глоссы по единицам
/// (ключ — номера слов единицы через запятую) и надёжность выравнивания.
public struct GlossedSentence: Sendable, Codable, Equatable {
    public var translation: String
    public var glosses: [String: GlossEntry]
    public var reliability: Double
    /// Модель уже смотрела предложение (успешно или нет) — второй раз не зовём.
    public var refined: Bool

    public init(translation: String, glosses: [String: GlossEntry], reliability: Double, refined: Bool = false) {
        self.translation = translation
        self.glosses = glosses
        self.reliability = reliability
        self.refined = refined
    }

    public static func unitKey(_ unit: GlossUnit) -> String {
        unit.tokens.map(String.init).joined(separator: ",")
    }

    public func gloss(for unit: GlossUnit) -> GlossEntry? {
        glosses[Self.unitKey(unit)]
    }

    public var isReliable: Bool { reliability >= GlossAligner.reliableShare }
}

/// Расходный кэш на диске: ключ → значение, один JSON-файл, не больше `maxEntries`
/// записей (старые вытесняются). Пишется пачкой (`flush`), а не после каждой записи.
/// Лежит в Caches: система вправе стереть — посчитаем заново.
public actor GlossFileCache<Value: Codable & Sendable> {
    public nonisolated let fileURL: URL
    private let maxEntries: Int
    private var entries: [String: Value]?
    private var order: [String] = []
    private var isDirty = false

    private struct Stored: Codable {
        var order: [String]
        var entries: [String: Value]
    }

    public init(fileURL: URL, maxEntries: Int) {
        self.fileURL = fileURL
        self.maxEntries = max(maxEntries, 1)
    }

    /// Каталог кэшей подстрочника: `Caches/gloss`.
    public static var defaultRoot: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("gloss", isDirectory: true)
    }

    public func value(_ key: String) -> Value? {
        load()[key]
    }

    public func store(_ value: Value, for key: String) {
        var all = load()
        order.removeAll { $0 == key }
        order.append(key)
        all[key] = value
        while all.count > maxEntries, let oldest = order.first {
            order.removeFirst()
            all[oldest] = nil
        }
        entries = all
        isDirty = true
    }

    public func flush() {
        guard isDirty, let entries else { return }
        isDirty = false
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(Stored(order: order, entries: entries)) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }

    private func load() -> [String: Value] {
        if let entries { return entries }
        if let data = try? Data(contentsOf: fileURL), let stored = try? JSONDecoder().decode(Stored.self, from: data) {
            entries = stored.entries
            order = stored.order.filter { stored.entries[$0] != nil }
        } else {
            entries = [:]
            order = []
        }
        return entries!
    }
}

/// Глоссы предложений книги:
///
///     Caches/gloss/<книга>/<исходный>-<перевод>.json — { "версия|отпечаток предложения": GlossedSentence }
///
/// Ключ — отпечаток текста предложения: правка книги — просто промах.
public typealias GlossSentenceCache = GlossFileCache<GlossedSentence>

extension GlossFileCache where Value == GlossedSentence {
    public static func forBook(_ book: String, source: String, target: String, root: URL? = nil) -> GlossSentenceCache {
        let safe = { (code: String) in code.filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" } }
        let url = (root ?? defaultRoot)
            .appendingPathComponent(book.replacingOccurrences(of: "/", with: "_"), isDirectory: true)
            .appendingPathComponent("\(safe(source))-\(safe(target)).json")
        return GlossSentenceCache(fileURL: url, maxEntries: 40_000)
    }
}

extension WordTranslationCache {
    /// Дописать переводы слов к тому, что на диске, не стирая чужих: таблица общая с
    /// подсказками Word Wise (ADR-065), а пишут её два контроллера.
    public func merge(_ table: [String: String], source: String, target: String) {
        guard !table.isEmpty else { return }
        var all = load(source: source, target: target)
        all.merge(table) { _, new in new }
        save(all, source: source, target: target)
    }
}
