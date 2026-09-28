import Foundation
import MBookXML

/// Что страница по ссылке говорит о книге — для «Хочу прочитать» через
/// «Поделиться»: название, авторы, ISBN, обложка. Сначала разметка schema.org
/// (`application/ld+json` с `@type: Book` — у Goodreads, LiveLib, «Литреса»),
/// потом Open Graph (`og:title`, `books:isbn`, `book:author`), потом `<title>`.
/// Что не нашлось, читатель допишет сам в карточке.
public struct BookPageInfo: Sendable, Hashable {
    public var title: String?
    public var authors: [String] = []
    public var isbn: String?
    public var imageURL: URL?
    public var series: String?

    public init(title: String? = nil, authors: [String] = [], isbn: String? = nil, imageURL: URL? = nil, series: String? = nil) {
        self.title = title
        self.authors = authors
        self.isbn = isbn
        self.imageURL = imageURL
        self.series = series
    }

    /// Скачать страницу и разобрать. Ошибка сети — пустые сведения: запись
    /// всё равно можно сохранить, со ссылкой.
    public static func fetch(_ url: URL, session: URLSession = .shared) async -> BookPageInfo {
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1",
                         forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await session.data(for: request),
              (response as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) ?? true else { return BookPageInfo() }
        let html = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .windowsCP1251) ?? ""
        return parse(html: html, base: response.url ?? url)
    }

    public static func parse(html: String, base: URL) -> BookPageInfo {
        var info = BookPageInfo()
        for object in jsonLDObjects(html) where isBook(object) {
            info.title = info.title ?? (object["name"] as? String).map(clean)
            info.authors = info.authors.isEmpty ? names(object["author"]) : info.authors
            info.isbn = info.isbn ?? (object["isbn"] as? String)
            if info.imageURL == nil, let image = imageString(object["image"]) { info.imageURL = URL(string: image, relativeTo: base)?.absoluteURL }
            if info.series == nil, let part = object["isPartOf"] as? [String: Any], let name = part["name"] as? String {
                info.series = clean(name)
            }
        }

        let document = XMLReader.parse(html)
        var meta: [String: String] = [:]
        for element in document.descendants(named: "meta") {
            guard let key = (element["property"] ?? element["name"])?.lowercased(), let content = element["content"],
                  meta[key] == nil else { continue }
            meta[key] = content
        }
        if info.title == nil { info.title = meta["og:title"].map(clean) }
        if info.authors.isEmpty {
            info.authors = [meta["book:author"], meta["books:author"], meta["author"]].compactMap { $0 }
                .filter { !$0.hasPrefix("http") }.prefix(1).map(clean)
        }
        info.isbn = info.isbn ?? meta["books:isbn"] ?? meta["book:isbn"]
        if info.imageURL == nil, let image = meta["og:image"] { info.imageURL = URL(string: image, relativeTo: base)?.absoluteURL }
        if info.title == nil, let title = document.firstDescendant(named: "title")?.text, !title.isEmpty {
            info.title = clean(title)
        }
        return info
    }

    // MARK: - schema.org

    /// Объекты JSON-LD страницы: одиночные, массивы и `@graph`.
    static func jsonLDObjects(_ html: String) -> [[String: Any]] {
        let pattern = #"<script[^>]*type\s*=\s*["']application/ld\+json["'][^>]*>(.*?)</script>"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) else { return [] }
        let source = html as NSString
        var result: [[String: Any]] = []
        func collect(_ value: Any) {
            if let object = value as? [String: Any] {
                result.append(object)
                if let graph = object["@graph"] { collect(graph) }
                if let main = object["mainEntity"] { collect(main) }
            } else if let list = value as? [Any] {
                list.forEach(collect)
            }
        }
        for match in regex.matches(in: html, range: NSRange(location: 0, length: source.length)) {
            let json = source.substring(with: match.range(at: 1))
            if let value = try? JSONSerialization.jsonObject(with: Data(json.utf8)) { collect(value) }
        }
        return result
    }

    static func isBook(_ object: [String: Any]) -> Bool {
        if let type = object["@type"] as? String { return type == "Book" }
        if let types = object["@type"] as? [String] { return types.contains("Book") }
        return false
    }

    static func names(_ value: Any?) -> [String] {
        if let name = value as? String { return [clean(name)] }
        if let person = value as? [String: Any], let name = person["name"] as? String { return [clean(name)] }
        if let list = value as? [Any] { return list.flatMap(names) }
        return []
    }

    static func imageString(_ value: Any?) -> String? {
        if let string = value as? String { return string }
        if let object = value as? [String: Any] { return object["url"] as? String }
        if let list = value as? [Any] { return list.lazy.compactMap(imageString).first }
        return nil
    }

    static func clean(_ text: String) -> String {
        text.replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
