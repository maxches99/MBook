import Foundation

/// Книга по ссылке: прямая ссылка на файл скачивается, со страницы собираются
/// ссылки на книги — выбрать нужную. Флибуста отдаёт `/b/123/epub`, Гутенберг —
/// `/ebooks/1234.epub3.images`, самиздат — просто `.fb2` или `.epub`.
public struct LinkImporter: Sendable {
    public enum Format: String, Sendable, CaseIterable {
        case epub, fb2, fb2zip

        public var title: String {
            switch self {
            case .epub: "EPUB"
            case .fb2: "FB2"
            case .fb2zip: "FB2.ZIP"
            }
        }

        public var fileExtension: String {
            switch self {
            case .epub: "epub"
            case .fb2: "fb2"
            case .fb2zip: "fb2.zip"
            }
        }
    }

    public struct Candidate: Sendable, Hashable, Identifiable {
        public let url: URL
        public let title: String
        public let format: Format
        public var id: URL { url }
    }

    public enum Resolution: Sendable {
        /// Скачанный файл книги во временной папке — отдать библиотеке —
        /// и прямой адрес файла: по нему потом проверяются обновления.
        case file(URL, source: URL)
        /// Страница со ссылками на книги — выбрать.
        case choices([Candidate])
    }

    /// Что по ссылке: книга (или выбор книг) — или обычная веб-страница без
    /// ссылок на книги: её можно сохранить статьёй.
    public enum Inspection: Sendable {
        case book(Resolution)
        case page(Data, url: URL)
    }

    public enum LinkError: LocalizedError {
        case notABook
        case opdsFeed
        case http(Int)

        public var errorDescription: String? {
            switch self {
            case .notABook: String(localized: "По этой ссылке нет книги EPUB или FB2 — и ссылок на них на странице тоже.")
            case .opdsFeed: String(localized: "Это каталог OPDS — добавьте его в «Каталогах», там можно искать и скачивать.")
            case .http(let code): String(localized: "Сервер ответил ошибкой \(code).")
            }
        }
    }

    private let session: URLSession
    public static let ficbookUserAgentKey = "ficbook.userAgent"

    public init(session: URLSession = .shared) {
        self.session = session
    }

