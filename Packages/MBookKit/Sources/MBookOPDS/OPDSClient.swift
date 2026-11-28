import Foundation

public enum OPDSError: Error, LocalizedError, Sendable, Equatable {
    case unauthorized
    case http(Int)
    case insecureRedirect
    case notABook(String)
    case unsupportedFormat
    /// Сайт каталога показал проверку «не робот» на этом адресе.
    case browserCheck(URL)

    public var errorDescription: String? {
        switch self {
        case .unauthorized:
            String(localized: "Каталог просит логин и пароль — или сохранённые не подходят. Укажите их в списке каталогов: свайп влево по каталогу → «Изменить».")
        case .http(let code):
            String(localized: "Сервер ответил ошибкой \(code).")
        case .insecureRedirect:
            String(localized: "Сервер перенаправил с защищённого адреса на незащищённый — запрос остановлен.")
        case .notABook(let preview):
            String(localized: "Вместо книги пришла страница — возможно, нужен вход на сайте.\n\(preview)")
        case .unsupportedFormat:
            String(localized: "Файл не похож ни на EPUB, ни на FB2.")
        case .browserCheck:
            String(localized: "Сайт каталога проверяет, что вы не робот. Пройдите проверку во встроенном браузере — дальше каталог откроется как обычно.")
        }
    }
}

/// Клиент каталога: фиды, поиск, загрузки. Логин и пароль отдаются только на
/// запрос сервера (401), не с каждым запросом — чтобы не рассылать их по
/// перенаправлениям на чужие хосты.
public final class OPDSClient: Sendable {
    public struct Credentials: Sendable, Hashable {
        public let user: String
        public let password: String
        public init(user: String, password: String) {
            self.user = user
            self.password = password
        }
    }

    private let session: URLSession
    private let policy: RequestPolicy

    /// `protocolClasses` — подменная сеть в тестах.
    public init(credentials: Credentials? = nil, timeout: TimeInterval = 30, protocolClasses: [AnyClass]? = nil) {
        let configuration = URLSessionConfiguration.default
        if let protocolClasses { configuration.protocolClasses = protocolClasses }
        configuration.timeoutIntervalForRequest = timeout
        configuration.httpAdditionalHeaders = [
            "Accept": "application/atom+xml;profile=opds-catalog, application/opds+json, application/atom+xml, application/xml;q=0.9, */*;q=0.5",
            "User-Agent": "MBook/0.1 (iOS; OPDS)",
        ]
        configuration.urlCache = URLCache(memoryCapacity: 8 << 20, diskCapacity: 64 << 20)
        policy = RequestPolicy(credentials: credentials)
        session = URLSession(configuration: configuration, delegate: policy, delegateQueue: nil)
    }

    deinit { session.finishTasksAndInvalidate() }

    // MARK: - Фиды

    public func feed(at url: URL) async throws -> OPDSFeed {
        let (data, response) = try await load(url)
        return try OPDSParser.parse(data, url: response.url ?? url)
    }

    /// Адрес выдачи поиска: шаблон берётся из фида или из описания OpenSearch.
    public func searchURL(for search: OPDSSearch, query: String, feedURL: URL? = nil) async throws -> URL? {
        let url: URL?
        switch search {
        case .template(let template):
            url = OpenSearch.url(from: template, query: query)
        case .description(let description):
            let (data, response) = try await load(description)
            guard let template = OpenSearch.template(fromDescription: data, base: response.url ?? description) else {
                return nil
            }
            url = OpenSearch.url(from: template, query: query)
        }
        return url.map { Self.upgradingScheme($0, like: feedURL) }
    }

    /// Каталог по https, а его описание поиска ведёт на http (так у Gutenberg):
    /// идём тем же хостом по https — на незащищённое соединение не опускаемся.
    public static func upgradingScheme(_ url: URL, like reference: URL?) -> URL {
        guard reference?.scheme?.lowercased() == "https", url.scheme?.lowercased() == "http",
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        components.scheme = "https"
        if components.port == 80 { components.port = nil }
        return components.url ?? url
    }

    public func data(at url: URL) async throws -> Data {
        try await load(url).0
    }

    /// Пропускает ли сайт уже без проверки: `false` — только если снова проверка.
    public func passesBrowserCheck(_ url: URL) async -> Bool {
        do {
            _ = try await load(url)
            return true
        } catch OPDSError.browserCheck {
            return false
        } catch {
            return true
        }
    }

