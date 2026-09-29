import Foundation
import MBookXML

/// Найти ленту по адресу сайта: `<link rel="alternate" type="application/rss+xml">` в
/// `<head>`, а если его нет — привычные пути (`/feed`, `/rss`, `/atom.xml`…).
public enum FeedDiscovery {
    public struct Candidate: Sendable, Hashable {
        public var url: URL
        public var title: String?

        public init(url: URL, title: String? = nil) {
            self.url = url
            self.title = title
        }
    }

    static let feedTypes: Set<String> = [
        "application/rss+xml", "application/atom+xml", "application/rdf+xml", "application/xml", "text/xml",
    ]

    /// Привычные пути лент — пробуем по очереди, если страница ссылок не даёт.
    static let commonPaths = ["/feed", "/rss", "/rss.xml", "/atom.xml", "/feed.xml", "/index.xml", "/feeds/posts/default"]

    /// Ссылки на ленты из HTML страницы, в порядке появления. Относительные адреса
    /// разрешаются от `base` (или `<base href>`). Только rss/atom: JSON Feed не разбираем.
    public static func links(in html: String, base: URL) -> [Candidate] {
        let stripped = html.replacingOccurrences(of: "(?s)<!--.*?-->", with: " ", options: .regularExpression)
        var base = base
        if let tag = matches(#"<base\b[^>]*>"#, in: stripped).first,
           let href = attribute("href", in: tag), let resolved = URL(string: href, relativeTo: base)?.absoluteURL {
            base = resolved
        }
        var result: [Candidate] = []
        for tag in matches(#"<link\b[^>]*>"#, in: stripped) {
            guard let rel = attribute("rel", in: tag)?.lowercased(), rel.split(separator: " ").contains("alternate"),
                  let type = attribute("type", in: tag)?.lowercased().split(separator: ";").first.map(String.init),
                  feedTypes.contains(type),
                  let href = attribute("href", in: tag),
                  let url = URL(string: href.trimmingCharacters(in: .whitespacesAndNewlines), relativeTo: base)?.absoluteURL,
                  ["http", "https"].contains(url.scheme ?? ""),
                  !result.contains(where: { $0.url == url }) else { continue }
            result.append(Candidate(url: url, title: attribute("title", in: tag)))
        }
        return result
    }

    /// Пути наугад от корня сайта.
    public static func commonCandidates(for site: URL) -> [URL] {
        commonPaths.compactMap { URL(string: $0, relativeTo: site.rootURL)?.absoluteURL }
    }

    /// Адрес, введённый руками: без схемы — `https://`, `feed://` — `https://`.
    public static func normalized(_ input: String) -> URL? {
        var text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.contains(" ") else { return nil }
        let lowered = text.lowercased()
        if lowered.hasPrefix("feed:http") {
            text = String(text.dropFirst("feed:".count))
        } else if lowered.hasPrefix("feed://") || lowered.hasPrefix("rss://") {
            text = "https://" + text.drop { $0 != "/" }.dropFirst(2)
        }
        if !text.contains("://") { text = "https://" + text }
        guard let url = URL(string: text), ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host() != nil else { return nil }
        return url
    }

    // MARK: - Разбор тегов

    private static func matches(_ pattern: String, in text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return [] }
        let ns = text as NSString
        return regex.matches(in: text, range: NSRange(location: 0, length: ns.length)).map { ns.substring(with: $0.range) }
    }

    /// Значение атрибута: в двойных, одинарных или без кавычек.
    static func attribute(_ name: String, in tag: String) -> String? {
        let pattern = "(?:^|[\\s\"'/])\(name)\\s*=\\s*(?:\"([^\"]*)\"|'([^']*)'|([^\\s>\"']+))"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: tag, range: NSRange(location: 0, length: (tag as NSString).length)) else { return nil }
        for group in 1...3 where match.range(at: group).location != NSNotFound {
            return Entities.decode((tag as NSString).substring(with: match.range(at: group)))
        }
        return nil
    }
}

extension URL {
    /// `https://site.ru/` от любого адреса на сайте.
    var rootURL: URL {
        var components = URLComponents(url: self, resolvingAgainstBaseURL: true) ?? URLComponents()
        components.path = "/"
        components.query = nil
        components.fragment = nil
        return components.url ?? self
    }
}
