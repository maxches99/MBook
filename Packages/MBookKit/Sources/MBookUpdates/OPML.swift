import Foundation
import MBookXML

/// OPML — обмен подписками с другими читалками: `<outline type="rss" xmlUrl="…" title="…"/>`,
/// вложенные `outline` — папки (их название теряется, лента остаётся).
public enum OPML {
    public struct Entry: Sendable, Hashable {
        public var title: String
        public var feedURL: URL
        public var siteURL: URL?
    }

    /// Ленты из файла OPML; дубликаты по адресу выбрасываются. Кривой XML — что успело
    /// разобраться (через тот же терпимый `FeedText.sanitize`).
    public static func parse(_ data: Data) -> [Entry] {
        let text = FeedText.sanitize(FeedText.decode(data, charsetHint: nil))
        let reader = Reader()
        let parser = XMLParser(data: Data(text.utf8))
        parser.delegate = reader
        parser.shouldResolveExternalEntities = false
        parser.parse()
        return reader.entries
    }

    private final class Reader: NSObject, XMLParserDelegate {
        var entries: [Entry] = []
        private var seen: Set<URL> = []

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?,
                    attributes attributeDict: [String: String]) {
            guard elementName.lowercased() == "outline" else { return }
            let lowered = Dictionary(attributeDict.map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { first, _ in first })
            guard let raw = lowered["xmlurl"]?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty,
                  let url = FeedDiscovery.normalized(raw), seen.insert(url).inserted else { return }
            let title = lowered["title"] ?? lowered["text"] ?? url.host() ?? raw
            entries.append(Entry(title: title, feedURL: url, siteURL: lowered["htmlurl"].flatMap(URL.init(string:))))
        }
    }

    /// OPML 2.0 со всеми подписками одним плоским списком.
    public static func export(_ feeds: [ArticleFeed], title: String = "MBook", date: Date = Date()) -> Data {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        var lines = [
            #"<?xml version="1.0" encoding="UTF-8"?>"#,
            #"<opml version="2.0">"#,
            "  <head><title>\(FeedText.escape(title))</title><dateCreated>\(formatter.string(from: date))</dateCreated></head>",
            "  <body>",
        ]
        for feed in feeds {
            let name = FeedText.escape(feed.title)
            var line = "    <outline type=\"rss\" text=\"\(name)\" title=\"\(name)\" xmlUrl=\"\(FeedText.escape(feed.url.absoluteString))\""
            if let site = feed.siteURL { line += " htmlUrl=\"\(FeedText.escape(site.absoluteString))\"" }
            lines.append(line + "/>")
        }
        lines += ["  </body>", "</opml>", ""]
        return Data(lines.joined(separator: "\n").utf8)
    }
}
