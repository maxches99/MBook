import Foundation

/// Проверка источника по правилам: правила разбираются и лента (`latest`) отдаёт
/// серии. Ею пользуются и `mbook-dump --rules … check`, и плановая проверка
/// исправности в приложении (ADR-075) — одна логика на двоих.
public enum RuleSourceProbe {
    public enum Outcome: Sendable, Equatable {
        /// Лента открылась, серий — столько.
        case ok(Int)
        /// Страница пришла, а серий на ней нет: сайт сменил вёрстку.
        case empty
        /// Правила не проходят проверку: селектор, регулярка или JSON-путь.
        case invalidRules(String)
        /// Сайт ответил ошибкой HTTP.
        case http(Int)
        /// Другая ошибка сайта: адрес не открывается, сайт пропал.
        case failed(String)
        /// Нет сети, обрыв, таймаут — не поломка источника.
        case offline
        /// Проверка «не робот» — её проходят в браузере, источник при этом жив.
        case browserCheck
        /// Ленты в правилах нет — проверять нечем.
        case noLatest

        /// Похоже на поломку правил или сайта.
        public var isFailure: Bool {
            switch self {
            case .empty, .invalidRules, .http, .failed: true
            case .ok, .offline, .browserCheck, .noLatest: false
            }
        }

        public var message: String {
            switch self {
            case .ok(let count): String(localized: "Лента открылась, серий: \(count)")
            case .empty: String(localized: "На странице ленты не нашлось ни одной серии — возможно, сайт сменил вёрстку.")
            case .invalidRules(let text): String(localized: "Правила не проходят проверку: \(text)")
            case .http(let code): String(localized: "Сайт ответил ошибкой \(code).")
            case .failed(let text): text
            case .offline: String(localized: "Нет соединения с интернетом.")
            case .browserCheck: String(localized: "Сайт просит пройти проверку «не робот».")
            case .noLatest: String(localized: "В правилах нет ленты (latest) — проверять нечем.")
            }
        }
    }

    /// Правила и первая страница ленты.
    public static func run(_ rules: RuleSource, client: RuleSourceClient) async -> Outcome {
        do {
            try rules.validate()
        } catch {
            return .invalidRules(RuleSource.describe(error))
        }
        guard rules.latest != nil else { return .noLatest }
        do {
            let result = try await client.latest()
            return result.entries.isEmpty ? .empty : .ok(result.entries.count)
        } catch {
            return classify(error)
        }
    }

    /// Ошибка запроса → исход. Сетевые сбои на нашей стороне поломкой не считаются;
    /// «сервер не найден» и «не подключиться» — считаются: так выглядит пропавший сайт.
    public static func classify(_ error: Error) -> Outcome {
        if let failure = error as? RuleSourceClient.Failure {
            switch failure {
            case .http(let code): return .http(code)
            case .browserCheck: return .browserCheck
            default: return .failed(failure.localizedDescription)
            }
        }
        if error is CancellationError { return .offline }
        if let url = error as? URLError {
            switch url.code {
            case .notConnectedToInternet, .networkConnectionLost, .timedOut, .dataNotAllowed,
                 .internationalRoamingOff, .callIsActive, .cancelled, .cannotLoadFromNetwork,
                 .backgroundSessionWasDisconnected:
                return .offline
            default:
                return .failed(url.localizedDescription)
            }
        }
        return .failed(error.localizedDescription)
    }
}

/// Исправность источника: сколько проверок подряд не удались и с какого дня.
/// Сломанным источник считается после `threshold` неудач подряд — одна пустая
/// страница или 503 ещё ничего не значат.
public struct RuleSourceHealth: Codable, Sendable, Hashable {
    public static let threshold = 3
    /// Плановая проверка — не чаще раза в сутки на источник.
    public static let interval: TimeInterval = 24 * 3600

    public var checkedAt: Date?
    public var lastSuccess: Date?
    /// Неудач подряд.
    public var failures: Int
    /// Первая неудача в нынешней серии — «сломался с».
    public var failingSince: Date?
    public var lastError: String?

    public init() {
        failures = 0
    }

    public var isBroken: Bool { failures >= Self.threshold }

    public func isDue(now: Date = Date()) -> Bool {
        guard let checkedAt else { return true }
        return now.timeIntervalSince(checkedAt) >= Self.interval
    }

    /// Учесть исход проверки. Нет сети и проверка «не робот» не меняют ничего —
    /// даже срок: проверка повторится при следующей возможности.
    public mutating func record(_ outcome: RuleSourceProbe.Outcome, at date: Date = Date()) {
        switch outcome {
        case .offline, .browserCheck:
            return
        case .noLatest:
            checkedAt = date
        case .ok:
            checkedAt = date
            lastSuccess = date
            failures = 0
            failingSince = nil
            lastError = nil
        case .empty, .invalidRules, .http, .failed:
            checkedAt = date
            failures += 1
            if failingSince == nil { failingSince = date }
            lastError = outcome.message
        }
    }
}

/// Исправность источников по их `id` — `rule-source-health.json` рядом со списком.
public actor RuleSourceHealthStore {
    private let url: URL
    private var cache: [String: RuleSourceHealth]?

    public init(root: URL) {
        url = root.appendingPathComponent("rule-source-health.json")
    }

    public func all() -> [String: RuleSourceHealth] {
        if let cache { return cache }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let loaded = (try? Data(contentsOf: url)).flatMap { try? decoder.decode([String: RuleSourceHealth].self, from: $0) } ?? [:]
        cache = loaded
        return loaded
    }

    public func health(_ id: String) -> RuleSourceHealth {
        all()[id] ?? RuleSourceHealth()
    }

    @discardableResult
    public func record(_ outcome: RuleSourceProbe.Outcome, for id: String, at date: Date = Date()) -> RuleSourceHealth {
        var list = all()
        var health = list[id] ?? RuleSourceHealth()
        health.record(outcome, at: date)
        list[id] = health
        try? write(list)
        return health
    }

    /// Источник удалён или правила заменены — начать счёт заново.
    public func reset(_ id: String) {
        var list = all()
        guard list.removeValue(forKey: id) != nil else { return }
        try? write(list)
    }

    private func write(_ list: [String: RuleSourceHealth]) throws {
        cache = list
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoder.encode(list).write(to: url, options: .atomic)
    }
}
