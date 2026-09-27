import Foundation
import MBookDomain
import MBookXML

/// Разбор фида: OPDS 1.2 (Atom) или 2.0 (JSON) — по первому значащему символу.
/// Каталоги в дикой природе отдают кривой Atom, поэтому разбор терпимый: чего
/// не поняли — пропускаем, фид всё равно открывается (ARCHITECTURE §12).
public enum OPDSParser {
    public enum ParseError: Error, LocalizedError, Sendable {
        case notAFeed(preview: String)

        public var errorDescription: String? {
            switch self {
            case .notAFeed(let preview):
                String(localized: "Это не OPDS-каталог. Сервер ответил:\n\(preview)")
            }
        }
    }

    public static func parse(_ data: Data, url: URL) throws -> OPDSFeed {
        let text = String(decoding: data, as: UTF8.self)
        let head = text.drop { $0.isWhitespace || $0 == "\u{FEFF}" }
        if head.first == "{" {
            return try OPDS2Parser.parse(data, url: url)
        }
        let root = XMLReader.parse(text)
        guard let feed = root.firstDescendant(named: "feed") else {
            throw ParseError.notAFeed(preview: String(TextNormalizer.normalize(root.text).prefix(300)))
        }
        return AtomParser.parse(feed, url: url)
    }

    /// Относительная ссылка — от адреса фида. Шаблоны с `{…}` URL не принимает,
    /// поэтому скобки на время разрешения прячем.
    static func resolve(_ href: String?, base: URL) -> URL? {
        guard let href = href?.trimmed, !href.isEmpty else { return nil }
        return URL(string: href, relativeTo: base)?.absoluteURL
            ?? URL(string: href.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed) ?? "", relativeTo: base)?
                .absoluteURL
    }

    static func resolveTemplate(_ href: String, base: URL) -> String? {
        var placeholders: [String: String] = [:]
        var masked = ""
        var index = 0
        var rest = Substring(href)
        while let open = rest.firstIndex(of: "{"), let close = rest[open...].firstIndex(of: "}") {
            masked += rest[..<open]
            let marker = "MBOOKTPL\(index)X"
            placeholders[marker] = String(rest[open...close])
            masked += marker
            index += 1
            rest = rest[rest.index(after: close)...]
        }
        masked += rest
        guard var resolved = resolve(masked, base: base)?.absoluteString else { return nil }
        for (marker, original) in placeholders {
            resolved = resolved.replacingOccurrences(of: marker, with: original)
        }
        return resolved
    }

    /// Аннотации в OPDS — часто HTML. В строке списка нужен только текст.
    static func plainText(_ html: String?) -> String? {
        guard let html, !html.trimmed.isEmpty else { return nil }
        let text = html.contains("<") ? XMLReader.parse("<div>\(html)</div>").text : Entities.decode(html)
        let normalized = TextNormalizer.normalize(text).trimmed
        return normalized.isEmpty ? nil : normalized
    }
}

enum AtomParser {
    static func parse(_ feed: MarkupElement, url: URL) -> OPDSFeed {
        var result = OPDSFeed(
            title: feed.firstChild(named: "title")?.text.trimmed.nonEmpty ?? url.host() ?? String(localized: "Каталог"),
            url: url,
            iconURL: OPDSParser.resolve(feed.firstChild(named: "icon")?.text, base: url)
        )
        for link in feed.children(named: "link") {
            let rel = (link["rel"] ?? "").lowercased()
            let type = (link["type"] ?? "").lowercased()
            guard let href = link["href"] else { continue }
            if rel == "next" {
                result.nextURL = OPDSParser.resolve(href, base: url)
            } else if rel == "search" {
                if href.contains("{searchTerms}"), let template = OPDSParser.resolveTemplate(href, base: url) {
                    result.search = .template(template)
                } else if type.contains("opensearchdescription") || result.search == nil,
                          let description = OPDSParser.resolve(href, base: url) {
                    if case .template? = result.search { continue }
                    result.search = .description(description)
                }
            }
        }
        result.entries = feed.children(named: "entry").enumerated().compactMap { index, entry in
            parseEntry(entry, base: url, fallbackID: "\(url.absoluteString)#\(index)")
        }
        return result
    }