    /// Запрос с User-Agent браузера, в котором сайт пропустил приложение:
    /// пропуск (cookie в общем хранилище) сайт принимает только вместе с ним.
    static func request(_ url: URL) -> URLRequest {
        var request = URLRequest(url: url)
        if let agent = SiteCheck.userAgent(for: url.host()) {
            request.setValue(agent, forHTTPHeaderField: "User-Agent")
        }
        return request
    }

    private func load(_ url: URL) async throws -> (Data, HTTPURLResponse) {
        do {
            let (data, response) = try await session.data(for: Self.request(url))
            try Self.rejectCheck(response, body: data, requested: url)
            let http = try validate(response)
            return (data, http)
        } catch let error as URLError where error.code == .userCancelledAuthentication
            || error.code == .userAuthenticationRequired {
            throw OPDSError.unauthorized
        }
    }

    /// Страница проверки вместо ответа — своя ошибка, а не «нужен пароль»:
    /// Cloudflare отвечает тем же 403.
    static func rejectCheck(_ response: URLResponse, body: Data, requested url: URL) throws {
        guard let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) else { return }
        let html = String(decoding: body.prefix(64 * 1024), as: UTF8.self)
        let redirected = http.url.map { $0 != url } ?? false
        if SiteCheck.isCheck(status: http.statusCode, html: html, redirected: redirected) {
            throw OPDSError.browserCheck(url)
        }
    }

    private func validate(_ response: URLResponse) throws -> HTTPURLResponse {
        guard let http = response as? HTTPURLResponse else { return HTTPURLResponse() }
        switch http.statusCode {
        case 200..<300: return http
        case 401, 403: throw OPDSError.unauthorized
        default: throw OPDSError.http(http.statusCode)
        }
    }

    // MARK: - Загрузка

    /// Скачивает книгу во временный файл с правильным расширением. Что пришло,
    /// определяется по содержимому, а не по заголовкам: сервер легко отдаёт
    /// HTML-страницу входа с кодом 200.
    public func download(
        _ url: URL, progress: @escaping @Sendable (Double) -> Void
    ) async throws -> URL {
        let delegate = DownloadProgress(onProgress: progress)
        let (location, response) = try await session.download(for: Self.request(url), delegate: delegate)
        if let head = try? FileHandle(forReadingFrom: location).read(upToCount: 64 * 1024) {
            try Self.rejectCheck(response, body: head, requested: url)
        }
        _ = try validate(response)
        let directory = FileManager.default.temporaryDirectory
        return try BookFile.stage(location, suggestedName: response.suggestedFilename, into: directory)
    }
}

/// Скачанный файл книги: проверка по содержимому и перенос на постоянное место.
public enum BookFile {
    /// Переносит скачанное в свою папку внутри `directory` с правильным расширением.
    /// Что пришло, определяется по содержимому, а не по заголовкам: сервер легко
    /// отдаёт HTML-страницу входа с кодом 200. Не книга — файл удаляется.
    public static func stage(_ location: URL, suggestedName: String?, into directory: URL) throws -> URL {
        let handle = try FileHandle(forReadingFrom: location)
        let head = (try? handle.read(upToCount: 4096)) ?? Data()
        // Оглавление ZIP — в конце файла: там видно, EPUB это или FB2.ZIP.
        let size = (try? handle.seekToEnd()) ?? 0
        try? handle.seek(toOffset: size > 131_072 ? size - 131_072 : 0)
        let tail = (try? handle.readToEnd()) ?? Data()
        try? handle.close()

        var format = BookSniffer.format(of: head)
        if format == .zip { format = BookSniffer.zipContents(tail) }
        let fileExtension: String
        switch format {
        case .epub: fileExtension = "epub"
        case .fb2: fileExtension = "fb2"
        case .zip: fileExtension = "fb2.zip"
        case .cbz: fileExtension = "cbz"
        case .html(let preview):
            try? FileManager.default.removeItem(at: location)
            throw OPDSError.notABook(preview)
        case .unknown:
            try? FileManager.default.removeItem(at: location)
            throw OPDSError.unsupportedFormat
        }

        let name = (suggestedName.map { ($0 as NSString).deletingPathExtension } ?? "")
            .replacingOccurrences(of: "/", with: "-")
        let target = directory.appendingPathComponent("opds-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let file = target.appendingPathComponent("\(name.isEmpty ? "book" : name).\(fileExtension)")
        try FileManager.default.moveItem(at: location, to: file)
        return file
    }
}

/// Что лежит в скачанном файле — по первым байтам.
public enum BookSniffer {
    public enum Kind: Equatable, Sendable {
        case epub, fb2, zip, cbz, html(String), unknown
    }

