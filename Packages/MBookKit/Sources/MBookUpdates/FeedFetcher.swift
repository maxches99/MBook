import Foundation

/// Вежливая сеть для лент: условные запросы (`ETag`, `If-Modified-Since`), честный
/// User-Agent, потолок размера ответа, разбор `Retry-After`.
public struct FeedFetcher: Sendable {
    public enum Outcome: Sendable {
        /// 304: с прошлого раза ничего не менялось.
        case notModified
        case fetched(Response)
    }

    public struct Response: Sendable {
        public var data: Data
        public var url: URL
        public var etag: String?
        public var lastModified: String?
        /// `charset` из `Content-Type`.
        public var charset: String?
        public var contentType: String?
    }

    public enum Failure: LocalizedError, Sendable, Equatable {
        case status(Int, retryAfter: TimeInterval?)
        case tooLarge
        case network(String)

        public var errorDescription: String? {
            switch self {
            case .status(let code, _): String(localized: "Сайт ответил ошибкой \(code)")
            case .tooLarge: String(localized: "Ответ слишком большой")
            case .network(let message): message
            }
        }

        /// Через сколько просит вернуться сервер (`429`, `503`).
        public var retryAfter: TimeInterval? {
            if case .status(_, let value) = self { return value }
            return nil
        }
    }

    /// Ленты и страницы больше этого не разбираем.
    public static let maxBytes = 6 << 20
    public static let userAgent = "MBook/1.0 (feed reader)"

    private let session: URLSession

    public init(session: URLSession = FeedFetcher.makeSession()) {
        self.session = session
    }

    /// Свой кэш — в записи подписки (ETag), системный кэш не нужен: он бы отдал
    /// устаревшую ленту без спроса.
    public static func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 25
        configuration.timeoutIntervalForResource = 60
        configuration.httpMaximumConnectionsPerHost = 2
        return URLSession(configuration: configuration)
    }

    public func get(_ url: URL, etag: String? = nil, lastModified: String? = nil, accept: String? = nil, referer: URL? = nil) async throws -> Outcome {
        var request = URLRequest(url: url, timeoutInterval: 25)
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(accept ?? "application/rss+xml, application/atom+xml, application/xml;q=0.9, text/xml;q=0.8, */*;q=0.5", forHTTPHeaderField: "Accept")
        request.setValue("gzip, deflate", forHTTPHeaderField: "Accept-Encoding")
        if let etag { request.setValue(etag, forHTTPHeaderField: "If-None-Match") }
        if let lastModified { request.setValue(lastModified, forHTTPHeaderField: "If-Modified-Since") }
        if let referer { request.setValue(referer.absoluteString, forHTTPHeaderField: "Referer") }

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let error as URLError where error.code == .cancelled {
            throw error
        } catch {
            throw Failure.network(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else { throw Failure.network(String(localized: "Нет ответа")) }
        if http.statusCode == 304 { return .notModified }
        guard (200..<300).contains(http.statusCode) else {
            throw Failure.status(http.statusCode, retryAfter: Self.retryAfter(http.value(forHTTPHeaderField: "Retry-After")))
        }
        guard data.count <= Self.maxBytes else { throw Failure.tooLarge }
        let contentType = http.value(forHTTPHeaderField: "Content-Type")
        return .fetched(Response(
            data: data, url: http.url ?? url,
            etag: http.value(forHTTPHeaderField: "ETag"),
            lastModified: http.value(forHTTPHeaderField: "Last-Modified"),
            charset: Self.charset(contentType), contentType: contentType
        ))
    }

    /// `Retry-After`: секунды или дата HTTP. Больше суток не слушаем.
    static func retryAfter(_ value: String?, now: Date = Date()) -> TimeInterval? {
        guard let value = value?.trimmingCharacters(in: .whitespaces), !value.isEmpty else { return nil }
        if let seconds = TimeInterval(value) { return min(max(seconds, 0), 24 * 3600) }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        guard let date = formatter.date(from: value) else { return nil }
        return min(max(date.timeIntervalSince(now), 0), 24 * 3600)
    }

    static func charset(_ contentType: String?) -> String? {
        guard let contentType, let range = contentType.range(of: #"charset\s*=\s*["']?([A-Za-z0-9_\-:.]+)"#, options: [.regularExpression, .caseInsensitive]) else { return nil }
        return String(contentType[range]).replacingOccurrences(of: #"charset\s*=\s*["']?"#, with: "", options: [.regularExpression, .caseInsensitive])
    }
}
