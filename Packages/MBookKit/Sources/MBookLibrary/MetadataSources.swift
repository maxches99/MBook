import Foundation

/// Откуда берутся сведения о книге: FantLab — для русскоязычных книг (циклы с
/// порядком, аннотации, жанры по голосованию читателей), Open Library — для
/// остальных и как запасной.
public enum MetadataSource: String, Codable, CaseIterable, Identifiable, Sendable {
    case fantLab
    case openLibrary

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .fantLab: "FantLab"
        case .openLibrary: "Open Library"
        }
    }

    public var other: MetadataSource { self == .fantLab ? .openLibrary : .fantLab }

    /// Источник по языку книги: русский, украинский, белорусский — FantLab,
    /// остальные — Open Library. Язык не указан — смотрим на буквы названия.
    public static func preferred(for record: BookRecord) -> MetadataSource {
        preferred(language: record.language, title: record.title)
    }

    public static func preferred(language: String?, title: String) -> MetadataSource {
        let code = (language ?? "").lowercased().prefix(2)
        if !code.isEmpty { return ["ru", "uk", "be"].contains(String(code)) ? .fantLab : .openLibrary }
        return title.unicodeScalars.contains { (0x0400...0x04FF).contains($0.value) } ? .fantLab : .openLibrary
    }
}

/// Строка выдачи поиска: чего хватает, чтобы узнать книгу в списке.
public struct MetadataCandidate: Sendable, Hashable, Identifiable {
    public var source: MetadataSource
    /// Номер произведения FantLab («1242») или ключ работы Open Library («/works/OL453735W»).
    public var remoteID: String
    public var title: String
    public var authors: [String]
    public var year: Int?
    /// Что это: «роман», «повесть» (FantLab).
    public var kind: String?
    public var series: String?
    public var seriesIndex: Double?
    /// Маленькая обложка — для списка.
    public var coverURL: URL?
    /// ISBN всех изданий, какие знает источник, — в виде ISBN-13.
    public var isbns: [String]
    /// Сколько оценок (FantLab) или изданий (Open Library): чем больше, тем вернее это «та самая» книга.
    public var popularity: Int
    public var tags: [String]
    /// Ключ серии Open Library — по нему потом строится весь цикл.
    var seriesKey: String?

    public init(
        source: MetadataSource, remoteID: String, title: String, authors: [String], year: Int? = nil, kind: String? = nil,
        series: String? = nil, seriesIndex: Double? = nil, coverURL: URL? = nil, isbns: [String] = [], popularity: Int = 0,
        tags: [String] = []
    ) {
        self.source = source
        self.remoteID = remoteID
        self.title = title
        self.authors = authors
        self.year = year
        self.kind = kind
        self.series = series
        self.seriesIndex = seriesIndex
        self.coverURL = coverURL
        self.isbns = isbns
        self.popularity = popularity
        self.tags = tags
    }

    public var id: String { "\(source.rawValue):\(remoteID)" }

    public var matchKey: BookMatching.Key { BookMatching.Key(title: title, authors: authors) }

    /// Страница книги на сайте источника.
    public var link: URL {
        switch source {
        case .fantLab: FantLab.pageURL(remoteID)
        case .openLibrary: OpenLibrary.pageURL(remoteID)
        }
    }
}

/// Цикл или серия у источника.
public struct SeriesRef: Sendable, Hashable {
    public var source: MetadataSource
    public var id: String
    public var name: String

    public init(source: MetadataSource, id: String, name: String) {
        self.source = source
        self.id = id
        self.name = name
    }
}

/// Всё, что источник знает о произведении, — для экрана «было / станет».
public struct MetadataDetails: Sendable, Hashable {
    public var candidate: MetadataCandidate
    public var title: String
    public var authors: [String]
    public var year: Int?
    public var annotation: String?
    public var tags: [String]
    /// Большая обложка.
    public var coverURL: URL?
    /// ISBN издания, чья обложка показана (FantLab). У произведения десятки
    /// изданий, и первый попавшийся ISBN хуже пустого.
    public var isbn: String?
    public var isbns: [String]
    public var series: SeriesRef?
    public var seriesIndex: Double?

