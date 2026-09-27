import Foundation
import MBookXML

/// Archive of Our Own (archiveofourown.org). У сайта есть официальные ссылки
/// скачивания — `/downloads/<id>/<название>.epub?updated_at=…` в блоке «Download»
/// страницы работы; их и берём. Разбор страниц — чистые функции, сеть — `AO3Client`.
public enum AO3 {
    public static let home = URL(string: "https://archiveofourown.org/")!
    public static let login = URL(string: "https://archiveofourown.org/users/login")!

    public static func isAO3(_ url: URL?) -> Bool {
        guard let host = url?.host()?.lowercased() else { return false }
        return host == "archiveofourown.org" || host.hasSuffix(".archiveofourown.org") || host == "ao3.org" || host.hasSuffix(".ao3.org")
    }

    /// На что ведёт ссылка: работа (в том числе глава работы или работа в
    /// коллекции) или серия.
    public enum Link: Sendable, Hashable {
        case work(String)
        case series(String)
    }

    public static func link(_ url: URL) -> Link? {
        guard isAO3(url) else { return nil }
        let parts = url.pathComponents
        func number(after name: String) -> String? {
            guard let index = parts.lastIndex(of: name), index + 1 < parts.count else { return nil }
            let id = parts[index + 1]
            return !id.isEmpty && id.allSatisfy(\.isNumber) ? id : nil
        }
        // /downloads/<id>/… — это уже файл, его качает общий путь.
        if parts.contains("downloads") { return nil }
        if let work = number(after: "works") { return .work(work) }
        if let series = number(after: "series") { return .series(series) }
        return nil
    }

    public static func workID(_ url: URL) -> String? {
        if case .work(let id)? = link(url) { return id }
        return nil
    }

    /// Адрес работы — он же источник книги для проверки обновлений.
    public static func workURL(_ id: String) -> URL {
        URL(string: "https://archiveofourown.org/works/\(id)")!
    }

    /// Страница работы без вопроса «Вам есть 18?»: для работ с предупреждением
    /// о взрослом содержании сайт сначала показывает страницу с кнопкой, которая
    /// ведёт сюда же с `view_adult=true`.
    public static func workPage(_ id: String) -> URL {
        URL(string: "https://archiveofourown.org/works/\(id)?view_adult=true")!
    }

    public static func seriesURL(_ id: String) -> URL {
        URL(string: "https://archiveofourown.org/series/\(id)")!
    }

    // MARK: - Страница работы

    /// Счётчик глав: `5/?` — опубликовано пять, всего неизвестно; `5/12`.
    public struct Chapters: Sendable, Hashable {
        public var published: Int
        public var total: Int?

        public init(published: Int, total: Int?) {
            self.published = published
            self.total = total
        }

        public init?(_ text: String) {
            let parts = text.replacingOccurrences(of: #"[\s,\x{00A0}]"#, with: "", options: .regularExpression)
                .split(separator: "/", omittingEmptySubsequences: false)
            guard let first = parts.first, let published = Int(first) else { return nil }
            self.published = published
            total = parts.count > 1 ? Int(parts[1]) : nil
        }

        public var isComplete: Bool { total == published }
    }

    public struct SeriesRef: Sendable, Hashable {
        public let id: String
        public let title: String
        public let position: Int
    }

    public struct Work: Sendable {
        public var id: String
        public var title: String
        public var authors: [String]
        /// Официальная ссылка на EPUB из блока «Download».
        public var epub: URL?
        public var chapters: Chapters?
        public var series: [SeriesRef]
        /// Сайт спрашивает, готовы ли вы к взрослому содержанию.
        public var isAdultGate: Bool
        /// Работа только для вошедших: сайт показал страницу входа.
        public var isRestricted: Bool
    }

