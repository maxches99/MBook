import Foundation
import MBookXML

/// Лента RSS 2.0, RSS 1.0 (RDF) или Atom, разобранная в одну модель.
public struct SyndicationFeed: Sendable, Equatable {
    public enum Kind: String, Sendable { case rss, rdf, atom }

    public var kind: Kind
    public var title: String
    /// Сайт, к которому лента относится (`<link>` канала, Atom `rel=alternate`).
    public var siteURL: URL?
    public var language: String?
    public var items: [SyndicationItem]
    /// Разбор оборвался на ошибке XML, записи до неё сохранены.
    public var isPartial: Bool
}

public struct SyndicationItem: Sendable, Hashable {
    /// `guid` / `id`; нет — адрес статьи; нет и его — название с датой.
    public var id: String
    public var title: String
    public var link: URL?
    public var published: Date?
    public var author: String?
    /// Полный текст записи, если лента его несёт (`content:encoded`, Atom `content`), — HTML.
    public var html: String?
    /// Краткое описание (`description`, `summary`) — HTML или текст.
    public var summary: String?

    /// Текст, который лента несёт сама: полный, а нет — описание.
    public var body: String? { html ?? summary }
}

public enum FeedParseError: Error, Equatable {
    /// Не XML или не лента: страница сайта, ошибка сервера, пустой ответ.
    case notAFeed
}

/// Свой разбор лент на `XMLParser`, без зависимостей. Терпим к тому, что в лентах
/// встречается на деле: HTML-сущности без объявления (`&nbsp;`), голый `&`,
/// управляющие символы, чужая кодировка, оборванный или незакрытый XML — из такой
/// ленты берётся всё, что успело разобраться.
public enum FeedParser {
    public static func parse(_ data: Data, charset: String? = nil) throws -> SyndicationFeed {
        let text = FeedText.decode(data, charsetHint: charset)
        let prepared = FeedText.sanitize(text)
        guard prepared.contains("<") else { throw FeedParseError.notAFeed }
        let delegate = Builder()
        let parser = XMLParser(data: Data(prepared.utf8))
        parser.delegate = delegate
        parser.shouldProcessNamespaces = false
        parser.shouldResolveExternalEntities = false
        parser.parse()
        return try delegate.result()
    }

