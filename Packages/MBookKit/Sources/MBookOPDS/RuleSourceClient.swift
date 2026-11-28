import Foundation
import MBookDomain
import MBookFormatEPUB

/// Запросы к сайту источника по его правилам: свои заголовки и cookies, кодировка
/// сайта, пауза между запросами. Сессия своя — cookies источника не смешиваются
/// с остальными.
public actor RuleSourceClient {
    public enum Failure: LocalizedError, Equatable {
        case http(Int)
        case notSupported(String)
        case noPages
        case notAnImage
        /// Сайт показал проверку «не робот» — её проходят во встроенном браузере,
        /// начиная с этого адреса.
        case browserCheck(URL)

        public var errorDescription: String? {
            switch self {
            case .http(let code): String(localized: "Сайт ответил ошибкой \(code).")
            case .notSupported(let what): String(localized: "В правилах источника нет раздела «\(what)».")
            case .noPages: String(localized: "На странице главы не нашлось картинок — проверьте правило pages.")
            case .notAnImage: String(localized: "Вместо картинки сайт прислал страницу — возможно, нужен Referer или cookies.")
            case .browserCheck: String(localized: "Сайт проверяет, что вы не робот. Пройдите проверку во встроенном браузере — дальше источник откроется как обычно.")
            }
        }
    }

    public static let defaultUserAgent =
        "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"

    public nonisolated let rules: RuleSource
    private let session: URLSession
    /// Свои cookies: отдельный `HTTPCookieStorage()` вне общего хранилища
    /// ничего не запоминает.
    private var cookies: [HTTPCookie] = []
    private var lastRequest: ContinuousClock.Instant?
    /// User-Agent браузера, в котором пройдена проверка: её cookie сайт
    /// принимает только вместе с ним.
    private var browserUserAgent: String?
    /// Подразделы по адресу страницы, где их нашли: списки меняются редко.
    private var filterCache: [URL: [RuleSourceFilterGroup]] = [:]

    /// `configuration` — для тестов с подменой протокола.
    public init(rules: RuleSource, configuration: URLSessionConfiguration = .ephemeral) {
        self.rules = rules
        let configuration = configuration.copy() as! URLSessionConfiguration
        var jar: [HTTPCookie] = []
        if let host = rules.baseURL.host() {
            for (name, value) in rules.cookies ?? [:] {
                let cookie = HTTPCookie(properties: [
                    .domain: host.hasPrefix("www.") ? String(host.dropFirst(3)) : "." + host,
                    .path: "/", .name: name, .value: value,
                    .expires: Date().addingTimeInterval(365 * 24 * 3600),
                ])
                if let cookie { jar.append(cookie) }
            }
        }
        // Cookies ведём сами: так их видно и в заголовке запроса, и подменному
        // протоколу в тестах, а ответы сайта с Set-Cookie доходят до хранилища.
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        cookies = jar
        session = URLSession(configuration: configuration, delegate: SecureRedirects(), delegateQueue: nil)
    }

    deinit { session.finishTasksAndInvalidate() }

    /// User-Agent запросов: из правил, иначе браузера с пройденной проверкой.
    public var userAgent: String { rules.userAgent ?? browserUserAgent ?? Self.defaultUserAgent }

    /// Сессия из встроенного браузера после проверки «не робот»: её cookies и
    /// User-Agent. Cookies с теми же именами заменяются.
    public func adoptBrowserSession(cookies browserCookies: [HTTPCookie], userAgent: String?) {
        for cookie in browserCookies {
            cookies.removeAll { $0.name == cookie.name && $0.domain == cookie.domain && $0.path == cookie.path }
            cookies.append(cookie)
        }
        if let userAgent, !userAgent.isEmpty { browserUserAgent = userAgent }
    }

    /// Пропускает ли сайт уже без проверки: `false` — только если снова проверка,
    /// остальные ошибки пусть покажет сам экран источника.
    public func passesBrowserCheck(_ url: URL) async -> Bool {
        do {
            _ = try await fetch(url, referer: rules.baseURL.absoluteString)
            return true
        } catch Failure.browserCheck {
            return false
        } catch {
            return true
        }
    }

    // MARK: - Сеть

    struct Response {
        let data: Data
        let url: URL
        let contentType: String?
    }

    func fetch(_ url: URL, method: String = "GET", body: String? = nil, referer: String? = nil) async throws -> Response {
        if let delay = rules.requestDelay, delay > 0, let lastRequest {
            let wait = lastRequest + .milliseconds(Int(delay * 1000)) - .now
            if wait > .zero { try await Task.sleep(for: wait) }
        }
        lastRequest = .now

        var request = URLRequest(url: url, timeoutInterval: 60)
        request.httpMethod = method.uppercased()
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        for (name, value) in rules.headers ?? [:] { request.setValue(value, forHTTPHeaderField: name) }
        if let referer { request.setValue(referer, forHTTPHeaderField: "Referer") }
        request.httpShouldHandleCookies = false
        for (name, value) in HTTPCookie.requestHeaderFields(with: cookies(for: url)) {
            request.setValue(value, forHTTPHeaderField: name)
        }
        if let body, request.httpMethod == "POST" {
            request.httpBody = Data(body.utf8)
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await session.data(for: request)
        let http = response as? HTTPURLResponse
        if let http, let fields = http.allHeaderFields as? [String: String], let responseURL = http.url {
            for cookie in HTTPCookie.cookies(withResponseHeaderFields: fields, for: responseURL) {
                cookies.removeAll { $0.name == cookie.name && $0.domain == cookie.domain && $0.path == cookie.path }
                cookies.append(cookie)
            }
        }
        if let code = http?.statusCode, !(200..<300).contains(code) {
            let html = String(decoding: data.prefix(64 * 1024), as: UTF8.self)
            let redirected = response.url.map { $0 != url } ?? false
            if RuleSourceParser.isBrowserCheck(status: code, html: html, redirected: redirected, forced: rules.browserCheck == true) {
                throw Failure.browserCheck(url)
            }
            throw Failure.http(code)
        }
        return Response(data: data, url: response.url ?? url, contentType: http?.value(forHTTPHeaderField: "Content-Type"))
    }

    func cookies(for url: URL) -> [HTTPCookie] {
        guard let host = url.host()?.lowercased() else { return [] }
        let path = url.path().isEmpty ? "/" : url.path()
        let now = Date()
        return cookies.filter { cookie in
            let domain = cookie.domain.lowercased()
            let bare = domain.hasPrefix(".") ? String(domain.dropFirst()) : domain
            let hostMatches = host == bare || host.hasSuffix("." + bare)
            let secureOK = !cookie.isSecure || url.scheme?.lowercased() == "https"
            return hostMatches && secureOK && path.hasPrefix(cookie.path) && (cookie.expiresDate.map { $0 > now } ?? true)
        }
    }

    func page(_ url: URL, method: String = "GET", body: String? = nil) async throws -> (html: String, url: URL) {
        let response = try await fetch(url, method: method, body: body, referer: rules.baseURL.absoluteString)
        return (RuleSourceParser.decode(response.data, declared: rules.stringEncoding, contentType: response.contentType), response.url)
    }

    // MARK: - Списки

    /// Страница «свежего» — с первой.
    public func latest(page: Int = 1) async throws -> (entries: [RuleSourceEntry], next: URL?) {
        guard let latest = rules.latest else { throw Failure.notSupported("latest") }
        return try await list(latest, page: page, query: nil)
    }

    public func search(_ query: String, page: Int = 1) async throws -> (entries: [RuleSourceEntry], next: URL?) {
        guard let search = rules.search else { throw Failure.notSupported("search") }
        return try await list(search, page: page, query: query)
    }

    /// Страница раздела каталога — с первой.
    public func section(_ section: SectionRules, page: Int = 1) async throws -> (entries: [RuleSourceEntry], next: URL?) {
        guard let rules = rules.listRules(for: section) else { throw Failure.notSupported("sections") }
        return try await list(rules, page: page, query: nil)
    }

    /// Подразделы раздела (ADR-128): со страницы `filters.url` или с первой страницы
    /// самого раздела. Пусто, если в адресе раздела нет `{filter}` или правил нет.
    public func filters(for section: SectionRules) async throws -> [RuleSourceFilterGroup] {
        guard let filters = rules.filters, section.acceptsFilter else { return [] }
        let encoding = rules.stringEncoding ?? .utf8
        let address = filters.url ?? RuleSourceParser.fill(
            section.url.replacingOccurrences(of: "{filter}", with: ""), page: rules.listRules(for: section)?.firstPage ?? 1,
            query: nil, encoding: encoding)
        guard let url = RuleSourceParser.resolve(address, base: rules.baseURL) else { throw Failure.http(-1) }
        if let cached = filterCache[url] { return cached }
        let (html, _) = try await page(url)
        let groups = RuleSourceParser.filters(filters, html: html)
        filterCache[url] = groups
        return groups
    }

    /// Следующая страница раздела по ссылке «дальше» из прошлой.
    public func list(at url: URL, section: SectionRules) async throws -> (entries: [RuleSourceEntry], next: URL?) {
        guard let rulesList = rules.listRules(for: section) else { throw Failure.notSupported("sections") }
        let (html, finalURL) = try await page(url)
        return RuleSourceParser.list(rulesList, html: html, url: finalURL)
    }

    /// `page` — с единицы; `firstPage` правил сдвигает его под счёт сайта.
    func list(_ rules: ListRules, page: Int, query: String?) async throws -> (entries: [RuleSourceEntry], next: URL?) {
        let number = page - 1 + (rules.firstPage ?? 1)
        let encoding = self.rules.stringEncoding ?? .utf8
        let address = RuleSourceParser.fill(rules.url, page: number, query: query, encoding: encoding)
        guard let url = RuleSourceParser.resolve(address, base: self.rules.baseURL) else { throw Failure.http(-1) }
        let body = rules.body.map { RuleSourceParser.fill($0, page: number, query: query, encoding: encoding) }
        let (html, finalURL) = try await self.page(url, method: rules.method ?? "GET", body: body)
        return RuleSourceParser.list(rules, html: html, url: finalURL)
    }

    /// Следующая страница списка по ссылке «дальше» из прошлой.
    public func list(at url: URL, search: Bool) async throws -> (entries: [RuleSourceEntry], next: URL?) {
        guard let rulesList = search ? rules.search : rules.latest else { throw Failure.notSupported(search ? "search" : "latest") }
        let (html, finalURL) = try await page(url)
        return RuleSourceParser.list(rulesList, html: html, url: finalURL)
    }

    // MARK: - Серия и глава

    /// Карточка серии со всеми главами: отдельная страница глав и её продолжения
    /// тоже обходятся (до 50 страниц списка).
    public func series(_ url: URL) async throws -> RuleSourceSeries {
        let (html, finalURL) = try await page(url)
        var series = RuleSourceParser.series(rules.series, html: html, url: finalURL)
        guard let list = rules.series.chapters else { return series }

        var chapters = series.chapters
        var next: URL?
        if let separate = RuleSourceParser.chaptersPage(rules.series, html: html, url: finalURL) {
            next = separate
            chapters = []
        } else {
            next = RuleSourceParser.chapters(rules.series, html: html, url: finalURL).next
        }
        var visited: Set<URL> = [finalURL]
        while let address = next, visited.insert(address).inserted, visited.count <= 50 {
            let (more, moreURL) = try await page(address)
            let parsed = RuleSourceParser.chapters(rules.series, html: more, url: moreURL)
            let known = Set(chapters.map(\.url))
            chapters += parsed.chapters.filter { !known.contains($0.url) }
            next = parsed.next
        }
        if list.reverse == true { chapters.reverse() }
        series.chapters = chapters
        return series
    }

    /// Адреса картинок главы по порядку.
    public func pages(of chapter: URL) async throws -> [URL] {
        let limit = rules.chapter.maxPages ?? 1000
        var images: [URL] = []
        var seen = Set<URL>()
        var next: URL? = chapter
        var visited = Set<URL>()
        while let address = next, visited.insert(address).inserted, images.count < limit {
            let (html, finalURL) = try await page(address)
            let parsed = RuleSourceParser.pages(rules.chapter, html: html, url: finalURL)
            let fresh = parsed.images.filter { seen.insert($0).inserted }
            images += fresh
            // Страница без новых картинок — дошли до конца или сайт пошёл по кругу.
            guard rules.chapter.next != nil, !fresh.isEmpty else { break }
            next = parsed.next
        }
        guard !images.isEmpty else { throw Failure.noPages }
        return Array(images.prefix(limit))
    }

    /// Картинка страницы — с Referer, иначе хранилища картинок часто отвечают 403.
    public func image(_ url: URL, chapter: URL) async throws -> Data {
        let response = try await fetch(url, referer: rules.imageReferer ?? chapter.absoluteString)
        if case .html = BookSniffer.format(of: response.data.prefix(4096)) { throw Failure.notAnImage }
        return response.data
    }

    // MARK: - На полку

    /// Глава целиком — CBZ во временной папке: картинки по порядку и
    /// `ComicInfo.xml` (серия, номер, название, откуда), чтобы на полке глава
    /// встала в серию на своё место. `progress` — сколько страниц из скольки.
    public func downloadChapter(
        _ chapter: RuleSourceChapter, series: RuleSourceSeries, number: Int,
        progress: @Sendable (Int, Int) -> Void = { _, _ in }
    ) async throws -> URL {
        let images = try await pages(of: chapter.url)
        var zip = ZIPWriter()
        let digits = max(3, String(images.count).count)
        progress(0, images.count)
        for (index, image) in images.enumerated() {
            try Task.checkCancellation()
            let data = try await self.image(image, chapter: chapter.url)
            let name = String(repeating: "0", count: max(0, digits - String(index + 1).count)) + String(index + 1)
            zip.add(name + "." + Self.imageExtension(data, url: image), data)
            progress(index + 1, images.count)
        }
        zip.add("ComicInfo.xml", Data(Self.comicInfo(chapter: chapter, series: series, number: number, pages: images.count).utf8))

        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("rule-source-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent(Self.fileName("\(series.title) — \(chapter.title)") + ".cbz")
        try zip.finish().write(to: file)
        return file
    }

    /// Расширение по первым байтам: в адресах картинок его часто нет или оно врёт.
    static func imageExtension(_ data: Data, url: URL) -> String {
        let head = [UInt8](data.prefix(12))
        if head.starts(with: [0xFF, 0xD8, 0xFF]) { return "jpg" }
        if head.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return "png" }
        if head.starts(with: Array("GIF8".utf8)) { return "gif" }
        if head.count >= 12, head[0..<4].elementsEqual("RIFF".utf8), head[8..<12].elementsEqual("WEBP".utf8) { return "webp" }
        if head.count >= 12, head[4..<8].elementsEqual("ftyp".utf8) { return "avif" }
        let ext = url.pathExtension.lowercased()
        return ext.isEmpty ? "jpg" : ext
    }

    static func comicInfo(chapter: RuleSourceChapter, series: RuleSourceSeries, number: Int, pages: Int) -> String {
        func escape(_ text: String) -> String {
            text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;")
        }
        var fields = [
            ("Title", chapter.title), ("Series", series.title), ("Number", String(number)),
            ("Web", chapter.url.absoluteString), ("PageCount", String(pages)),
        ]
        if !series.authors.isEmpty { fields.append(("Writer", series.authors.joined(separator: ", "))) }
        if let description = series.description { fields.append(("Summary", description)) }
        let body = fields.map { "  <\($0.0)>\(escape($0.1))</\($0.0)>" }.joined(separator: "\n")
        return "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n<ComicInfo>\n\(body)\n</ComicInfo>\n"
    }

    /// Имя файла без запрещённых символов и не длиннее, чем терпит файловая система.
    static func fileName(_ text: String) -> String {
        let bad = CharacterSet(charactersIn: "/\\:?%*|\"<>").union(.newlines).union(.controlCharacters)
        let cleaned = text.components(separatedBy: bad).joined(separator: " ")
            .trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: ".")))
        return cleaned.isEmpty ? "chapter" : String(cleaned.prefix(120))
    }

    // MARK: - Постраничное чтение

    /// Глава как постраничный поток, тот же, что у OPDS-PSE: читалка и кэш
    /// страниц работают с ним без изменений. В шаблоне — адрес главы и номер
    /// страницы во фрагменте; настоящие адреса картинок знает загрузчик.
    public nonisolated func pageStream(chapter: URL, images: [URL]) -> OPDSPageStream {
        var components = URLComponents(url: chapter, resolvingAgainstBaseURL: true)
        components?.fragment = nil
        let base = components?.url?.absoluteString ?? chapter.absoluteString
        return OPDSPageStream(template: base + "#mbook-page={pageNumber}", count: images.count)
    }

    /// Кэш страниц главы: качает картинки этим клиентом.
    public nonisolated func pageCache(
        chapter: URL, images: [URL], maxWidth: Int = OPDSPageStream.defaultMaxWidth,
        root: URL = PageStreamCache.defaultRoot(), limit: Int = 500 << 20
    ) -> PageStreamCache {
        let stream = pageStream(chapter: chapter, images: images)
        return PageStreamCache(stream: stream, maxWidth: maxWidth, root: root, limit: limit) { [self] url in
            guard let fragment = url.fragment, fragment.hasPrefix("mbook-page="),
                  let index = Int(fragment.dropFirst("mbook-page=".count)), images.indices.contains(index) else {
                throw Failure.http(404)
            }
            return try await self.image(images[index], chapter: chapter)
        }
    }
}

/// Переадресация с https на http того же сайта — обратно на https: так делают
/// движки, не знающие, что сайт за прокси с TLS (Com-X: `/page/1/` → `http://…/`).
/// Незащищённый адрес потерял бы cookies с флагом Secure.
private final class SecureRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        guard let from = task.originalRequest?.url, from.scheme?.lowercased() == "https",
              let to = request.url, to.scheme?.lowercased() == "http", to.host()?.lowercased() == from.host()?.lowercased(),
              var components = URLComponents(url: to, resolvingAgainstBaseURL: false) else { return request }
        components.scheme = "https"
        if components.port == 80 { components.port = nil }
        var upgraded = request
        upgraded.url = components.url
        return upgraded
    }
}
