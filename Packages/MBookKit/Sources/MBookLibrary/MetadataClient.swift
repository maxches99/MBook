import CryptoKit
import Foundation

/// Сеть для сведений о книгах — вежливо: представляемся по имени, к одному
/// сайту не чаще раза в интервал, ответы кэшируются на неделю (в Caches).
/// Без сети отдаётся то, что уже было в кэше, пусть и старое; нет и его —
/// понятная ошибка, а не зависание.
public actor MetadataClient {
    /// Сервисы просят, чтобы программы подписывались: так их можно отличить от робота.
    public static let userAgent = "MBook/1.0 (e-book reader; book metadata lookup)"

    /// Один на приложение: иначе два экрана вместе превысили бы частоту запросов.
    public static let shared = MetadataClient(cacheDirectory: FileManager.default
        .urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("MetadataLookup", isDirectory: true))

    /// Пауза между запросами к одному хосту. FantLab — сайт энтузиастов, к нему реже.
    /// Комиксы (ADR-092): Metron пускает 20 запросов в минуту, AniList сейчас — 30,
    /// ComicVine просит не частить и считает запросы по часу (см. `defaultQuotas`).
    static let defaultSpacing: [String: Duration] = [
        "api.fantlab.ru": .seconds(1),
        "fantlab.ru": .milliseconds(500),
        "openlibrary.org": .milliseconds(500),
        "covers.openlibrary.org": .milliseconds(200),
        "metron.cloud": .milliseconds(3100),
        "static.metron.cloud": .milliseconds(200),
        "comicvine.gamespot.com": .seconds(1),
        "api.mangaupdates.com": .seconds(1),
        "cdn.mangaupdates.com": .milliseconds(200),
        "graphql.anilist.co": .milliseconds(2100),
        "s4.anilist.co": .milliseconds(200),
    ]

    /// Сколько запросов к разделу API за окно. ComicVine — 200 в час на ресурс
    /// (`search`, `issues`, `issue`, `volume`), берём с запасом: дальше он блокирует ключ.
    public struct Quota: Sendable {
        public var limit: Int
        public var window: TimeInterval

        public init(limit: Int, window: TimeInterval) {
            self.limit = limit
            self.window = window
        }
    }

    static let defaultQuotas: [String: Quota] = ["comicvine.gamespot.com": Quota(limit: 190, window: 3600)]

    private let session: URLSession
    private let cacheDirectory: URL?
    private let maxAge: TimeInterval
    private let spacing: [String: Duration]
    private let fallbackSpacing: Duration
    private let quotas: [String: Quota]
    private var memory: [String: Data] = [:]
    private var nextSlot: [String: ContinuousClock.Instant] = [:]
    /// Когда уходили запросы к разделам с квотой: ключ — «хост/раздел». Хранится
    /// рядом с кэшем: перезапуск приложения не обнуляет счёт ComicVine.
    private var usage: [String: [Date]]?

    public init(
        cacheDirectory: URL?, maxAge: TimeInterval = 7 * 86400, protocolClasses: [AnyClass]? = nil,
        spacing: [String: Duration]? = nil, fallbackSpacing: Duration = .milliseconds(500),
        quotas: [String: Quota]? = nil
    ) {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 60
        configuration.httpAdditionalHeaders = ["User-Agent": Self.userAgent, "Accept": "application/json"]
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        if let protocolClasses { configuration.protocolClasses = protocolClasses }
        session = URLSession(configuration: configuration)
        self.cacheDirectory = cacheDirectory
        self.maxAge = maxAge
        self.spacing = spacing ?? Self.defaultSpacing
        self.fallbackSpacing = fallbackSpacing
        self.quotas = quotas ?? Self.defaultQuotas
    }

    /// Ответ по адресу: из памяти, из свежего кэша или из сети.
    public func data(_ url: URL) async throws -> Data {
        try await data(MetadataRequest(url: url))
    }

    /// Запрос с заголовками или телом (POST у MangaUpdates и AniList, токен Metron).
    /// Ключ кэша — без секретов: ключ ComicVine в адресе и токен в заголовке в него не входят.
    public func data(_ request: MetadataRequest) async throws -> Data {
        let key = request.cacheKey
        if let cached = memory[key] { return cached }
        let file = cacheFile(key)
        let stale = file.flatMap { try? Data(contentsOf: $0) }
        if let stale, let file, isFresh(file) {
            remember(stale, for: key)
            return stale
        }
        do {
            let data = try await fetch(request)
            // Ответ «ошибка» с кодом 200 (ComicVine: неверный ключ, лимит) в кэш не кладём.
            try request.validate?(data)
            remember(data, for: key)
            if let file {
                try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? data.write(to: file, options: .atomic)
            }
            return data
        } catch let error as MetadataError {
            // Старое лучше, чем ничего: без сети карточка всё равно откроется.
            if let stale, error.allowsStaleCache { return stale }
            throw error
        }
    }

    private func fetch(_ request: MetadataRequest, attempt: Int = 0) async throws -> Data {
        let host = request.url.host() ?? ""
        try spendQuota(request.url)
        try await waitForSlot(host)
        var urlRequest = URLRequest(url: request.url)
        urlRequest.httpMethod = request.method
        urlRequest.httpBody = request.body
        for (name, value) in request.headers { urlRequest.setValue(value, forHTTPHeaderField: name) }
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: urlRequest)
        } catch let error as URLError {
            switch error.code {
            case .notConnectedToInternet, .networkConnectionLost, .cannotFindHost, .cannotConnectToHost,
                 .dataNotAllowed, .internationalRoamingOff, .timedOut, .dnsLookupFailed:
                throw MetadataError.offline
            case .cancelled:
                throw CancellationError()
            case .userAuthenticationRequired:
                throw MetadataError.unauthorized
            default:
                throw MetadataError.network(error.localizedDescription)
            }
        }
        guard let http = response as? HTTPURLResponse else { return data }
        switch http.statusCode {
        case 200..<300:
            return data
        case 401, 403:
            throw MetadataError.unauthorized
        case 404:
            throw MetadataError.notFound
        case 420, 429, 503:
            // Просят подождать — ждём, если недолго, и пробуем ещё раз; без
            // `Retry-After` — 5 с, потом 10 (отступ растёт). Очередь к хосту
            // сдвигается тоже: остальные запросы не ломятся следом.
            let wait = http.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init) ?? 5 * pow(2, Double(attempt))
            guard attempt < 2, wait <= 20 else { throw MetadataError.rateLimited }
            postpone(host, by: wait)
            try await Task.sleep(for: .seconds(wait))
            return try await fetch(request, attempt: attempt + 1)
        default:
            throw MetadataError.http(http.statusCode)
        }
    }

    private func postpone(_ host: String, by seconds: Double) {
        let until = ContinuousClock().now.advanced(by: .milliseconds(Int(seconds * 1000)))
        nextSlot[host] = max(nextSlot[host] ?? until, until)
    }

    // MARK: - Квота

    /// Раздел API для счёта: `/api/issues/…` → «comicvine.gamespot.com/issues».
    static func quotaKey(_ url: URL) -> String {
        let parts = url.path.split(separator: "/").map(String.init)
        let resource = parts.firstIndex(of: "api").flatMap { parts.indices.contains($0 + 1) ? parts[$0 + 1] : nil } ?? ""
        return "\(url.host() ?? "")/\(resource)"
    }

    /// Учесть запрос; квота исчерпана — ошибка с тем, сколько ждать, запрос не уходит.
    /// Картинки (не `/api/`) не считаются.
    private func spendQuota(_ url: URL, now: Date = Date()) throws {
        guard let host = url.host(), let quota = quotas[host], url.path.contains("/api/") else { return }
        let key = Self.quotaKey(url)
        var all = loadUsage()
        let recent = (all[key] ?? []).filter { now.timeIntervalSince($0) < quota.window }
        if recent.count >= quota.limit, let oldest = recent.min() {
            all[key] = recent
            usage = all
            let minutes = max(1, Int(((quota.window - now.timeIntervalSince(oldest)) / 60).rounded(.up)))
            throw MetadataError.quota(minutes: minutes)
        }
        all[key] = recent + [now]
        usage = all
        saveUsage(all)
    }

    /// Сколько запросов осталось к разделу на этот час — для тестов и подсказок.
    public func remainingQuota(_ url: URL, now: Date = Date()) -> Int? {
        guard let host = url.host(), let quota = quotas[host] else { return nil }
        let recent = (loadUsage()[Self.quotaKey(url)] ?? []).filter { now.timeIntervalSince($0) < quota.window }
        return max(0, quota.limit - recent.count)
    }

    private var usageFile: URL? { cacheDirectory?.appendingPathComponent("quota.json") }

    private func loadUsage() -> [String: [Date]] {
        if let usage { return usage }
        let loaded = usageFile.flatMap { try? Data(contentsOf: $0) }
            .flatMap { try? JSONDecoder().decode([String: [Date]].self, from: $0) } ?? [:]
        usage = loaded
        return loaded
    }

    private func saveUsage(_ value: [String: [Date]]) {
        guard let usageFile, let data = try? JSONEncoder().encode(value) else { return }
        try? FileManager.default.createDirectory(at: usageFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: usageFile, options: .atomic)
    }

    /// Очередь к хосту: место занимается до сна, поэтому параллельные запросы
    /// выстраиваются друг за другом, а не просыпаются разом.
    private func waitForSlot(_ host: String) async throws {
        let clock = ContinuousClock()
        let now = clock.now
        let slot = max(now, nextSlot[host] ?? now)
        nextSlot[host] = slot.advanced(by: spacing[host] ?? fallbackSpacing)
        if slot > now { try await Task.sleep(until: slot, clock: clock) }
    }

    private func remember(_ data: Data, for key: String) {
        if memory.count > 300 { memory.removeAll() }
        memory[key] = data
    }

    private func cacheFile(_ key: String) -> URL? {
        guard let cacheDirectory else { return nil }
        let name = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        return cacheDirectory.appendingPathComponent(name)
    }

    private func isFresh(_ file: URL) -> Bool {
        guard let date = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date else { return false }
        return Date().timeIntervalSince(date) < maxAge
    }
}

/// Запрос к сервису сведений: адрес, метод, тело, заголовки и проверка ответа
/// до того, как он ляжет в кэш.
public struct MetadataRequest: Sendable {
    public var url: URL
    public var method: String
    public var body: Data?
    public var headers: [String: String]
    /// Ключ кэша: адрес без секретов и тело запроса.
    public var cacheKey: String
    public var validate: (@Sendable (Data) throws -> Void)?

    public init(url: URL, method: String = "GET", body: Data? = nil, headers: [String: String] = [:],
                secretQueryItems: Set<String> = [], validate: (@Sendable (Data) throws -> Void)? = nil) {
        self.url = url
        self.method = method
        self.body = body
        self.headers = headers
        self.validate = validate
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        if !secretQueryItems.isEmpty {
            let items = components?.queryItems?.filter { !secretQueryItems.contains($0.name) }
            components?.queryItems = items
        }
        let address = components?.url?.absoluteString ?? url.absoluteString
        cacheKey = body.map { address + "\n" + String(decoding: $0, as: UTF8.self) } ?? address
    }
}