    static func parseEntry(_ entry: MarkupElement, base: URL, fallbackID: String) -> OPDSEntry? {
        let title = entry.firstChild(named: "title")?.text.trimmed ?? ""
        var result = OPDSEntry(
            id: entry.firstChild(named: "id")?.text.trimmed.nonEmpty ?? fallbackID,
            title: title.isEmpty ? String(localized: "Без названия") : TextNormalizer.normalize(title),
            authors: entry.children(named: "author").compactMap { $0.firstChild(named: "name")?.text.trimmed.nonEmpty },
            summary: OPDSParser.plainText(entry.firstChild(named: "summary")?.text)
                ?? OPDSParser.plainText(entry.firstChild(named: "content")?.text),
            language: entry.firstChild(named: "language")?.text.trimmed.nonEmpty
        )

        for link in entry.children(named: "link") {
            let rel = (link["rel"] ?? "").lowercased()
            let type = (link["type"] ?? "").lowercased()
            if rel == OPDSPageStream.relation {
                // Если ссылок несколько (JPEG и «как есть»), берём первую со счётчиком.
                if result.pageStream == nil { result.pageStream = OPDSPageStream(link: link, base: base) }
                continue
            }
            guard let url = OPDSParser.resolve(link["href"], base: base) else { continue }

            if rel.hasPrefix("http://opds-spec.org/acquisition") {
                result.acquisitions.append(OPDSAcquisition(url: url, type: type, rel: rel))
            } else if rel.contains("thumbnail") {
                result.thumbnailURL = url
            } else if rel.hasPrefix("http://opds-spec.org/image") || rel.hasPrefix("http://opds-spec.org/cover") {
                result.imageURL = url
            } else if type.contains("opds-catalog") || type.contains("application/atom+xml") {
                // Раздел: и `subsection`, и просто `alternate` с типом каталога.
                if result.navigationURL == nil || rel == "subsection" { result.navigationURL = url }
            } else if type.contains("epub") || type.contains("fb2") || type.contains("fictionbook") {
                // Старые каталоги отдают книгу как `alternate` без rel приобретения.
                result.acquisitions.append(OPDSAcquisition(url: url, type: type, rel: rel))
            }
        }
        if result.thumbnailURL == nil { result.thumbnailURL = result.imageURL }
        guard result.navigationURL != nil || !result.acquisitions.isEmpty || !title.isEmpty else { return nil }
        return result
    }
}

/// OPDS 2.0 — JSON (Readium Web Publication Manifest).
enum OPDS2Parser {
    static func parse(_ data: Data, url: URL) throws -> OPDSFeed {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw OPDSParser.ParseError.notAFeed(preview: String(String(decoding: data.prefix(300), as: UTF8.self)))
        }
        let metadata = json["metadata"] as? [String: Any] ?? [:]
        var feed = OPDSFeed(title: (metadata["title"] as? String)?.trimmed.nonEmpty ?? String(localized: "Каталог"), url: url)

        for link in json["links"] as? [[String: Any]] ?? [] {
            let rels = relations(link)
            guard let href = link["href"] as? String else { continue }
            if rels.contains("next") {
                feed.nextURL = OPDSParser.resolve(href, base: url)
            } else if rels.contains("search") {
                if href.contains("{"), let template = OPDSParser.resolveTemplate(href, base: url) {
                    feed.search = .template(template.replacingOccurrences(of: "{?query}", with: "?query={searchTerms}")
                        .replacingOccurrences(of: "{query}", with: "{searchTerms}"))
                } else if let description = OPDSParser.resolve(href, base: url) {
                    feed.search = .description(description)
                }
            }
        }