    public static func parseWork(_ html: String, url: URL) -> Work {
        let root = WebPage.parse(html)
        let id = workID(url) ?? ""
        let title = root.firstDescendant { $0.name == "h2" && $0.hasClass("title") }?.collapsedText ?? ""
        let byline = root.firstDescendant { $0.hasClass("byline") }
        var authors = byline?.descendants { $0.name == "a" && $0["rel"] == "author" }.map(\.collapsedText) ?? []
        if authors.isEmpty, let text = byline?.collapsedText, !text.isEmpty { authors = [text] }

        let epub = downloadLinks(in: root, base: url).first { $0.path.lowercased().hasSuffix(".epub") }
        let chapters = root.firstDescendant { $0.name == "dd" && $0.hasClass("chapters") }.flatMap { Chapters($0.collapsedText) }

        // «Part 2 of <a href="/series/123">Название</a>» — работа может входить в несколько серий.
        var series: [SeriesRef] = []
        for position in root.descendants(where: { $0.name == "span" && $0.hasClass("position") }) {
            guard let link = position.firstDescendant(where: { $0.name == "a" && ($0["href"] ?? "").contains("/series/") }),
                  let href = link["href"], let target = URL(string: href, relativeTo: url),
                  case .series(let seriesID)? = Self.link(target.absoluteURL) else { continue }
            let number = position.collapsedText.components(separatedBy: CharacterSet.decimalDigits.inverted).first { !$0.isEmpty }
            series.append(SeriesRef(id: seriesID, title: link.collapsedText, position: number.flatMap(Int.init) ?? 1))
        }

        let lower = html.lowercased()
        let restricted = isLoginPage(url) || lower.contains("only available to registered users")
            || (epub == nil && root.firstDescendant { $0.name == "form" && ($0["id"] == "new_user" || ($0["action"] ?? "").contains("/users/login")) } != nil
                && title.isEmpty)
        let adultGate = epub == nil && (lower.contains("view_adult=true") || lower.contains("adult content"))
        return Work(id: id, title: title, authors: authors, epub: epub, chapters: chapters, series: series,
                    isAdultGate: adultGate && !restricted, isRestricted: restricted)
    }

    /// Ссылки из блока «Download»: `/downloads/<id>/<название>.<формат>?updated_at=…`.
    static func downloadLinks(in root: MarkupElement, base: URL) -> [URL] {
        root.descendants { $0.name == "a" && ($0["href"] ?? "").contains("/downloads/") }
            .compactMap { $0["href"].flatMap { URL(string: $0, relativeTo: base)?.absoluteURL } }
    }

    /// Сайт отправил на страницу входа: закрытая работа, а вы не вошли.
    public static func isLoginPage(_ url: URL) -> Bool {
        url.path.lowercased().hasPrefix("/users/login")
    }

    // MARK: - Серия

    public struct Series: Sendable {
        public var id: String
        public var title: String
        public var authors: [String]
        /// Работы по порядку серии: id и название.
        public var works: [(id: String, title: String)]
        /// Следующая страница списка — у длинных серий он постраничный.
        public var next: URL?
    }

    public static func parseSeries(_ html: String, url: URL) -> Series {
        let root = WebPage.parse(html)
        let id: String = if case .series(let id)? = link(url) { id } else { "" }
        let main = root.firstDescendant { $0["id"] == "main" } ?? root
        let title = main.firstDescendant { $0.name == "h2" && $0.hasClass("heading") }?.collapsedText ?? ""
        let meta = main.firstDescendant { $0.name == "dl" && $0.hasClass("series") }
        let authors = meta?.descendants { $0.name == "a" && $0["rel"] == "author" }.map(\.collapsedText) ?? []

        var seen = Set<String>()
        var works: [(id: String, title: String)] = []
        // Карточки работ: <li id="work_123" class="work blurb group">.
        for blurb in main.descendants(where: { ($0["id"] ?? "").hasPrefix("work_") && $0.hasClass("blurb") }) {
            let workID = String(blurb["id"]!.dropFirst("work_".count))
            guard !workID.isEmpty, workID.allSatisfy(\.isNumber), seen.insert(workID).inserted else { continue }
            let heading = blurb.firstDescendant { $0.name == "a" && ($0["href"] ?? "").hasSuffix("/works/\(workID)") }
            works.append((workID, heading?.collapsedText ?? "#\(workID)"))
        }
        let next = root.firstDescendant { $0.name == "a" && $0["rel"] == "next" }?["href"]
            .flatMap { URL(string: $0, relativeTo: url)?.absoluteURL }
        return Series(id: id, title: title, authors: authors, works: works, next: next)
    }

    // MARK: - Вежливость

    /// `Retry-After`: секунды или дата HTTP.
    public static func retryAfter(_ value: String?, now: Date = Date()) -> TimeInterval? {
        guard let value = value?.trimmingCharacters(in: .whitespaces), !value.isEmpty else { return nil }
        if let seconds = TimeInterval(value) { return max(0, seconds) }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: value).map { max(0, $0.timeIntervalSince(now)) }
    }
}