    public static func format(of head: Data) -> Kind {
        let bytes = [UInt8](head.prefix(4))
        if bytes.starts(with: [0x50, 0x4B, 0x03, 0x04]) {
            // EPUB кладёт `mimetype` первым файлом без сжатия — видно в заголовке.
            let text = String(decoding: head.prefix(120), as: UTF8.self)
            return text.contains("application/epub+zip") ? .epub : .zip
        }
        let text = String(decoding: head, as: UTF8.self).lowercased()
        if text.contains("<fictionbook") { return .fb2 }
        if text.contains("<html") || text.contains("<!doctype html") {
            let stripped = text.replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
                .split(whereSeparator: \.isWhitespace).joined(separator: " ")
            return .html(String(stripped.prefix(200)))
        }
        // FB2 в windows-1251 без BOM: декларация всё равно ASCII.
        if text.hasPrefix("<?xml"), text.contains("fictionbook") { return .fb2 }
        return .unknown
    }

    /// ZIP по оглавлению: EPUB, если есть `META-INF/container.xml` (упаковщики
    /// часто кладут `mimetype` не первым, и по заголовку его не видно); FB2.ZIP,
    /// если внутри `.fb2`; CBZ, если внутри картинки (хотя бы две — одна
    /// фотография в архиве ещё не комикс); иначе — не книга.
    public static func zipContents(_ tail: Data) -> Kind {
        let names = String(decoding: tail, as: UTF8.self)
        if names.contains("META-INF/container.xml") { return .epub }
        let lowercased = names.lowercased()
        if lowercased.contains(".fb2") { return .zip }
        let images = lowercased.matches(of: /\.(jpe?g|png|gif|webp|heic|bmp)/).count
        if images >= 2 { return .cbz }
        return .unknown
    }
}

/// Правила запросов: логин по вызову сервера, не больше пяти перенаправлений,
/// и никогда — с https на http.
final class RequestPolicy: NSObject, URLSessionTaskDelegate, Sendable {
    let credentials: OPDSClient.Credentials?
    private let redirects = LockedCounter()
    static let redirectLimit = 5

    init(credentials: OPDSClient.Credentials?) {
        self.credentials = credentials
    }

    static func allowsRedirect(from source: URL?, to target: URL?, count: Int) -> Bool {
        guard count <= redirectLimit else { return false }
        if source?.scheme?.lowercased() == "https", target?.scheme?.lowercased() == "http" { return false }
        return true
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        let count = redirects.increment(task.taskIdentifier)
        return Self.allowsRedirect(from: response.url, to: request.url, count: count) ? request : nil
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge
    ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        let method = challenge.protectionSpace.authenticationMethod
        guard method == NSURLAuthenticationMethodHTTPBasic || method == NSURLAuthenticationMethodHTTPDigest else {
            return (.performDefaultHandling, nil)
        }
        // Пароля нет или он не подошёл: отдаём серверу его же ответ 401, а не
        // отменяем запрос — иначе вместо «нужен логин» человек видит «отменено».
        // Второй раз тот же пароль не пробуем: сервер забанит за перебор.
        guard let credentials, challenge.previousFailureCount == 0 else {
            return (.rejectProtectionSpace, nil)
        }
        return (.useCredential, URLCredential(user: credentials.user, password: credentials.password, persistence: .forSession))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        redirects.reset(task.taskIdentifier)
    }
}

final class DownloadProgress: NSObject, URLSessionDownloadDelegate, Sendable {
    let onProgress: @Sendable (Double) -> Void

    init(onProgress: @escaping @Sendable (Double) -> Void) {
        self.onProgress = onProgress
    }

    func urlSession(
        _ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64
    ) {
        guard totalBytesExpectedToWrite > 0 else { return }
        onProgress(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}
}

final class LockedCounter: @unchecked Sendable {
    private var counts: [Int: Int] = [:]
    private let lock = NSLock()

    func increment(_ key: Int) -> Int {
        lock.lock()
        defer { lock.unlock() }
        counts[key, default: 0] += 1
        return counts[key]!
    }

    func reset(_ key: Int) {
        lock.lock()
        counts[key] = nil
        lock.unlock()
    }
}