    /// Похоже на ленту: корень — `rss`, `feed` или `rdf:RDF`. Для автообнаружения:
    /// по ответу сайта надо понять, лента это или страница.
    public static func looksLikeFeed(_ data: Data) -> Bool {
        let head = FeedText.decode(data.prefix(4096), charsetHint: nil).lowercased()
        guard let root = head.range(of: #"<(rss|feed|rdf:rdf)[\s>]"#, options: .regularExpression) else { return false }
        if let html = head.range(of: "<html") { return root.lowerBound < html.lowerBound }
        return true
    }

    // MARK: - Разбор

    private final class Builder: NSObject, XMLParserDelegate {
        private var kind: SyndicationFeed.Kind?
        private var title = ""
        private var siteURL: URL?
        private var language: String?
        private var items: [SyndicationItem] = []
        private var failed = false
        private var sawContent = false

        private var stack: [String] = []
        private var text = ""
        private var item: ItemDraft?
        /// Atom `type="xhtml"`: внутри живёт разметка, её надо вернуть строкой.
        private var xhtmlDepth: Int?
        private var xhtml = ""
        private let dates = FeedDateParser()

        struct ItemDraft {
            var id: String?
            var title = ""
            var link: String?
            var alternate: String?
            var published: String?
            var updated: String?
            var author: String?
            var html: String?
            var summary: String?
        }

        func result() throws -> SyndicationFeed {
            // Оборвалось на ошибке посреди записи: то, что успело собраться, — берём.
            if let draft = item { finish(draft) }
            item = nil
            guard let kind, sawContent || !items.isEmpty || !title.isEmpty else { throw FeedParseError.notAFeed }
            if failed, items.isEmpty, title.isEmpty { throw FeedParseError.notAFeed }
            return SyndicationFeed(kind: kind, title: title, siteURL: siteURL, language: language, items: items, isPartial: failed)
        }

        private static func normalized(_ name: String) -> String {
            var lowered = name.lowercased()
            if lowered.hasPrefix("atom:") { lowered.removeFirst(5) }
            return lowered
        }

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?,
                    attributes attributeDict: [String: String]) {
            let name = Self.normalized(elementName)
            if kind == nil {
                switch name {
                case "rss": kind = .rss
                case "feed":
                    kind = .atom
                    language = (attributeDict["xml:lang"] ?? attributeDict["lang"]).flatMap(FeedText.language)
                case "rdf:rdf": kind = .rdf
                default:
                    failed = true
                    parser.abortParsing()
                    return
                }
            }
            if let depth = xhtmlDepth {
                xhtmlDepth = depth + 1
                // Обёртка `<div>` внутри `content` — не часть текста.
                if depth >= 1 {
                    xhtml += "<\(elementName)" + attributeDict.map { " \($0.key)=\"\(FeedText.escape($0.value))\"" }.joined() + ">"
                }
                stack.append(name)
                return
            }
            stack.append(name)
            text = ""
            switch name {
            case "item" where kind != .atom, "entry" where kind == .atom:
                item = ItemDraft()
                sawContent = true
            case "link" where kind == .atom:
                let rel = attributeDict["rel"] ?? "alternate"
                guard let href = attributeDict["href"]?.trimmingCharacters(in: .whitespacesAndNewlines), !href.isEmpty else { break }
                if item != nil {
                    if rel == "alternate", item?.alternate == nil { item?.alternate = href }
                } else if rel == "alternate", siteURL == nil {
                    siteURL = URL(string: href)
                }
            case "content" where kind == .atom && item != nil:
                if attributeDict["type"]?.lowercased() == "xhtml" {
                    xhtmlDepth = 0
                    xhtml = ""
                }
            default:
                break
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            if xhtmlDepth != nil { xhtml += FeedText.escape(string) } else { text += string }
        }

        func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
            let string = String(decoding: CDATABlock, as: UTF8.self)
            if xhtmlDepth != nil { xhtml += FeedText.escape(string) } else { text += string }
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
            let name = Self.normalized(elementName)
            defer { if !stack.isEmpty { stack.removeLast() } }
            if let depth = xhtmlDepth {
                if depth == 0 {
                    // Закрылся сам `content`.
                    item?.html = xhtml.trimmingCharacters(in: .whitespacesAndNewlines)
                    xhtmlDepth = nil
                    xhtml = ""
                } else {
                    xhtmlDepth = depth - 1
                    // Обёртка `<div>` (глубина 1) — не часть текста.
                    if depth >= 2 { xhtml += "</\(elementName)>" }
                }
                return
            }
            let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
            text = ""
            let parent = stack.count >= 2 ? stack[stack.count - 2] : ""

            switch name {
            case "item" where kind != .atom, "entry" where kind == .atom:
                if let draft = item { finish(draft) }
                item = nil
            default:
                if item != nil { absorbItem(name: name, parent: parent, value: value) } else { absorbChannel(name: name, parent: parent, value: value) }
            }
        }

        private func absorbChannel(name: String, parent: String, value: String) {
            guard ["channel", "feed", "rdf:rdf"].contains(parent) else { return }
            switch name {
            case "title": if title.isEmpty { title = FeedText.plain(value) }
            case "link" where kind != .atom: if siteURL == nil, !value.isEmpty { siteURL = URL(string: value) }
            case "language": language = FeedText.language(value)
            case "subtitle", "description": break
            default: break
            }
            if name == "lang", language == nil { language = FeedText.language(value) }
        }

        private func absorbItem(name: String, parent: String, value: String) {
            guard var draft = item else { return }
            defer { item = draft }
            switch (name, parent) {
            case ("title", "item"), ("title", "entry"):
                draft.title = FeedText.plain(value)
            case ("link", "item"):
                if !value.isEmpty { draft.link = value }
            case ("guid", _), ("id", "entry"):
                if !value.isEmpty { draft.id = value }
            case ("pubdate", _), ("published", _), ("dc:date", _), ("issued", _), ("dcterms:issued", _):
                if draft.published == nil, !value.isEmpty { draft.published = value }
            case ("updated", "entry"), ("modified", _), ("created", _), ("dcterms:modified", _):
                if draft.updated == nil, !value.isEmpty { draft.updated = value }
            case ("dc:creator", _), ("author", "item"):
                if draft.author == nil { draft.author = FeedText.author(value) }
            case ("name", "author"):
                if !value.isEmpty { draft.author = FeedText.plain(value) }
            case ("content:encoded", _):
                if !value.isEmpty { draft.html = value }
            case ("content", "entry"):
                if draft.html == nil, !value.isEmpty { draft.html = value }
            case ("description", "item"), ("summary", "entry"):
                if !value.isEmpty { draft.summary = value }
            default:
                break
            }
        }

        private func finish(_ draft: ItemDraft) {
            let link = (draft.alternate ?? draft.link).flatMap { URL(string: $0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            let published = (draft.published ?? draft.updated).flatMap(dates.parse)
            let title = draft.title
            // Совсем пустая запись (оборванный `<item>`) — не запись.
            guard !title.isEmpty || link != nil || draft.html != nil || draft.summary != nil else { return }
            let id = draft.id ?? link?.absoluteString ?? (title + "|" + (draft.published ?? ""))
            items.append(SyndicationItem(
                id: id, title: title.isEmpty ? (link?.absoluteString ?? "") : title, link: link, published: published,
                author: draft.author, html: draft.html, summary: draft.summary
            ))
        }

        func parser(_ parser: XMLParser, parseErrorOccurred parseError: Error) {
            failed = true
        }
    }
}

// MARK: - Даты

/// Даты лент: RFC 822 во всех вариантах, что встречаются (`Mon, 02 Jan 2006 15:04:05 GMT`,
/// без дня недели, без секунд, `MSK`, двузначный год) и ISO 8601 / RFC 3339.
struct FeedDateParser {
    private let formatters: [DateFormatter]
    private let iso = ISO8601DateFormatter()
    private let isoFractions: ISO8601DateFormatter

    init() {
        isoFractions = ISO8601DateFormatter()
        isoFractions.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let formats = [
            "EEE, dd MMM yyyy HH:mm:ss Z", "EEE, d MMM yyyy HH:mm:ss Z", "dd MMM yyyy HH:mm:ss Z", "d MMM yyyy HH:mm:ss Z",
            "EEE, dd MMM yyyy HH:mm Z", "EEE, d MMM yyyy HH:mm Z", "dd MMM yyyy HH:mm Z",
            "EEE, dd MMM yy HH:mm:ss Z", "EEE, d MMM yy HH:mm:ss Z",
            "yyyy-MM-dd'T'HH:mm:ssZ", "yyyy-MM-dd'T'HH:mm:ss.SSSZ", "yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd HH:mm:ss Z",
            "yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd'T'HH:mmZ", "yyyy-MM-dd",
        ]
        formatters = formats.map { format in
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(identifier: "UTC")
            formatter.dateFormat = format
            return formatter
        }
    }

    private static let zones: [String: String] = [
        "GMT": "+0000", "UT": "+0000", "UTC": "+0000", "Z": "+0000",
        "EST": "-0500", "EDT": "-0400", "CST": "-0600", "CDT": "-0500",
        "MST": "-0700", "MDT": "-0600", "PST": "-0800", "PDT": "-0700",
        "MSK": "+0300", "CET": "+0100", "CEST": "+0200", "BST": "+0100", "EET": "+0200", "EEST": "+0300",
    ]

    func parse(_ raw: String) -> Date? {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }
        if let date = iso.date(from: value) ?? isoFractions.date(from: value) { return date }
        // Зона словом → смещением: `DateFormatter` понимает не все сокращения.
        if let range = value.range(of: #"\s+([A-Za-z]{1,4})$"#, options: .regularExpression) {
            let zone = value[range].trimmingCharacters(in: .whitespaces)
            if let offset = Self.zones[zone.uppercased()] { value.replaceSubrange(range, with: " " + offset) }
        }
        // `+03:00` → `+0300`.
        value = value.replacingOccurrences(of: #"([+-]\d{2}):(\d{2})$"#, with: "$1$2", options: .regularExpression)
        for formatter in formatters {
            if let date = formatter.date(from: value) { return date }
        }
        return nil
    }
}

// MARK: - Текст

/// Кодировки и починка XML перед разбором.
public enum FeedText {
    /// Байты → строка. Порядок: BOM, кодировка из объявления `<?xml … encoding=…?>`,
    /// кодировка из заголовка ответа, UTF-8, а если не UTF-8 — windows-1251 или -1252
    /// по доле кириллицы.
    public static func decode(_ data: Data, charsetHint: String?) -> String {
        let bytes = [UInt8](data.prefix(4))
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { return String(decoding: data.dropFirst(3), as: UTF8.self) }
        if bytes.starts(with: [0xFF, 0xFE]), let text = String(data: data, encoding: .utf16LittleEndian) { return text }
        if bytes.starts(with: [0xFE, 0xFF]), let text = String(data: data, encoding: .utf16BigEndian) { return text }
        // UTF-16 без BOM: нули через байт.
        if bytes.count >= 4, bytes[1] == 0, bytes[3] == 0, bytes[0] != 0, let text = String(data: data, encoding: .utf16LittleEndian) { return text }
        if bytes.count >= 4, bytes[0] == 0, bytes[2] == 0, bytes[1] != 0, let text = String(data: data, encoding: .utf16BigEndian) { return text }

        let head = String(decoding: data.prefix(200), as: UTF8.self)
        var declared: String?
        if let range = head.range(of: #"encoding\s*=\s*["']([A-Za-z0-9_.:\-]+)["']"#, options: .regularExpression) {
            declared = String(head[range]).replacingOccurrences(of: #"encoding\s*=\s*["']|["']"#, with: "", options: .regularExpression)
        }
        for name in [declared, charsetHint].compactMap({ $0 }) {
            guard let encoding = encoding(named: name) else { continue }
            if encoding == .utf8 {
                if let text = String(data: data, encoding: .utf8) { return text }
                break
            }
            if let text = String(data: data, encoding: encoding) { return text }
        }
        if let text = String(data: data, encoding: .utf8) { return text }
        let cyrillic = String(data: data, encoding: .windowsCP1251)
        let western = String(data: data, encoding: .windowsCP1252)
        if let cyrillic {
            let letters = cyrillic.unicodeScalars.filter { $0.value > 127 }
            let share = letters.isEmpty ? 0 : Double(letters.filter { (0x0400...0x04FF).contains($0.value) }.count) / Double(letters.count)
            if share > 0.7 || western == nil { return cyrillic }
        }
        return western ?? String(decoding: data, as: UTF8.self)
    }

    static func encoding(named name: String) -> String.Encoding? {
        let lowered = name.lowercased()
        if lowered == "utf-8" || lowered == "utf8" { return .utf8 }
        let cf = CFStringConvertIANACharSetNameToEncoding(name as CFString)
        guard cf != kCFStringEncodingInvalidId else { return nil }
        return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cf))
    }

    /// Привести текст к XML, который `XMLParser` переварит: свежее объявление в UTF-8
    /// (строку мы уже декодировали сами), без мусора до корня, без запрещённых
    /// символов, с числовыми ссылками вместо HTML-сущностей и `&amp;` вместо голого `&`.
    /// Секции CDATA не трогаем — там `&` значит `&`.
    public static func sanitize(_ source: String) -> String {
        var text = source
        if let first = text.firstIndex(of: "<") { text = String(text[first...]) }
        if let declaration = text.range(of: #"^<\?xml[^>]*\?>"#, options: .regularExpression) {
            text.replaceSubrange(declaration, with: "")
        }
        var output = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>"
        var rest = Substring(text)
        while !rest.isEmpty {
            if let open = rest.range(of: "<![CDATA[") {
                output += fixEntities(String(rest[..<open.lowerBound]))
                let tail = rest[open.upperBound...]
                if let close = tail.range(of: "]]>") {
                    output += "<![CDATA[" + stripInvalid(String(tail[..<close.lowerBound])) + "]]>"
                    rest = tail[close.upperBound...]
                } else {
                    // Незакрытый CDATA: закрываем сами, чтобы разбор дошёл до конца.
                    output += "<![CDATA[" + stripInvalid(String(tail)) + "]]>"
                    rest = ""
                }
            } else {
                output += fixEntities(String(rest))
                rest = ""
            }
        }
        return output
    }

    private static let entityPattern = try! NSRegularExpression(pattern: #"&(#[0-9]+|#[xX][0-9A-Fa-f]+|[A-Za-z][A-Za-z0-9]*);"#)

    private static func fixEntities(_ input: String) -> String {
        let stripped = stripInvalid(input)
        guard stripped.contains("&") else { return stripped }
        let ns = stripped as NSString
        var result = ""
        var last = 0
        for match in entityPattern.matches(in: stripped, range: NSRange(location: 0, length: ns.length)) {
            result += ns.substring(with: NSRange(location: last, length: match.range.location - last))
            let whole = ns.substring(with: match.range)
            let name = ns.substring(with: match.range(at: 1))
            last = match.range.location + match.range.length
            if ["amp", "lt", "gt", "quot", "apos"].contains(name) || name.hasPrefix("#") {
                // Числовая ссылка на запрещённый символ разбор ломает.
                if name.hasPrefix("#"), let scalar = scalar(of: name), !isValid(scalar) { continue }
                result += whole
            } else {
                let decoded = Entities.decode("&\(name);")
                if decoded == "&\(name);" {
                    // Неизвестная сущность — показываем как написана.
                    result += "&amp;" + name + ";"
                } else {
                    result += escape(decoded)
                }
            }
        }
        result += ns.substring(from: last)
        // Оставшиеся `&`, за которыми не сущность.
        return result.replacingOccurrences(of: #"&(?!(?:[A-Za-z][A-Za-z0-9]*|#[0-9]+|#[xX][0-9A-Fa-f]+);)"#, with: "&amp;", options: .regularExpression)
    }

    private static func scalar(of reference: String) -> UInt32? {
        let digits = reference.dropFirst()
        if digits.hasPrefix("x") || digits.hasPrefix("X") { return UInt32(digits.dropFirst(), radix: 16) }
        return UInt32(digits)
    }

    private static func isValid(_ value: UInt32) -> Bool {
        value == 0x9 || value == 0xA || value == 0xD || (0x20...0xD7FF).contains(value)
            || (0xE000...0xFFFD).contains(value) || (0x10000...0x10FFFF).contains(value)
    }

    private static func stripInvalid(_ input: String) -> String {
        guard input.unicodeScalars.contains(where: { !isValid($0.value) }) else { return input }
        var scalars = String.UnicodeScalarView()
        for scalar in input.unicodeScalars where isValid(scalar.value) { scalars.append(scalar) }
        return String(scalars)
    }

    static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }

    /// Название и подпись: теги долой, сущности раскрыты, пробелы схлопнуты.
    static func plain(_ text: String) -> String {
        var value = text
        if value.contains("<") { value = value.replacingOccurrences(of: #"<[^>]*>"#, with: " ", options: .regularExpression) }
        return Entities.decode(value).replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// `author` в RSS — «me@site.ru (Иван Петров)» или «Иван Петров <me@site.ru>» или просто имя.
    static func author(_ text: String) -> String? {
        var value = plain(text)
        if let range = value.range(of: #"\(([^)]+)\)"#, options: .regularExpression) {
            value = String(value[range]).trimmingCharacters(in: CharacterSet(charactersIn: "() "))
        } else if let range = value.range(of: #"\s*<[^>]+@[^>]+>"#, options: .regularExpression) {
            value.removeSubrange(range)
        } else if value.contains("@"), !value.contains(" ") {
            return nil
        }
        value = value.trimmingCharacters(in: .whitespaces)
        return value.isEmpty ? nil : value
    }

    static func language(_ value: String) -> String? {
        let code = String(value.prefix(while: { $0 != "-" && $0 != "_" })).lowercased()
        return code.isEmpty ? nil : code
    }
}