/// Запросы к AO3: свой User-Agent, ответ 429 — подождать, сколько просит сайт.
public struct AO3Client: Sendable {
    public enum Failure: LocalizedError, Equatable {
        case restricted
        case noDownload
        case rateLimited(TimeInterval)
        case notFound
        case http(Int)

        public var errorDescription: String? {
            switch self {
            case .restricted:
                String(localized: "Эта работа на AO3 открыта только для вошедших. Войдите на сайт во встроенном браузере — и попробуйте ещё раз.")
            case .noDownload:
                String(localized: "На странице работы нет ссылки на EPUB — возможно, работа скрыта или ещё не открыта автором.")
            case .rateLimited(let seconds):
                String(localized: "AO3 просит подождать (\(Int(seconds.rounded())) с) — слишком много запросов. Попробуйте чуть позже.")
            case .notFound:
                String(localized: "Такой работы на AO3 нет — возможно, её удалили.")
            case .http(let code):
                String(localized: "AO3 ответил ошибкой \(code).")
            }
        }
    }

    /// Представляемся честно: сайт просит, чтобы программы подписывались.
    public static let userAgent = "MBook/1.0 (e-book reader; single-user downloads)"

    private let session: URLSession
    /// Сколько ждать ответа 429 самим, прежде чем сдаться, секунды.
    let maxWait: TimeInterval
    /// Пауза между страницами списка серии, секунды.
    let pagePause: Double

    public init(session: URLSession = .shared, maxWait: TimeInterval = 90, pagePause: Double = 3) {
        self.session = session
        self.maxWait = maxWait
        self.pagePause = pagePause
    }

    func get(_ url: URL, attempt: Int = 0) async throws -> (Data, URL) {
        var request = URLRequest(url: url, timeoutInterval: 60)
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.data(for: request)
        let finalURL = response.url ?? url
        guard let http = response as? HTTPURLResponse else { return (data, finalURL) }
        switch http.statusCode {
        case 200..<300: return (data, finalURL)
        case 429:
            let wait = AO3.retryAfter(http.value(forHTTPHeaderField: "Retry-After")) ?? 30
            guard attempt < 2, wait <= maxWait else { throw Failure.rateLimited(wait) }
            try await Task.sleep(for: .seconds(wait))
            return try await get(url, attempt: attempt + 1)
        case 404: throw Failure.notFound
        case 401, 403: throw Failure.restricted
        default: throw Failure.http(http.statusCode)
        }
    }

    /// Страница работы, сразу с согласием на взрослое содержание.
    public func work(_ id: String) async throws -> AO3.Work {
        let (data, finalURL) = try await get(AO3.workPage(id))
        var work = AO3.parseWork(String(decoding: data, as: UTF8.self), url: finalURL)
        work.id = id
        if work.isRestricted { throw Failure.restricted }
        if work.epub == nil { throw Failure.noDownload }
        return work
    }

    /// EPUB работы — во временную папку.
    public func download(_ work: AO3.Work) async throws -> URL {
        guard let link = work.epub else { throw Failure.noDownload }
        let (data, finalURL) = try await get(link)
        if AO3.isLoginPage(finalURL) { throw Failure.restricted }
        guard LinkImporter.sniff(data, url: finalURL, mimeType: nil) == .epub else { throw Failure.noDownload }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ao3-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var name = link.lastPathComponent.removingPercentEncoding ?? link.lastPathComponent
        if !name.lowercased().hasSuffix(".epub") { name = "work-\(work.id).epub" }
        let file = folder.appendingPathComponent(name.replacingOccurrences(of: "/", with: "_"))
        try data.write(to: file)
        return file
    }

    /// Серия целиком: все страницы списка, с паузой между ними.
    public func series(_ id: String) async throws -> AO3.Series {
        let (data, finalURL) = try await get(AO3.seriesURL(id))
        if AO3.isLoginPage(finalURL) { throw Failure.restricted }
        var series = AO3.parseSeries(String(decoding: data, as: UTF8.self), url: finalURL)
        series.id = id
        var next = series.next
        var pages = 1
        while let page = next, pages < 20 {
            try await Task.sleep(for: .seconds(pagePause))
            let (more, url) = try await get(page)
            let parsed = AO3.parseSeries(String(decoding: more, as: UTF8.self), url: url)
            let known = Set(series.works.map(\.id))
            series.works += parsed.works.filter { !known.contains($0.id) }
            next = parsed.next
            pages += 1
        }
        return series
    }
}