    public var source: MetadataSource { candidate.source }
    public var link: URL { candidate.link }
}

/// Цикл по порядку: что в нём есть, с номерами.
public struct SeriesListing: Sendable, Hashable {
    public struct Entry: Sendable, Hashable, Identifiable {
        public var remoteID: String
        public var title: String
        public var authors: [String]
        public var year: Int?
        /// Номер в цикле; у дополнительных произведений (FantLab: «вне основной нумерации») — nil.
        public var index: Double?
        public var isExtra: Bool
        /// Ещё не издано — в «Хочу прочитать» не предлагаем.
        public var isUnpublished: Bool
        public var kind: String?
        public var coverURL: URL?
        public var source: MetadataSource

        public var id: String { remoteID }
        public var matchKey: BookMatching.Key { BookMatching.Key(title: title, authors: authors) }
        public var link: URL {
            switch source {
            case .fantLab: FantLab.pageURL(remoteID)
            case .openLibrary: OpenLibrary.pageURL(remoteID)
            }
        }
    }

    public var ref: SeriesRef
    public var entries: [Entry]

    /// Номер произведения в цикле.
    public func index(of remoteID: String) -> Double? {
        entries.first { $0.remoteID == remoteID }?.index
    }

    /// Какие книги цикла уже на полке: id записи цикла → книга.
    public func shelved(in books: [BookRecord]) -> [String: BookRecord] {
        let keys = books.map { (book: $0, key: BookMatching.key($0)) }
        var result: [String: BookRecord] = [:]
        for entry in entries {
            let key = entry.matchKey
            if let match = keys.first(where: { BookMatching.matches(key, $0.key) }) { result[entry.id] = match.book }
        }
        return result
    }

    /// Недостающие книги: не на полке, не в «Хочу прочитать», уже изданы.
    public func missing(books: [BookRecord], wishlist: [WishlistItem]) -> [Entry] {
        let shelved = shelved(in: books)
        let wished = wishlist.map(\.matchKey)
        return entries.filter { entry in
            guard shelved[entry.id] == nil, !entry.isUnpublished else { return false }
            let key = entry.matchKey
            return !wished.contains { BookMatching.matches(key, $0) }
        }
    }

    /// Запись «Хочу прочитать» для книги цикла. Id — от источника и номера
    /// произведения: второй раз та же книга не добавится ни здесь, ни на другом устройстве.
    public func wishlistItem(_ entry: Entry, now: Date = Date()) -> WishlistItem {
        WishlistItem(
            id: BookMatching.stableID("\(ref.source.rawValue):\(entry.remoteID)"),
            title: entry.title, authors: entry.authors, series: ref.name, seriesIndex: entry.index,
            recommendedBy: ref.source.title, link: entry.link, coverURL: entry.coverURL, addedAt: now
        )
    }
}

public enum MetadataError: LocalizedError, Equatable, Sendable {
    case offline
    case rateLimited
    case notFound
    case http(Int)
    case badResponse
    case network(String)

    public var errorDescription: String? {
        switch self {
        case .offline:
            String(localized: "Нет подключения к интернету. Сведения можно будет поискать, когда сеть появится.")
        case .rateLimited:
            String(localized: "Сервис просит подождать — слишком много запросов. Попробуйте через минуту.")
        case .notFound:
            String(localized: "Сервис не нашёл такую книгу.")
        case .http(let code):
            String(localized: "Сервис ответил ошибкой \(code). Попробуйте позже или другой источник.")
        case .badResponse:
            String(localized: "Сервис ответил что-то непонятное. Попробуйте позже или другой источник.")
        case .network(let message):
            message
        }
    }

    public var isOffline: Bool { self == .offline }
}

// MARK: - Разбор JSON

