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
    static let defaultSpacing: [String: Duration] = [
        "api.fantlab.ru": .seconds(1),
        "fantlab.ru": .milliseconds(500),
        "openlibrary.org": .milliseconds(500),
        "covers.openlibrary.org": .milliseconds(200),
    ]

    private let session: URLSession
    private let cacheDirectory: URL?
    private let maxAge: TimeInterval
    private let spacing: [String: Duration]
    private let fallbackSpacing: Duration
    private var memory: [URL: Data] = [:]
    private var nextSlot: [String: ContinuousClock.Instant] = [:]

    public init(
        cacheDirectory: URL?, maxAge: TimeInterval = 7 * 86400, protocolClasses: [AnyClass]? = nil,
        spacing: [String: Duration]? = nil, fallbackSpacing: Duration = .milliseconds(500)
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
    }

    /// Ответ по адресу: из памяти, из свежего кэша или из сети.
    public func data(_ url: URL) async throws -> Data {
        if let cached = memory[url] { return cached }
        let file = cacheFile(url)
        let stale = file.flatMap { try? Data(contentsOf: $0) }
        if let stale, let file, isFresh(file) {
            remember(stale, for: url)
            return stale
        }
        do {
            let data = try await fetch(url)
            remember(data, for: url)
            if let file {
                try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? data.write(to: file, options: .atomic)
            }
            return data
        } catch let error as MetadataError {
            // Старое лучше, чем ничего: без сети карточка всё равно откроется.
            if let stale, error != .notFound { return stale }
            throw error
        }
    }

    private func fetch(_ url: URL, attempt: Int = 0) async throws -> Data {
        try await waitForSlot(url.host() ?? "")
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(from: url)
        } catch let error as URLError {
            switch error.code {
            case .notConnectedToInternet, .networkConnectionLost, .cannotFindHost, .cannotConnectToHost,
                 .dataNotAllowed, .internationalRoamingOff, .timedOut, .dnsLookupFailed:
                throw MetadataError.offline
            case .cancelled:
                throw CancellationError()
            default:
                throw MetadataError.network(error.localizedDescription)
            }
        }
        guard let http = response as? HTTPURLResponse else { return data }
        switch http.statusCode {
        case 200..<300:
            return data
        case 404:
            throw MetadataError.notFound
        case 429, 503:
            // Просят подождать — ждём, если недолго, и пробуем ещё раз.
            let wait = http.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init) ?? 5
            guard attempt == 0, wait <= 20 else { throw MetadataError.rateLimited }
            try await Task.sleep(for: .seconds(wait))
            return try await fetch(url, attempt: attempt + 1)
        default:
            throw MetadataError.http(http.statusCode)
        }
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

    private func remember(_ data: Data, for url: URL) {
        if memory.count > 300 { memory.removeAll() }
        memory[url] = data
    }

    private func cacheFile(_ url: URL) -> URL? {
        guard let cacheDirectory else { return nil }
        let name = SHA256.hash(data: Data(url.absoluteString.utf8)).map { String(format: "%02x", $0) }.joined()
        return cacheDirectory.appendingPathComponent(name)
    }

    private func isFresh(_ file: URL) -> Bool {
        guard let date = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date else { return false }
        return Date().timeIntervalSince(date) < maxAge
    }
}