        var entries: [OPDSEntry] = []
        func collect(_ container: [String: Any]) {
            for (index, item) in (container["navigation"] as? [[String: Any]] ?? []).enumerated() {
                guard let href = item["href"] as? String, let target = OPDSParser.resolve(href, base: url) else { continue }
                entries.append(OPDSEntry(
                    id: target.absoluteString + "#\(index)",
                    title: (item["title"] as? String)?.trimmed.nonEmpty ?? String(localized: "Раздел"),
                    navigationURL: target
                ))
            }
            for publication in container["publications"] as? [[String: Any]] ?? [] {
                if let entry = parsePublication(publication, base: url) { entries.append(entry) }
            }
            for group in container["groups"] as? [[String: Any]] ?? [] { collect(group) }
        }
        collect(json)
        feed.entries = entries
        return feed
    }

    static func parsePublication(_ publication: [String: Any], base: URL) -> OPDSEntry? {
        let metadata = publication["metadata"] as? [String: Any] ?? [:]
        let title = (metadata["title"] as? String)?.trimmed ?? ""
        var entry = OPDSEntry(
            id: (metadata["identifier"] as? String) ?? UUID().uuidString,
            title: title.isEmpty ? String(localized: "Без названия") : title,
            authors: names(metadata["author"]),
            summary: OPDSParser.plainText(metadata["description"] as? String),
            language: (metadata["language"] as? String) ?? (metadata["language"] as? [String])?.first
        )
        for link in publication["links"] as? [[String: Any]] ?? [] {
            guard let href = link["href"] as? String, let url = OPDSParser.resolve(href, base: base) else { continue }
            let type = (link["type"] as? String ?? "").lowercased()
            let rels = relations(link)
            if rels.contains(where: { $0.hasPrefix("http://opds-spec.org/acquisition") }) {
                entry.acquisitions.append(OPDSAcquisition(url: url, type: type, rel: rels.first ?? ""))
            }
        }
        // Картинки: самая маленькая — миниатюра, самая большая — обложка.
        let images = (publication["images"] as? [[String: Any]] ?? []).compactMap { image -> (URL, Int)? in
            guard let href = image["href"] as? String, let url = OPDSParser.resolve(href, base: base) else { return nil }
            return (url, image["width"] as? Int ?? 0)
        }
        entry.thumbnailURL = images.min { $0.1 < $1.1 }?.0
        entry.imageURL = images.max { $0.1 < $1.1 }?.0
        return entry
    }

    private static func relations(_ link: [String: Any]) -> [String] {
        if let rel = link["rel"] as? String { return [rel.lowercased()] }
        return (link["rel"] as? [String] ?? []).map { $0.lowercased() }
    }

    /// Автор в OPDS 2 — строка, объект с `name` или массив того и другого.
    private static func names(_ value: Any?) -> [String] {
        switch value {
        case let name as String: return [name]
        case let object as [String: Any]: return (object["name"] as? String).map { [$0] } ?? []
        case let list as [Any]: return list.flatMap { names($0) }
        default: return []
        }
    }
}

/// Описание OpenSearch: из него берётся шаблон поиска.
public enum OpenSearch {
    public static func template(fromDescription data: Data, base: URL) -> String? {
        let root = XMLReader.parse(String(decoding: data, as: UTF8.self))
        let urls = root.descendants(named: "url")
        // Предпочитаем выдачу в Atom/OPDS, а не HTML-страницу поиска.
        let best = urls.first { ($0["type"] ?? "").contains("opds") }
            ?? urls.first { ($0["type"] ?? "").contains("atom") }
            ?? urls.first
        guard let template = best?["template"] else { return nil }
        return OPDSParser.resolveTemplate(template, base: base)
    }

    /// Подстановка запроса. Необязательные параметры (`{startPage?}`) убираются,
    /// обязательные незнакомые — тоже, лишь бы запрос ушёл.
    public static func url(from template: String, query: String) -> URL? {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&+=?#")
        let encoded = query.trimmed.addingPercentEncoding(withAllowedCharacters: allowed) ?? query
        var result = template.replacingOccurrences(of: "{searchTerms}", with: encoded)
        while let open = result.firstIndex(of: "{"), let close = result[open...].firstIndex(of: "}") {
            result.removeSubrange(open...close)
        }
        return URL(string: result)
    }
}

extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