    /// Адрес из того, что вставили: пробелы, «<…>», схема по умолчанию.
    public static func normalize(_ text: String) -> URL? {
        var raw = text.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "<>\"'«»")))
        guard !raw.isEmpty, !raw.contains(" ") else { return nil }
        if !raw.contains("://") { raw = "https://" + raw }
        guard let url = URL(string: raw), let scheme = url.scheme?.lowercased(),
              ["http", "https"].contains(scheme), url.host() != nil else { return nil }
        return url
    }

    /// То же, но если на странице несколько книг — сразу взять нужный формат,
    /// не спрашивая: для проверки обновлений и пакетного скачивания.
    public func resolve(_ url: URL, prefer format: Format) async throws -> Resolution {
        let first = try await resolve(url)
        guard case .choices(let candidates) = first,
              let pick = candidates.first(where: { $0.format == format }) ?? candidates.first else { return first }
        return try await resolve(pick.url)
    }

    public func resolve(_ url: URL) async throws -> Resolution {
        switch try await inspect(url) {
        case .book(let resolution): return resolution
        case .page: throw LinkError.notABook
        }
    }

    public func inspect(_ url: URL) async throws -> Inspection {
        // AO3: страница работы → официальная ссылка на EPUB; серия → её работы.
        if let link = AO3.link(url) {
            let client = AO3Client(session: session)
            switch link {
            case .work(let id):
                return .book(.file(try await client.download(try await client.work(id)), source: AO3.workURL(id)))
            case .series(let id):
                let series = try await client.series(id)
                guard !series.works.isEmpty else { throw LinkError.notABook }
                return .book(.choices(series.works.map { Candidate(url: AO3.workURL($0.id), title: $0.title, format: .epub) }))
            }
        }
        var request = URLRequest(url: url, timeoutInterval: 60)
        // Некоторые библиотеки не отдают книгу «роботу» без браузерного заголовка;
        // фикбуку — тот же User-Agent, что у встроенного браузера с вашим входом.
        let agent = url.host()?.lowercased().hasSuffix("ficbook.net") == true
            ? UserDefaults.standard.string(forKey: Self.ficbookUserAgentKey) : nil
        request.setValue(agent ?? "Mozilla/5.0 (MBook reader)", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw LinkError.http(http.statusCode)
        }
        let finalURL = response.url ?? url
        if let format = Self.sniff(data, url: finalURL, mimeType: response.mimeType) {
            let name = Self.fileName(response: response, url: finalURL, format: format)
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("link-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let file = folder.appendingPathComponent(name)
            try data.write(to: file)
            return .book(.file(file, source: finalURL == url ? url : finalURL))
        }
        let text = String(decoding: data.prefix(4_000_000), as: UTF8.self)
        if Self.isOPDS(text) { throw LinkError.opdsFeed }
        let candidates = Self.candidates(inHTML: text, base: finalURL)
        guard !candidates.isEmpty else {
            // Страница без книг: если это HTML — пусть решает вызывающий (статья).
            let isHTML = response.mimeType?.lowercased().contains("html") == true
                || text.prefix(4000).lowercased().contains("<html") || text.prefix(4000).lowercased().contains("<body")
            guard isHTML else { throw LinkError.notABook }
            return .page(data, url: finalURL)
        }
        // Одна ссылка — не спрашиваем, качаем сразу.
        if candidates.count == 1, let only = candidates.first, only.url != url {
            return .book(try await resolve(only.url))
        }
        return .book(.choices(candidates))
    }

    // MARK: - Разбор, чистые функции

    /// Книга ли это: по сигнатуре содержимого, а не по заголовкам — серверы
    /// часто отдают EPUB как application/octet-stream.
    static func sniff(_ data: Data, url: URL, mimeType: String?) -> Format? {
        let head = [UInt8](data.prefix(4))
        if head.starts(with: [0x50, 0x4B, 0x03, 0x04]) {
            // ZIP: EPUB внутри начинается с файла mimetype.
            let prefix = String(decoding: data.prefix(120), as: UTF8.self)
            if prefix.contains("application/epub+zip") { return .epub }
            let name = url.lastPathComponent.lowercased()
            if name.hasSuffix(".fb2.zip") || name.hasSuffix(".fbz") || url.path.lowercased().contains("fb2") { return .fb2zip }
            return .epub
        }
        let text = String(decoding: data.prefix(1024), as: UTF8.self).lowercased()
        if text.contains("<fictionbook") { return .fb2 }
        return nil
    }

    static func fileName(response: URLResponse, url: URL, format: Format) -> String {
        var name = response.suggestedFilename ?? url.lastPathComponent
        name = name.replacingOccurrences(of: "/", with: "_")
        if name.isEmpty || name == "/" { name = "book" }
        let lower = name.lowercased()
        let hasExtension = lower.hasSuffix(".epub") || lower.hasSuffix(".fb2") || lower.hasSuffix(".fb2.zip") || lower.hasSuffix(".fbz")
        return hasExtension ? name : "\(name).\(format.fileExtension)"
    }

    static func isOPDS(_ text: String) -> Bool {
        let head = text.prefix(2000).lowercased()
        return head.contains("<feed") && (head.contains("opds") || head.contains("application/atom+xml;profile=opds"))
    }

    /// Ссылки на книги со страницы: `href` с .epub/.fb2/.fb2.zip, флибустовские
    /// `/b/123/epub` и `/b/123/fb2`, ссылки с `type="application/epub+zip"`.
    /// Подпись — текст ссылки, если он осмысленный, иначе имя файла.
    public static func candidates(inHTML html: String, base: URL) -> [Candidate] {
        let pattern = #"<a\b([^>]*?)href\s*=\s*["']([^"'#]+)["']([^>]*)>(.*?)</a>"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) else { return [] }
        let source = html as NSString
        var seen = Set<URL>()
        var result: [Candidate] = []
        for match in regex.matches(in: html, range: NSRange(location: 0, length: source.length)) {
            let attributes = source.substring(with: match.range(at: 1)) + source.substring(with: match.range(at: 3))
            let href = source.substring(with: match.range(at: 2)).replacingOccurrences(of: "&amp;", with: "&")
            let label = source.substring(with: match.range(at: 4))
                .replacingOccurrences(of: #"<[^>]+>"#, with: " ", options: .regularExpression)
                .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard let url = URL(string: href, relativeTo: base)?.absoluteURL,
                  let format = format(of: url, attributes: attributes) ?? format(ofLabel: label, url: url),
                  seen.insert(url).inserted else { continue }
            let generic = label.count < 3 || label.lowercased().hasPrefix("скачать") || ["epub", "fb2", "скачать", "download", "(epub)", "(fb2)"].contains(label.lowercased())
            let title = generic ? url.lastPathComponent.removingPercentEncoding ?? url.lastPathComponent : label
            result.append(Candidate(url: url, title: title, format: format))
        }
        // EPUB первым: вёрстка точнее, картинки надёжнее.
        return result.sorted { ($0.format == .epub ? 0 : 1) < ($1.format == .epub ? 0 : 1) }
    }

    /// Ссылка скачивания без расширения в адресе, но с форматом в подписи или
    /// в адресе: «EPUB», «Скачать FB2», `/download/epub/123`, `?format=fb2`.
    static func format(ofLabel label: String, url: URL) -> Format? {
        let text = label.replacingOccurrences(of: #"<[^>]+>"#, with: " ", options: .regularExpression).lowercased()
        let address = url.absoluteString.lowercased()
        guard address.contains("download") || address.contains("export") || text.contains("скачать") || text.count <= 12 else { return nil }
        let words = Set(text.components(separatedBy: CharacterSet.alphanumerics.inverted))
        if words.contains("epub") { return .epub }
        if words.contains("fb2") { return .fb2 }
        guard address.contains("download") || address.contains("export") else { return nil }
        let parts = Set(address.components(separatedBy: CharacterSet(charactersIn: "/?=&.")))
        if parts.contains("epub") { return .epub }
        if parts.contains("fb2") { return .fb2 }
        return nil
    }

    static func format(of url: URL, attributes: String) -> Format? {
        let path = url.path.lowercased()
        let full = url.absoluteString.lowercased()
        if path.hasSuffix(".fb2.zip") || path.hasSuffix(".fbz") { return .fb2zip }
        if path.hasSuffix(".fb2") { return .fb2 }
        if path.hasSuffix(".epub") || full.contains(".epub3") || full.contains(".epub.") { return .epub }
        if attributes.lowercased().contains("application/epub+zip") { return .epub }
        if attributes.lowercased().contains("fictionbook") { return .fb2 }
        // Флибуста и её зеркала: /b/123/epub, /b/123/fb2.
        if path.range(of: #"/b/\d+/epub$"#, options: .regularExpression) != nil { return .epub }
        if path.range(of: #"/b/\d+/fb2$"#, options: .regularExpression) != nil { return .fb2zip }
        return nil
    }
}
