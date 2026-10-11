import Foundation

// MARK: - Подсказки над строкой (ADR-065)

/// Уровень читателя по шкале CEFR. Чем он выше, тем больше слов читатель знает и
/// тем реже над строкой появляются подсказки.
public enum WordWiseLevel: String, Sendable, Codable, CaseIterable, Hashable {
    case a2, b1, b2, c1, c2

    public var title: String {
        switch self {
        case .a2: "A2"
        case .b1: "B1"
        case .b2: "B2"
        case .c1: "C1"
        case .c2: "C2"
        }
    }

    public var summary: String {
        switch self {
        case .a2: String(localized: "Начальный: знаю самые частые слова")
        case .b1: String(localized: "Средний: читаю адаптированные книги")
        case .b2: String(localized: "Выше среднего: читаю оригиналы со словарём")
        case .c1: String(localized: "Продвинутый: не знаю только редкие слова")
        case .c2: String(localized: "Свободный: подсказки лишь для самых редких слов")
        }
    }

    /// Слова с рангом до этого числа читатель знает: подсказки — только для более
    /// редких. Ранги — по списку в 10 000 слов (`WordFrequency`), поэтому у C2 порог
    /// у самого края: подсказка остаётся словам, которых в списке нет.
    public var knownRank: Int {
        switch self {
        case .a2: 1500
        case .b1: 3000
        case .b2: 5000
        case .c1: 7500
        case .c2: 10_000
        }
    }
}

/// Плотность подсказок: сколько слов подсказывать сверх уровня.
public enum WordWiseDensity: String, Sendable, Codable, CaseIterable, Hashable {
    case sparse, normal, dense

    public var title: String {
        switch self {
        case .sparse: String(localized: "Реже")
        case .normal: String(localized: "Обычно")
        case .dense: String(localized: "Чаще")
        }
    }

    /// Во сколько раз сдвинут порог знакомых слов: реже — только заметно трудные,
    /// чаще — и те, что на границе уровня.
    var thresholdFactor: Double {
        switch self {
        case .sparse: 1.5
        case .normal: 1.0
        case .dense: 0.7
        }
    }

    /// Через сколько знаков текста то же слово подсказывается снова: реже — один раз
    /// на главу, обычно — раз в полторы страницы, чаще — почти каждый раз.
    var repeatDistance: Int {
        switch self {
        case .sparse: Int.max
        case .normal: 3000
        case .dense: 900
        }
    }
}

/// Настройки подсказок. Включён ли режим — на книгу (для книги на родном языке он
/// не нужен), уровень и плотность — читателя вообще: уровень языка не зависит от
/// книги, и подстраивать его в каждой было бы наказанием.
public struct WordWiseSettings: Hashable, Sendable {
    public var isEnabled: Bool
    public var level: WordWiseLevel
    public var density: WordWiseDensity

    public init(isEnabled: Bool = false, level: WordWiseLevel = .b1, density: WordWiseDensity = .normal) {
        self.isEnabled = isEnabled
        self.level = level
        self.density = density
    }

    private struct Shared: Codable {
        var level: WordWiseLevel
        var density: WordWiseDensity
    }

    private static let sharedKey = "wordwise.shared"

    private static func key(for book: UUID) -> String { "wordwise.book.\(book.uuidString)" }

    public static func load(book: UUID, defaults: UserDefaults = .standard) -> WordWiseSettings {
        let shared = defaults.data(forKey: sharedKey).flatMap { try? JSONDecoder().decode(Shared.self, from: $0) }
        return WordWiseSettings(
            isEnabled: defaults.bool(forKey: key(for: book)),
            level: shared?.level ?? .b1,
            density: shared?.density ?? .normal
        )
    }

    /// Уровень читателя без книги — для сложности книг на полке (ADR-087).
    public static func sharedLevel(defaults: UserDefaults = .standard) -> WordWiseLevel {
        load(book: UUID(uuidString: "00000000-0000-0000-0000-000000000000")!, defaults: defaults).level
    }

    /// Сменить только уровень, плотность — как была.
    public static func setSharedLevel(_ level: WordWiseLevel, defaults: UserDefaults = .standard) {
        let current = defaults.data(forKey: sharedKey).flatMap { try? JSONDecoder().decode(Shared.self, from: $0) }
        let shared = Shared(level: level, density: current?.density ?? .normal)
        if let data = try? JSONEncoder().encode(shared) { defaults.set(data, forKey: sharedKey) }
        NotificationCenter.default.post(name: levelDidChange, object: nil)
    }