/// Ответы сервисов разбираются вручную: типы полей там плавают (номер —
/// то число, то строка; описание Open Library — то строка, то объект).
enum JSONField {
    static func object(_ data: Data) throws -> [String: Any] {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw MetadataError.badResponse }
        return object
    }

    static func int(_ value: Any?) -> Int? {
        if let number = value as? NSNumber { return number.intValue }
        if let text = value as? String { return Int(text.trimmingCharacters(in: .whitespaces)) }
        return nil
    }

    static func string(_ value: Any?) -> String? {
        guard let text = value as? String else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    static func strings(_ value: Any?) -> [String] {
        (value as? [Any] ?? []).compactMap(string)
    }

    /// «8», «1.5», «Book 3» → номер; «—» → nil.
    static func number(_ value: Any?) -> Double? {
        if let number = value as? NSNumber { return number.doubleValue }
        guard let text = value as? String,
              let range = text.range(of: #"\d+(?:[.,]\d+)?"#, options: .regularExpression) else { return nil }
        return Double(text[range].replacingOccurrences(of: ",", with: "."))
    }

    /// Разметка из описаний: BBCode FantLab, HTML, ссылки Markdown Open Library.
    static func plainText(_ text: String?) -> String? {
        guard var text else { return nil }
        text = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        text = text.replacingOccurrences(of: #"(?i)<br\s*/?>"#, with: "\n", options: .regularExpression)
        text = text.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
        text = text.replacingOccurrences(of: #"\[/?[a-zA-Z]+(?:=[^\]]*)?\]"#, with: "", options: .regularExpression)
        // Markdown: [текст][1], [текст](адрес) и сноски «[1]: https://…».
        text = text.replacingOccurrences(of: #"(?m)^\s*\[\d+\]:\s*\S+\s*$"#, with: "", options: .regularExpression)
        text = text.replacingOccurrences(of: #"\[([^\]]+)\]\[\d+\]"#, with: "$1", options: .regularExpression)
        text = text.replacingOccurrences(of: #"\[([^\]]+)\]\([^)]+\)"#, with: "$1", options: .regularExpression)
        for (entity, character) in ["&quot;": "\"", "&laquo;": "«", "&raquo;": "»", "&mdash;": "—", "&ndash;": "–",
                                    "&nbsp;": " ", "&hellip;": "…", "&#39;": "'", "&lt;": "<", "&gt;": ">", "&amp;": "&"] {
            text = text.replacingOccurrences(of: entity, with: character)
        }
        text = text.replacingOccurrences(of: #"[ \t]+\n"#, with: "\n", options: .regularExpression)
        text = text.replacingOccurrences(of: #"\n{3,}"#, with: "\n\n", options: .regularExpression)
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Список ISBN из строки издания FantLab: «5-17-002803-2, 978-5-17-004720-8 (АСТ)».
    static func isbns(_ text: String?) -> [String] {
        guard let text else { return [] }
        return text.components(separatedBy: CharacterSet(charactersIn: ",;"))
            .map { $0.replacingOccurrences(of: #"\([^)]*\)"#, with: "", options: .regularExpression) }
            .compactMap(BookMatching.normalizedISBN)
    }

    static func unique(_ list: [String]) -> [String] {
        var seen = Set<String>()
        return list.filter { seen.insert($0.lowercased()).inserted }
    }
}

// MARK: - FantLab

/// FantLab (api.fantlab.ru): поиск произведений, произведение с циклами,
/// жанрами и изданиями, цикл с составом по порядку.
public enum FantLab {
    static let api = "https://api.fantlab.ru"
    static let site = "https://fantlab.ru"

    /// Что в выдаче поиска не книга: рецензии, статьи, сценарии, комиксы, сами циклы.
    static let skippedKinds: Set<String> = [
        "review", "article", "other", "scenario", "comix", "cycle", "excerpt", "magazine", "conditional_cycle",
        "film", "interview", "reportage", "graphic",
    ]
    /// Тип «цикл» в составе цикла — подцикл, его книги лежат глубже.
    static let cycleTypeIDs: Set<Int> = [4, 5, 6, 7]

    public static func searchURL(_ text: String) -> URL {
        var components = URLComponents(string: "\(api)/search-works")!
        components.queryItems = [URLQueryItem(name: "q", value: text), URLQueryItem(name: "page", value: "1")]
        return components.url!
    }

    public static func workURL(_ id: String) -> URL {
        URL(string: "\(api)/work/\(id)?parents=1&classificatory=1&editions=1")!
    }

    public static func cycleURL(_ id: String) -> URL {
        URL(string: "\(api)/work/\(id)?children=1")!
    }

    public static func pageURL(_ id: String) -> URL {
        URL(string: "\(site)/work\(id)")!
    }

    static func imageURL(_ path: String?) -> URL? {
        guard let path, !path.isEmpty else { return nil }
        return URL(string: path.hasPrefix("http") ? path : site + path)
    }

    /// Выдача `search-works`.
    public static func parseSearch(_ data: Data) throws -> [MetadataCandidate] {
        let root = try JSONField.object(data)
        guard let matches = root["matches"] as? [[String: Any]] else { throw MetadataError.badResponse }
        return matches.compactMap { match in
            guard !skippedKinds.contains(JSONField.string(match["name_eng"]) ?? ""),
                  let id = JSONField.int(match["work_id"]), id > 0,
                  let title = JSONField.string(match["rusname"]) ?? JSONField.string(match["name"]) else { return nil }
            var authors = (1...5).compactMap { JSONField.string(match["autor\($0)_rusname"]) }
            if authors.isEmpty, let all = JSONField.string(match["all_autor_rusname"]) { authors = [all] }
            let picture = [match["pic_edition_id"], match["pic_edition_id_auto"]].compactMap(JSONField.int).first { $0 > 0 }
            return MetadataCandidate(
                source: .fantLab, remoteID: String(id), title: title, authors: authors,
                year: JSONField.int(match["year"]).flatMap { $0 > 0 ? $0 : nil },
                kind: JSONField.string(match["name_show_im"]),
                coverURL: picture.flatMap { URL(string: "\(site)/images/editions/small/\($0)") },
                popularity: JSONField.int(match["markcount"]) ?? 0
            )
        }
    }

    /// Произведение: `/work/<id>?parents=1&classificatory=1&editions=1`.
    /// Номер в цикле здесь не пишут — его знает только состав цикла.
    public static func parseWork(_ data: Data) throws -> MetadataDetails {
        let root = try JSONField.object(data)
        guard let id = JSONField.int(root["work_id"]),
              let title = JSONField.string(root["work_name"]) ?? JSONField.string(root["work_name_orig"]) else {
            throw MetadataError.badResponse
        }
        let authors = (root["authors"] as? [[String: Any]] ?? [])
            .filter { (JSONField.string($0["type"]) ?? "autor") == "autor" }
            .compactMap { JSONField.string($0["name"]) }
        let year = JSONField.int(root["work_year"]).flatMap { $0 > 0 ? $0 : nil }
        let image = JSONField.string(root["image"])
        let coverEdition = image.flatMap { path -> Int? in
            guard let range = path.range(of: #"editions/big/(\d+)"#, options: .regularExpression) else { return nil }
            return Int(path[range].filter(\.isNumber))
        }
        let editions = root["editions"] as? [[String: Any]] ?? []
        let isbns = JSONField.unique(editions.flatMap { JSONField.isbns(JSONField.string($0["isbn"])) })
        let coverISBN = editions.first { JSONField.int($0["edition_id"]) == coverEdition }
            .flatMap { JSONField.isbns(JSONField.string($0["isbn"])).first }
        // Цепочки циклов идут от корня к ближайшему: берём ближайший.
        let chain = ((root["parents"] as? [String: Any])?["cycles"] as? [[[String: Any]]])?.first ?? []
        let series = chain.last.flatMap { cycle -> SeriesRef? in
            guard let cycleID = JSONField.int(cycle["work_id"]), let name = JSONField.string(cycle["work_name"]) else { return nil }
            return SeriesRef(source: .fantLab, id: String(cycleID), name: name)
        }
        let kind = JSONField.string(root["work_type"])?.lowercased()
        let candidate = MetadataCandidate(
            source: .fantLab, remoteID: String(id), title: title, authors: authors, year: year, kind: kind,
            series: series?.name, coverURL: imageURL(JSONField.string(root["image_preview"])), isbns: isbns,
            popularity: JSONField.int(root["val_voters"]) ?? 0
        )
        return MetadataDetails(
            candidate: candidate, title: title, authors: authors, year: year,
            annotation: JSONField.plainText(root["work_description"] as? String),
            tags: genres(root["classificatory"]), coverURL: imageURL(image), isbn: coverISBN, isbns: isbns,
            series: series, seriesIndex: nil
        )
    }

    /// Жанры по голосованию читателей: «Жанры/поджанры» и «Общие характеристики»,
    /// то, за что проголосовала хотя бы половина.
    static func genres(_ value: Any?) -> [String] {
        guard let groups = (value as? [String: Any])?["genre_group"] as? [[String: Any]] else { return [] }
        var result: [String] = []
        func walk(_ list: Any?) {
            for genre in list as? [[String: Any]] ?? [] {
                let percent = (genre["percent"] as? NSNumber)?.doubleValue ?? 1
                guard percent >= 0.5 else { continue }
                if let label = JSONField.string(genre["label"]) { result.append(label) }
                walk(genre["genre"])
            }
        }
        for group in groups where [1, 2].contains(JSONField.int(group["genre_group_id"]) ?? 0) {
            walk(group["genre"])
        }
        return JSONField.unique(result)
    }

    /// Состав цикла: `/work/<id>?children=1`. Книги первого уровня по порядку
    /// сайта; «дополнительные» (`plus`) — без номера; подциклы пропускаются.
    public static func parseCycle(_ data: Data) throws -> SeriesListing {
        let root = try JSONField.object(data)
        guard let id = JSONField.int(root["work_id"]),
              let name = JSONField.string(root["work_name"]) else { throw MetadataError.badResponse }
        let cycleAuthors = (root["authors"] as? [[String: Any]] ?? []).compactMap { JSONField.string($0["name"]) }
        let children = root["children"] as? [[String: Any]] ?? []
        func works(_ depth: Int?) -> [[String: Any]] {
            children.filter { child in
                guard JSONField.int(child["work_id"]) != nil,
                      !cycleTypeIDs.contains(JSONField.int(child["work_type_id"]) ?? 0),
                      !skippedKinds.contains(JSONField.string(child["work_type_name"]) ?? "") else { return false }
                return depth == nil || JSONField.int(child["deep"]) == depth
            }
        }
        // Цикл из одних подциклов («Мир Полудня») — тогда все книги подряд.
        let list = works(1).isEmpty ? works(nil) : works(1)
        var number = 0.0
        let entries = list.compactMap { child -> SeriesListing.Entry? in
            guard let workID = JSONField.int(child["work_id"]),
                  let title = JSONField.string(child["work_name"]) ?? JSONField.string(child["work_name_orig"]) else { return nil }
            let isExtra = JSONField.int(child["plus"]) == 1
            if !isExtra { number += 1 }
            let authors = (child["authors"] as? [[String: Any]] ?? []).compactMap { JSONField.string($0["name"]) }
            return SeriesListing.Entry(
                remoteID: String(workID), title: title, authors: authors.isEmpty ? cycleAuthors : authors,
                year: JSONField.int(child["work_year"]).flatMap { $0 > 0 ? $0 : nil },
                index: isExtra ? nil : number, isExtra: isExtra,
                isUnpublished: JSONField.int(child["work_published"]) == 0 || JSONField.int(child["work_preparing"]) == 1,
                kind: JSONField.string(child["work_type"]), coverURL: nil, source: .fantLab
            )
        }
        return SeriesListing(ref: SeriesRef(source: .fantLab, id: String(id), name: name), entries: entries)
    }
}

// MARK: - Open Library

/// Open Library: `search.json` (в том числе по ISBN и по ключу серии),
/// `works/<ключ>.json`, обложки covers.openlibrary.org.
public enum OpenLibrary {
    static let site = "https://openlibrary.org"
    static let searchFields = "key,title,author_name,first_publish_year,cover_i,isbn,subject,series_key,series_name,series_position,edition_count"
    static let seriesFields = "key,title,author_name,first_publish_year,cover_i,series_key,series_name,series_position"

    public static func searchURL(title: String, author: String?) -> URL {
        var items = [URLQueryItem(name: "title", value: title)]
        if let author, !author.isEmpty { items.append(URLQueryItem(name: "author", value: author)) }
        return search(items + [URLQueryItem(name: "limit", value: "20")], fields: searchFields)
    }

    public static func searchURL(_ text: String) -> URL {
        search([URLQueryItem(name: "q", value: text), URLQueryItem(name: "limit", value: "20")], fields: searchFields)
    }

    public static func isbnURL(_ isbn: String) -> URL {
        search([URLQueryItem(name: "isbn", value: isbn), URLQueryItem(name: "limit", value: "5")], fields: searchFields)
    }

    public static func seriesURL(_ key: String) -> URL {
        search([URLQueryItem(name: "q", value: "series_key:\(seriesKey(key))"), URLQueryItem(name: "limit", value: "100")],
               fields: seriesFields)
    }

    static func search(_ items: [URLQueryItem], fields: String) -> URL {
        var components = URLComponents(string: "\(site)/search.json")!
        components.queryItems = items + [URLQueryItem(name: "fields", value: fields)]
        // «+» в запросе Open Library читает как пробел — кодируем явно.
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return components.url!
    }

    public static func workURL(_ key: String) -> URL {
        URL(string: "\(site)\(workKey(key)).json")!
    }

    public static func pageURL(_ key: String) -> URL {
        URL(string: "\(site)\(workKey(key))")!
    }

    /// Обложка по номеру: S, M, L. `default=false` — вместо серой заглушки 404.
    public static func coverURL(_ id: Int, size: String) -> URL {
        URL(string: "https://covers.openlibrary.org/b/id/\(id)-\(size).jpg?default=false")!
    }

    static func workKey(_ key: String) -> String {
        key.hasPrefix("/works/") ? key : "/works/\(key)"
    }

    /// «/series/OL339711L» → «OL339711L».
    static func seriesKey(_ key: String) -> String {
        key.components(separatedBy: "/").last ?? key
    }

    /// Темы Open Library — вперемешку жанры, персонажи, премии и служебные метки.
    /// Оставляем короткие человеческие, не больше шести.
    static func tags(_ subjects: [String]) -> [String] {
        let noise = ["award", "translation", "open library", "staff picks", "accessible book", "protected daisy", "in library",
                     "new york times", "reviewed", "large type"]
        // Запятая — склейка фасетов («Fiction, fantasy, general»), скобки — места и персонажи.
        let clean = subjects.filter { subject in
            let lower = subject.lowercased()
            return subject.count <= 40 && lower != "fiction" && !subject.contains { ":=,()".contains($0) }
                && !noise.contains { lower.contains($0) }
        }
        return Array(JSONField.unique(clean).prefix(6))
    }

    static func candidate(_ doc: [String: Any]) -> MetadataCandidate? {
        guard let key = JSONField.string(doc["key"]), let title = JSONField.string(doc["title"]) else { return nil }
        let seriesKeys = JSONField.strings(doc["series_key"])
        let seriesNames = JSONField.strings(doc["series_name"])
        let positions = doc["series_position"] as? [Any] ?? []
        var candidate = MetadataCandidate(
            source: .openLibrary, remoteID: key, title: title, authors: JSONField.strings(doc["author_name"]),
            year: JSONField.int(doc["first_publish_year"]),
            series: seriesNames.first, seriesIndex: positions.first.flatMap(JSONField.number),
            coverURL: JSONField.int(doc["cover_i"]).flatMap { $0 > 0 ? coverURL($0, size: "M") : nil },
            isbns: JSONField.unique(JSONField.strings(doc["isbn"]).compactMap(BookMatching.normalizedISBN)),
            popularity: JSONField.int(doc["edition_count"]) ?? 0,
            tags: tags(JSONField.strings(doc["subject"]))
        )
        candidate.seriesKey = seriesKeys.first
        return candidate
    }

    public static func parseSearch(_ data: Data) throws -> [MetadataCandidate] {
        let root = try JSONField.object(data)
        guard let docs = root["docs"] as? [[String: Any]] else { throw MetadataError.badResponse }
        return docs.compactMap(candidate)
    }

    /// Работа: описание, темы, серия, обложки. Авторов по именам тут нет (только
    /// ключи) — они берутся из строки поиска.
    public static func parseWork(_ data: Data, candidate: MetadataCandidate) throws -> MetadataDetails {
        let root = try JSONField.object(data)
        guard JSONField.string(root["key"]) != nil else { throw MetadataError.badResponse }
        let description: String? = {
            if let text = root["description"] as? String { return text }
            return (root["description"] as? [String: Any]).flatMap { $0["value"] as? String }
        }()
        // Всё после черты — «Also contained in», списки изданий: не аннотация.
        let annotation = description.map { $0.components(separatedBy: "----------").first ?? $0 }
        let workTags = tags(JSONField.strings(root["subjects"]))
        let cover = (root["covers"] as? [Any] ?? []).compactMap(JSONField.int).first { $0 > 0 }
        var series: SeriesRef?
        var index = candidate.seriesIndex
        if let first = (root["series"] as? [[String: Any]])?.first,
           let key = JSONField.string((first["series"] as? [String: Any])?["key"]) {
            series = SeriesRef(source: .openLibrary, id: seriesKey(key), name: candidate.series ?? "")
            index = JSONField.number(first["position"]) ?? index
        } else if let key = candidate.seriesKey, let name = candidate.series {
            series = SeriesRef(source: .openLibrary, id: seriesKey(key), name: name)
        }
        if series?.name.isEmpty == true { series = nil }
        return MetadataDetails(
            candidate: candidate, title: JSONField.string(root["title"]) ?? candidate.title, authors: candidate.authors,
            year: candidate.year, annotation: JSONField.plainText(annotation),
            tags: workTags.isEmpty ? candidate.tags : workTags,
            coverURL: cover.map { coverURL($0, size: "L") } ?? candidate.coverURL.map { URL(string: $0.absoluteString.replacingOccurrences(of: "-M.jpg", with: "-L.jpg")) ?? $0 },
            isbn: nil, isbns: candidate.isbns, series: series, seriesIndex: series == nil ? nil : index
        )
    }

    /// Книги серии по ключу, по номеру в серии.
    public static func parseSeries(_ data: Data, ref: SeriesRef) throws -> SeriesListing {
        let root = try JSONField.object(data)
        guard let docs = root["docs"] as? [[String: Any]] else { throw MetadataError.badResponse }
        let wanted = seriesKey(ref.id)
        var name = ref.name
        let entries = docs.compactMap { doc -> SeriesListing.Entry? in
            guard let key = JSONField.string(doc["key"]), let title = JSONField.string(doc["title"]) else { return nil }
            let keys = JSONField.strings(doc["series_key"])
            let position = keys.firstIndex(of: wanted)
            let names = JSONField.strings(doc["series_name"])
            if name.isEmpty, let position, position < names.count { name = names[position] }
            let positions = doc["series_position"] as? [Any] ?? []
            let index = position.flatMap { $0 < positions.count ? JSONField.number(positions[$0]) : nil }
            return SeriesListing.Entry(
                remoteID: key, title: title, authors: JSONField.strings(doc["author_name"]),
                year: JSONField.int(doc["first_publish_year"]), index: index, isExtra: index == nil, isUnpublished: false,
                kind: nil, coverURL: JSONField.int(doc["cover_i"]).flatMap { $0 > 0 ? coverURL($0, size: "M") : nil },
                source: .openLibrary
            )
        }
        .sorted { a, b in
            switch (a.index, b.index) {
            case let (x?, y?): x == y ? (a.year ?? 0) < (b.year ?? 0) : x < y
            case (.some, nil): true
            case (nil, .some): false
            case (nil, nil): (a.year ?? 0) < (b.year ?? 0)
            }
        }
        return SeriesListing(ref: SeriesRef(source: .openLibrary, id: wanted, name: name), entries: entries)
    }
}