    /// Уровень читателя сменился: сложность книг пересчитывается (ADR-087).
    public static let levelDidChange = Notification.Name("MBookWordWiseLevelDidChange")

    public func save(book: UUID, defaults: UserDefaults = .standard) {
        defaults.set(isEnabled, forKey: Self.key(for: book))
        let previous = Self.sharedLevel(defaults: defaults)
        if let data = try? JSONEncoder().encode(Shared(level: level, density: density)) {
            defaults.set(data, forKey: Self.sharedKey)
        }
        if previous != level { NotificationCenter.default.post(name: Self.levelDidChange, object: nil) }
    }
}

// MARK: - «Знаю»

/// Слова, которые читатель отметил как знакомые: подсказки для них не показываются
/// никогда, в какой бы книге они ни встретились. Хранятся по языку: «gift» в
/// английском и «Gift» в немецком — разные слова.
public struct WordWiseKnown {
    private let defaults: UserDefaults
    private static func key(_ language: String) -> String { "wordwise.known.\(language)" }
    /// Когда слово отметили (ADR-087): для графика «Словарный запас». У отметок,
    /// сделанных до этого, даты нет — они считаются начальным запасом.
    private static func datesKey(_ language: String) -> String { "wordwise.knownDates.\(language)" }

    /// Набор «знаю» изменился: сложность книг пересчитывается (ADR-087).
    public static let didChange = Notification.Name("MBookWordWiseKnownDidChange")

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public func words(language: String) -> Set<String> {
        Set(defaults.stringArray(forKey: Self.key(language)) ?? [])
    }

    /// Ключ слова → когда отметили; слов без даты здесь нет.
    public func dates(language: String) -> [String: Date] {
        let raw = defaults.dictionary(forKey: Self.datesKey(language)) as? [String: Double] ?? [:]
        return raw.mapValues { Date(timeIntervalSince1970: $0) }
    }

    public func insert(_ word: String, language: String, at date: Date = Date()) {
        var all = words(language: language)
        let key = WordWiseKey.make(word)
        guard all.insert(key).inserted else { return }
        defaults.set(all.sorted(), forKey: Self.key(language))
        var dates = defaults.dictionary(forKey: Self.datesKey(language)) as? [String: Double] ?? [:]
        dates[key] = date.timeIntervalSince1970
        defaults.set(dates, forKey: Self.datesKey(language))
        NotificationCenter.default.post(name: Self.didChange, object: nil)
    }

    public func remove(_ word: String, language: String) {
        var all = words(language: language)
        let key = WordWiseKey.make(word)
        guard all.remove(key) != nil else { return }
        defaults.set(all.sorted(), forKey: Self.key(language))
        var dates = defaults.dictionary(forKey: Self.datesKey(language)) as? [String: Double] ?? [:]
        dates[key] = nil
        defaults.set(dates, forKey: Self.datesKey(language))
        NotificationCenter.default.post(name: Self.didChange, object: nil)
    }

    public func removeAll(language: String) {
        defaults.removeObject(forKey: Self.key(language))
        defaults.removeObject(forKey: Self.datesKey(language))
        NotificationCenter.default.post(name: Self.didChange, object: nil)
    }
}

/// Ключ слова в «знаю», кэше переводов и словарике: без регистра и ширины, без
/// знаков по краям — как `VocabularyWord.key`.
public enum WordWiseKey {
    public static func make(_ word: String) -> String {
        word.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
            .folding(options: [.caseInsensitive, .widthInsensitive], locale: nil)
    }
}

// MARK: - Кэш переводов

/// Переводы слов на диске: по паре языков, лемма → перевод. Кэш общий на все книги
/// пары — слово не переводится дважды, в какой бы книге его ни встретили. Пустая
/// строка — «перевода нет» (система вернула то же слово): второй раз не спрашиваем.
/// Лежит в Caches: расходный, система вправе стереть.
///
///     Caches/wordwise/<исходный>-<перевод>.json
public struct WordTranslationCache: Sendable {
    public let root: URL

    public init(root: URL? = nil) {
        self.root = root ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("wordwise", isDirectory: true)
    }

    private func file(source: String, target: String) -> URL {
        let safe = { (code: String) in code.filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" } }
        return root.appendingPathComponent("\(safe(source))-\(safe(target)).json")
    }

    public func load(source: String, target: String) -> [String: String] {
        guard let data = try? Data(contentsOf: file(source: source, target: target)),
              let table = try? JSONDecoder().decode([String: String].self, from: data) else { return [:] }
        return table
    }

    public func save(_ table: [String: String], source: String, target: String) {
        let url = file(source: source, target: target)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(table).write(to: url, options: .atomic)
    }
}
