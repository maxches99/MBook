import Foundation

// Источники сведений о комиксах и манге (ADR-092). Разбор — вручную, как у
// FantLab и Open Library: типы полей у сервисов плавают (год — то строка, то число).

extension JSONField {
    /// «2013-06-01» → 2013.
    static func year(fromDate value: Any?) -> Int? {
        guard let text = string(value), text.count >= 4, let year = Int(text.prefix(4)), year > 0 else { return nil }
        return year
    }

    static func url(_ value: Any?) -> URL? {
        string(value).flatMap(URL.init(string:))
    }
}

/// Участники с ролями → авторы для полки: сценаристы, затем художники, без повторов
/// (как `ComicInfo.metadata`).
enum ComicCredits {
    static func authors(_ credits: [BookCredit]) -> [String] {
        var result: [String] = []
        let order: [CreditRole] = [.writer, .artist, .penciller]
        for role in order {
            for credit in credits where credit.kind == role && !result.contains(credit.name) { result.append(credit.name) }
        }
        return result
    }

    static func make(_ pairs: [(label: String, name: String)]) -> [BookCredit] {
        var result: [BookCredit] = []
        for (label, name) in pairs {
            let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { continue }
            for role in CreditRole.parse(label) {
                let credit = BookCredit(role: role, name: name)
                if !result.contains(credit) { result.append(credit) }
            }
        }
        return result
    }
}

extension BookCredit {
    /// «Сценарий: Брайан К. Вон · Рисунок: Фиона Стейплс» — по ролям в порядке ComicInfo.
    public static func line(_ credits: [BookCredit]) -> String {
        var parts: [String] = []
        for role in CreditRole.allCases {
            let names = credits.filter { $0.kind == role }.map(\.name)
            if !names.isEmpty { parts.append("\(role.title): \(names.joined(separator: ", "))") }
        }
        return parts.joined(separator: " · ")
    }
}

// MARK: - Metron

/// Metron (metron.cloud): база западных комиксов, открытая, с API по токену
/// (раньше — имя и пароль). Выпуски, серия по порядку, участники с ролями,
/// жанры серии, возрастной рейтинг, ссылки на ComicVine и GCD.
public enum Metron {
    static let api = "https://metron.cloud/api"
    static let site = "https://metron.cloud"

    public static func issueSearchURL(series: String, number: String?) -> URL {
        var components = URLComponents(string: "\(api)/issue/")!
        var items = [URLQueryItem(name: "series_name", value: series)]
        if let number { items.append(URLQueryItem(name: "number", value: number)) }
        components.queryItems = items
        return components.url!
    }

    public static func issueURL(_ id: String) -> URL { URL(string: "\(api)/issue/\(id)/")! }

    public static func seriesIssuesURL(_ id: String, page: Int = 1) -> URL {
        URL(string: page == 1 ? "\(api)/series/\(id)/issue_list/" : "\(api)/series/\(id)/issue_list/?page=\(page)")!
    }

    public static func pageURL(issue id: String) -> URL { URL(string: "\(site)/issue/\(id)/")! }

    static func request(_ url: URL, credentials: ComicCredentials) throws -> MetadataRequest {
        guard let authorization = credentials.metronAuthorization else { throw MetadataError.missingCredentials(.metron) }
        return MetadataRequest(url: url, headers: ["Authorization": authorization])
    }

    static func candidate(_ item: [String: Any]) -> MetadataCandidate? {
        guard let id = JSONField.int(item["id"]) else { return nil }
        let series = item["series"] as? [String: Any] ?? [:]
        let seriesName = JSONField.string(series["name"]) ?? ""
        let number = JSONField.string(item["number"]) ?? JSONField.int(item["number"]).map(String.init)
        let title = number.map { "\(seriesName) #\($0)" } ?? JSONField.string(item["issue"]) ?? seriesName
        var candidate = MetadataCandidate(
            source: .metron, remoteID: String(id), title: title, authors: [],
            year: JSONField.year(fromDate: item["cover_date"]), kind: String(localized: "выпуск"),
            series: seriesName.isEmpty ? nil : seriesName, seriesIndex: number.flatMap(ComicQuery.numeric),
            coverURL: JSONField.url(item["image"])
        )
        candidate.issueNumber = number
        candidate.seriesYear = JSONField.int(series["year_began"])
        candidate.seriesID = JSONField.int(series["id"]).map(String.init)
        return candidate
    }

    /// Выдача `/issue/?series_name=…&number=…` и страница `/series/<id>/issue_list/`.
    public static func parseIssueList(_ data: Data) throws -> (items: [MetadataCandidate], next: URL?) {
        let root = try JSONField.object(data)
        guard let results = root["results"] as? [[String: Any]] else { throw MetadataError.badResponse }
        return (results.compactMap(candidate), JSONField.url(root["next"]))
    }

    /// Выпуск: `/issue/<id>/`.
    public static func parseIssue(_ data: Data) throws -> MetadataDetails {
        let root = try JSONField.object(data)
        guard let id = JSONField.int(root["id"]), let series = root["series"] as? [String: Any],
              let seriesName = JSONField.string(series["name"]) else { throw MetadataError.badResponse }
        let number = JSONField.string(root["number"])
        let stories = JSONField.strings(root["name"])
        var title = number.map { "\(seriesName) #\($0)" } ?? seriesName
        if let collection = JSONField.string(root["title"]) {
            title += ": \(collection)"
        } else if let story = stories.first {
            title += ": \(story)"
        }
        let credits = ComicCredits.make((root["credits"] as? [[String: Any]] ?? []).flatMap { credit -> [(label: String, name: String)] in
            let name = JSONField.string(credit["creator"]) ?? ""
            return (credit["role"] as? [[String: Any]] ?? []).compactMap { JSONField.string($0["name"]) }.map { ($0, name) }
        })
        let authors = ComicCredits.authors(credits)
        let year = JSONField.year(fromDate: root["cover_date"])
        let genres = (series["genres"] as? [[String: Any]] ?? []).compactMap { JSONField.string($0["name"]) }
        let rating = (root["rating"] as? [String: Any]).flatMap { JSONField.string($0["name"]) }
        let page = JSONField.url(root["resource_url"])
        var candidate = MetadataCandidate(
            source: .metron, remoteID: String(id), title: title, authors: authors, year: year, kind: String(localized: "выпуск"),
            series: seriesName, seriesIndex: number.flatMap(ComicQuery.numeric), coverURL: JSONField.url(root["image"]),
            isbns: JSONField.string(root["isbn"]).flatMap(BookMatching.normalizedISBN).map { [$0] } ?? []
        )
        candidate.issueNumber = number
        candidate.seriesYear = JSONField.int(series["year_began"])
        candidate.seriesID = JSONField.int(series["id"]).map(String.init)
        candidate.publisher = (root["publisher"] as? [String: Any]).flatMap { JSONField.string($0["name"]) }
        candidate.page = page
        var links: [MetadataLink] = []
        if let cv = JSONField.int(root["cv_id"]) {
            links.append(MetadataLink(title: "ComicVine", url: ComicVine.pageURL(issue: String(cv))))
        }
        if let gcd = JSONField.int(root["gcd_id"]), let url = URL(string: "https://www.comics.org/issue/\(gcd)/") {
            links.append(MetadataLink(title: "Grand Comics Database", url: url))
        }
        return MetadataDetails(
            candidate: candidate, title: title, authors: authors, year: year,
            annotation: JSONField.plainText(root["desc"] as? String), tags: genres, coverURL: candidate.coverURL,
            isbn: candidate.isbns.first, isbns: candidate.isbns,
            series: candidate.seriesID.map { SeriesRef(source: .metron, id: $0, name: seriesName) },
            seriesIndex: candidate.seriesIndex, publisher: candidate.publisher, credits: credits,
            ageRating: rating.flatMap { $0.caseInsensitiveCompare("Unknown") == .orderedSame ? nil : $0 },
            links: links, issueNumber: number
        )
    }

    static func listing(_ ref: SeriesRef, issues: [MetadataCandidate]) -> SeriesListing {
        let entries = issues.map { issue in
            var entry = SeriesListing.Entry(
                remoteID: issue.remoteID, title: issue.title, authors: [], year: issue.year, index: issue.seriesIndex,
                isExtra: issue.seriesIndex == nil, isUnpublished: false, kind: nil, coverURL: issue.coverURL, source: .metron
            )
            entry.issueNumber = issue.issueNumber
            return entry
        }
        return SeriesListing(ref: ref, entries: ComicListing.sorted(entries))
    }
}

enum ComicListing {
    /// По номеру; без номера — в конце, в порядке источника.
    static func sorted(_ entries: [SeriesListing.Entry]) -> [SeriesListing.Entry] {
        entries.enumerated().sorted { a, b in
            switch (a.element.index, b.element.index) {
            case let (x?, y?): x == y ? a.offset < b.offset : x < y
            case (.some, nil): true
            case (nil, .some): false
            case (nil, nil): a.offset < b.offset
            }
        }.map(\.element)
    }

    /// Тома манги 1…N по числу томов у источника: отдельной выдачи томов нет ни у
    /// MangaUpdates, ни у AniList. Запись тома ведёт на страницу серии.
    static func volumes(_ ref: SeriesRef, count: Int, authors: [String], page: URL) -> SeriesListing {
        let entries = (1...max(1, min(count, 300))).map { number in
            var entry = SeriesListing.Entry(
                remoteID: "\(ref.id)-v\(number)", title: String(localized: "\(ref.name), том \(number)"), authors: authors,
                year: nil, index: Double(number), isExtra: false, isUnpublished: false, kind: nil, coverURL: nil, source: ref.source
            )
            entry.issueNumber = String(number)
            entry.page = page
            return entry
        }
        return SeriesListing(ref: ref, entries: count > 0 ? entries : [])
    }
}

// MARK: - ComicVine

/// ComicVine (comicvine.gamespot.com): самая полная база, но по ключу и с квотой —
/// 200 запросов в час на ресурс. Поиск — в два шага: серии (volume) по названию,
/// потом выпуски этих серий с нужным номером одним запросом.
public enum ComicVine {
    static let api = "https://comicvine.gamespot.com/api"
    static let site = "https://comicvine.gamespot.com"

    static func url(_ path: String, key: String, _ items: [URLQueryItem]) -> URL {
        var components = URLComponents(string: "\(api)/\(path)")!
        components.queryItems = [URLQueryItem(name: "api_key", value: key), URLQueryItem(name: "format", value: "json")] + items
        return components.url!
    }

    public static func volumeSearchURL(_ text: String, key: String) -> URL {
        url("search/", key: key, [
            URLQueryItem(name: "resources", value: "volume"), URLQueryItem(name: "query", value: text),
            URLQueryItem(name: "field_list", value: "id,name,start_year,publisher,count_of_issues,image,site_detail_url"),
            URLQueryItem(name: "limit", value: "10"),
        ])
    }

    public static func issuesURL(volumes: [String], number: String?, key: String) -> URL {
        var filter = "volume:\(volumes.joined(separator: "|"))"
        if let number { filter += ",issue_number:\(number)" }
        return url("issues/", key: key, [
            URLQueryItem(name: "filter", value: filter),
            URLQueryItem(name: "field_list", value: "id,name,issue_number,cover_date,image,volume,site_detail_url"),
            URLQueryItem(name: "sort", value: "cover_date:asc"), URLQueryItem(name: "limit", value: "30"),
        ])
    }

    public static func issueURL(_ id: String, key: String) -> URL {
        url("issue/4000-\(id)/", key: key, [URLQueryItem(
            name: "field_list", value: "id,name,issue_number,cover_date,description,deck,image,person_credits,volume,site_detail_url"
        )])
    }

    public static func volumeURL(_ id: String, key: String) -> URL {
        url("volume/4050-\(id)/", key: key, [URLQueryItem(
            name: "field_list", value: "id,name,start_year,publisher,issues,count_of_issues,site_detail_url,image"
        )])
    }

    public static func pageURL(issue id: String) -> URL { URL(string: "\(site)/issue/4000-\(id)/")! }

    static func request(_ url: URL) -> MetadataRequest {
        MetadataRequest(url: url, secretQueryItems: ["api_key"], validate: { try status($0) })
    }

    /// `status_code` в теле: 1 — хорошо, 100 — неверный ключ, 101 — нет такого,
    /// 107 — лимит. Ответ с ошибкой приходит и с кодом 200 — в кэш он не попадает.
    static func status(_ data: Data) throws {
        let root = try JSONField.object(data)
        switch JSONField.int(root["status_code"]) {
        case 1: return
        case 100: throw MetadataError.unauthorized
        case 101: throw MetadataError.notFound
        case 107: throw MetadataError.rateLimited
        default: throw MetadataError.badResponse
        }
    }

    public struct Volume: Sendable, Hashable {
        public var id: String
        public var name: String
        public var startYear: Int?
        public var publisher: String?
        public var issueCount: Int?
    }

    public static func parseVolumes(_ data: Data) throws -> [Volume] {
        try status(data)
        let root = try JSONField.object(data)
        return (root["results"] as? [[String: Any]] ?? []).compactMap { item in
            guard let id = JSONField.int(item["id"]), let name = JSONField.string(item["name"]) else { return nil }
            return Volume(id: String(id), name: name, startYear: JSONField.int(item["start_year"]),
                          publisher: (item["publisher"] as? [String: Any]).flatMap { JSONField.string($0["name"]) },
                          issueCount: JSONField.int(item["count_of_issues"]))
        }
    }

    static func image(_ value: Any?, size: String) -> URL? {
        guard let image = value as? [String: Any] else { return nil }
        return JSONField.url(image[size]) ?? JSONField.url(image["original_url"])
    }

    public static func parseIssues(_ data: Data, volumes: [Volume]) throws -> [MetadataCandidate] {
        try status(data)
        let root = try JSONField.object(data)
        let byID = Dictionary(volumes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return (root["results"] as? [[String: Any]] ?? []).compactMap { item in
            guard let id = JSONField.int(item["id"]) else { return nil }
            let volume = item["volume"] as? [String: Any] ?? [:]
            let volumeID = JSONField.int(volume["id"]).map(String.init)
            let known = volumeID.flatMap { byID[$0] }
            let seriesName = JSONField.string(volume["name"]) ?? known?.name ?? ""
            let number = JSONField.string(item["issue_number"])
            var title = number.map { "\(seriesName) #\($0)" } ?? seriesName
            if let name = JSONField.string(item["name"]) { title += ": \(name)" }
            var candidate = MetadataCandidate(
                source: .comicVine, remoteID: String(id), title: title, authors: [],
                year: JSONField.year(fromDate: item["cover_date"]), kind: String(localized: "выпуск"), series: seriesName,
                seriesIndex: number.flatMap(ComicQuery.numeric), coverURL: image(item["image"], size: "small_url")
            )
            candidate.issueNumber = number
            candidate.seriesID = volumeID
            candidate.seriesYear = known?.startYear
            candidate.publisher = known?.publisher
            candidate.page = JSONField.url(item["site_detail_url"])
            return candidate
        }
    }

    /// Выпуск: `/issue/4000-<id>/`. Издатель и год серии — из кандидата: у выпуска их нет.
    public static func parseIssue(_ data: Data, candidate: MetadataCandidate) throws -> MetadataDetails {
        try status(data)
        let root = try JSONField.object(data)
        guard let item = root["results"] as? [String: Any], let id = JSONField.int(item["id"]) else { throw MetadataError.badResponse }
        let volume = item["volume"] as? [String: Any] ?? [:]
        let seriesName = JSONField.string(volume["name"]) ?? candidate.series ?? ""
        let number = JSONField.string(item["issue_number"])
        var title = number.map { "\(seriesName) #\($0)" } ?? seriesName
        if let name = JSONField.string(item["name"]) { title += ": \(name)" }
        // Роли — строкой через запятую: «writer, cover».
        let credits = ComicCredits.make((item["person_credits"] as? [[String: Any]] ?? []).flatMap { person -> [(label: String, name: String)] in
            let name = JSONField.string(person["name"]) ?? ""
            return (JSONField.string(person["role"]) ?? "").split(separator: ",").map { (String($0), name) }
        })
        let authors = ComicCredits.authors(credits)
        var updated = candidate
        updated.remoteID = String(id)
        updated.title = title
        updated.authors = authors
        updated.issueNumber = number
        updated.seriesIndex = number.flatMap(ComicQuery.numeric)
        updated.seriesID = JSONField.int(volume["id"]).map(String.init) ?? candidate.seriesID
        updated.page = JSONField.url(item["site_detail_url"]) ?? candidate.page
        let annotation = JSONField.plainText((item["description"] as? String) ?? (item["deck"] as? String))
        return MetadataDetails(
            candidate: updated, title: title, authors: authors, year: JSONField.year(fromDate: item["cover_date"]) ?? candidate.year,
            annotation: annotation, tags: [], coverURL: image(item["image"], size: "super_url") ?? candidate.coverURL,
            isbn: nil, isbns: [],
            series: updated.seriesID.map { SeriesRef(source: .comicVine, id: $0, name: seriesName) },
            seriesIndex: updated.seriesIndex, publisher: candidate.publisher, credits: credits, issueNumber: number
        )
    }

    /// Серия: `/volume/4050-<id>/` — все выпуски с номерами.
    public static func parseVolume(_ data: Data, ref: SeriesRef) throws -> SeriesListing {
        try status(data)
        let root = try JSONField.object(data)
        guard let item = root["results"] as? [String: Any] else { throw MetadataError.badResponse }
        let name = JSONField.string(item["name"]) ?? ref.name
        let entries = (item["issues"] as? [[String: Any]] ?? []).compactMap { issue -> SeriesListing.Entry? in
            guard let id = JSONField.int(issue["id"]) else { return nil }
            let number = JSONField.string(issue["issue_number"])
            var title = number.map { "\(name) #\($0)" } ?? name
            if let issueName = JSONField.string(issue["name"]) { title += ": \(issueName)" }
            var entry = SeriesListing.Entry(
                remoteID: String(id), title: title, authors: [], year: nil, index: number.flatMap(ComicQuery.numeric),
                isExtra: number == nil, isUnpublished: false, kind: nil, coverURL: nil, source: .comicVine
            )
            entry.issueNumber = number
            entry.page = JSONField.url(issue["site_detail_url"])
            return entry
        }
        return SeriesListing(ref: SeriesRef(source: .comicVine, id: ref.id, name: name), entries: ComicListing.sorted(entries))
    }
}

// MARK: - MangaUpdates

/// MangaUpdates (api.mangaupdates.com, без ключа): серии манги, манхвы и маньхуа —
/// другие названия (в том числе русские), авторы и художники, издатели, жанры,
/// число томов. Додзинси, ранобэ и артбуки из выдачи выбрасываются.
public enum MangaUpdates {
    static let api = "https://api.mangaupdates.com/v1"
    static let skippedTypes: Set<String> = ["doujinshi", "novel", "artbook", "drama cd"]

    public static func searchRequest(_ text: String) -> MetadataRequest {
        let body = try? JSONSerialization.data(withJSONObject: ["search": text, "perpage": 10] as [String: Any], options: [.sortedKeys])
        return MetadataRequest(url: URL(string: "\(api)/series/search")!, method: "POST", body: body,
                               headers: ["Content-Type": "application/json"])
    }

    public static func seriesURL(_ id: String) -> URL { URL(string: "\(api)/series/\(id)")! }

    public static func pageURL(_ id: String) -> URL { URL(string: "https://www.mangaupdates.com/series.html?id=\(id)")! }

    static func kind(_ type: String?) -> String? {
        switch type?.lowercased() {
        case "manga": String(localized: "манга")
        case "manhwa": String(localized: "манхва")
        case "manhua": String(localized: "маньхуа")
        case nil: nil
        case let other?: other
        }
    }

    static func genres(_ value: Any?) -> [String] {
        (value as? [[String: Any]] ?? []).compactMap { JSONField.string($0["genre"]) }
    }

    /// Рейтинг по жанрам: у MangaUpdates его нет, но «Adult», «Hentai», «Smut» и
    /// «Mature» говорят сами за себя. Значения — как в ComicInfo.
    static func ageRating(_ genres: [String]) -> String? {
        let set = Set(genres.map { $0.lowercased() })
        if !set.isDisjoint(with: ["adult", "hentai", "smut"]) { return "Adults Only 18+" }
        if set.contains("mature") { return "Mature 17+" }
        return nil
    }

    public static func parseSearch(_ data: Data) throws -> [MetadataCandidate] {
        let root = try JSONField.object(data)
        guard let results = root["results"] as? [[String: Any]] else { throw MetadataError.badResponse }
        return results.compactMap { result in
            guard let record = result["record"] as? [String: Any], let id = JSONField.int(record["series_id"]),
                  let title = JSONField.string(record["title"]) else { return nil }
            let type = JSONField.string(record["type"])
            guard !skippedTypes.contains(type?.lowercased() ?? "") else { return nil }
            let image = (record["image"] as? [String: Any])?["url"] as? [String: Any]
            var candidate = MetadataCandidate(
                source: .mangaUpdates, remoteID: String(id), title: title, authors: [],
                year: JSONField.int(record["year"]), kind: kind(type), series: title,
                coverURL: JSONField.url(image?["thumb"]) ?? JSONField.url(image?["original"]),
                popularity: JSONField.int(record["rating_votes"]) ?? 0, tags: genres(record["genres"])
            )
            candidate.page = JSONField.url(record["url"])
            candidate.seriesID = String(id)
            candidate.alternativeTitles = [JSONField.string(result["hit_title"])].compactMap { $0 }
            return candidate
        }
    }

    /// Серия: `/series/<id>`. Номер тома — от книги (`volume`): у MangaUpdates томов отдельно нет.
    /// Издатель — японский (`Original`), для английских книг — английский, если он есть.
    public static func parseSeries(_ data: Data, volume: Double?, language: String?) throws -> (MetadataDetails, volumes: Int?) {
        let root = try JSONField.object(data)
        guard let id = JSONField.int(root["series_id"]), let title = JSONField.string(root["title"]) else { throw MetadataError.badResponse }
        let credits = ComicCredits.make((root["authors"] as? [[String: Any]] ?? []).map { author in
            (JSONField.string(author["type"]) ?? "", JSONField.string(author["name"]) ?? "")
        })
        let authors = ComicCredits.authors(credits)
        let publishers = root["publishers"] as? [[String: Any]] ?? []
        func publisher(_ type: String) -> String? {
            publishers.first { JSONField.string($0["type"]) == type }.flatMap { JSONField.string($0["publisher_name"]) }
        }
        let english = (language ?? "").lowercased().hasPrefix("en")
        let tags = genres(root["genres"])
        let image = (root["image"] as? [String: Any])?["url"] as? [String: Any]
        let status = JSONField.string(root["status"]) ?? ""
        let volumes = status.range(of: #"(\d+)\s+Volumes?"#, options: [.regularExpression, .caseInsensitive])
            .flatMap { Int(status[$0].prefix { $0.isNumber }) }
        var candidate = MetadataCandidate(
            source: .mangaUpdates, remoteID: String(id), title: title, authors: authors,
            year: JSONField.int(root["year"]), kind: kind(JSONField.string(root["type"])), series: title,
            seriesIndex: volume, coverURL: JSONField.url(image?["thumb"]),
            popularity: JSONField.int(root["rating_votes"]) ?? 0, tags: tags
        )
        candidate.page = JSONField.url(root["url"])
        candidate.seriesID = String(id)
        candidate.alternativeTitles = (root["associated"] as? [[String: Any]] ?? []).compactMap { JSONField.string($0["title"]) }
        candidate.publisher = (english ? publisher("English") : nil) ?? publisher("Original")
        let details = MetadataDetails(
            candidate: candidate, title: volume.map { String(localized: "\(title), том \(ComicQuery.format($0))") } ?? title,
            authors: authors, year: candidate.year, annotation: JSONField.plainText(root["description"] as? String), tags: tags,
            coverURL: JSONField.url(image?["original"]), isbn: nil, isbns: [],
            series: SeriesRef(source: .mangaUpdates, id: String(id), name: title), seriesIndex: volume,
            publisher: candidate.publisher, credits: credits, ageRating: ageRating(tags), links: [],
            issueNumber: volume.map(ComicQuery.format)
        )
        return (details, volumes)
    }
}

// MARK: - AniList

/// AniList (graphql.anilist.co, без ключа): манга с названиями на ромадзи,
/// английском и японском, авторы по ролям, жанры, число томов у законченных,
/// «18+», ссылка на MyAnimeList.
public enum AniList {
    static let endpoint = URL(string: "https://graphql.anilist.co")!
    static let fields = """
    id idMal title { romaji english native } synonyms format status volumes chapters countryOfOrigin isAdult popularity \
    startDate { year month day } coverImage { large medium } genres tags { name rank isMediaSpoiler } \
    description(asHtml: false) siteUrl staff(perPage: 15) { edges { role node { name { full } } } }
    """

    static func request(query: String, variables: [String: Any]) -> MetadataRequest {
        let body = try? JSONSerialization.data(withJSONObject: ["query": query, "variables": variables] as [String: Any], options: [.sortedKeys])
        return MetadataRequest(url: endpoint, method: "POST", body: body, headers: ["Content-Type": "application/json"])
    }

    public static func searchRequest(_ text: String) -> MetadataRequest {
        request(query: "query ($search: String) { Page(perPage: 10) { media(search: $search, type: MANGA, sort: SEARCH_MATCH) { \(fields) } } }",
                variables: ["search": text])
    }

    public static func mediaRequest(_ id: String) -> MetadataRequest {
        request(query: "query ($id: Int) { Media(id: $id, type: MANGA) { \(fields) } }", variables: ["id": Int(id) ?? 0])
    }

    public static func pageURL(_ id: String) -> URL { URL(string: "https://anilist.co/manga/\(id)")! }

    static func kind(format: String?, country: String?) -> String? {
        switch format {
        case "ONE_SHOT": return String(localized: "ваншот")
        case "MANGA", nil:
            switch country {
            case "KR": return String(localized: "манхва")
            case "CN", "TW": return String(localized: "маньхуа")
            default: return String(localized: "манга")
            }
        default: return format?.lowercased()
        }
    }

    static func titles(_ media: [String: Any]) -> (display: String, all: [String])? {
        let title = media["title"] as? [String: Any] ?? [:]
        let english = JSONField.string(title["english"])
        let romaji = JSONField.string(title["romaji"])
        let native = JSONField.string(title["native"])
        guard let display = english ?? romaji ?? native else { return nil }
        return (display, JSONField.unique([english, romaji, native].compactMap { $0 } + JSONField.strings(media["synonyms"])))
    }

    static func errors(_ root: [String: Any]) throws {
        guard let errors = root["errors"] as? [[String: Any]], !errors.isEmpty else { return }
        if errors.contains(where: { JSONField.int($0["status"]) == 404 }) { throw MetadataError.notFound }
        if errors.contains(where: { JSONField.int($0["status"]) == 429 }) { throw MetadataError.rateLimited }
        throw MetadataError.badResponse
    }

    static func candidate(_ media: [String: Any]) -> MetadataCandidate? {
        guard let id = JSONField.int(media["id"]), let titles = titles(media) else { return nil }
        let format = JSONField.string(media["format"])
        guard format != "NOVEL" else { return nil }
        let cover = media["coverImage"] as? [String: Any]
        let credits = staff(media)
        var candidate = MetadataCandidate(
            source: .aniList, remoteID: String(id), title: titles.display, authors: ComicCredits.authors(credits),
            year: JSONField.int((media["startDate"] as? [String: Any])?["year"]),
            kind: kind(format: format, country: JSONField.string(media["countryOfOrigin"])), series: titles.display,
            coverURL: JSONField.url(cover?["medium"]) ?? JSONField.url(cover?["large"]),
            popularity: JSONField.int(media["popularity"]) ?? 0, tags: JSONField.strings(media["genres"])
        )
        candidate.alternativeTitles = titles.all
        candidate.page = JSONField.url(media["siteUrl"])
        candidate.seriesID = String(id)
        return candidate
    }

    static func staff(_ media: [String: Any]) -> [BookCredit] {
        let edges = (media["staff"] as? [String: Any])?["edges"] as? [[String: Any]] ?? []
        return ComicCredits.make(edges.map { edge in
            let name = ((edge["node"] as? [String: Any])?["name"] as? [String: Any]).flatMap { JSONField.string($0["full"]) } ?? ""
            return (JSONField.string(edge["role"]) ?? "", name)
        })
    }

    public static func parseSearch(_ data: Data) throws -> [MetadataCandidate] {
        let root = try JSONField.object(data)
        try errors(root)
        guard let media = ((root["data"] as? [String: Any])?["Page"] as? [String: Any])?["media"] as? [[String: Any]] else {
            throw MetadataError.badResponse
        }
        return media.compactMap(candidate)
    }

    public static func parseMedia(_ data: Data, volume: Double?) throws -> (MetadataDetails, volumes: Int?) {
        let root = try JSONField.object(data)
        try errors(root)
        guard let media = (root["data"] as? [String: Any])?["Media"] as? [String: Any],
              var candidate = candidate(media) else { throw MetadataError.badResponse }
        candidate.seriesIndex = volume
        let credits = staff(media)
        // Жанры и самые уверенные теги (без спойлеров): «Comedy», «Slice of Life», «Iyashikei».
        let tags = JSONField.unique(JSONField.strings(media["genres"]) + (media["tags"] as? [[String: Any]] ?? []).compactMap { tag in
            guard (JSONField.int(tag["rank"]) ?? 0) >= 80, (tag["isMediaSpoiler"] as? Bool) != true else { return nil }
            return JSONField.string(tag["name"])
        }.prefix(4))
        var links: [MetadataLink] = []
        if let mal = JSONField.int(media["idMal"]), let url = URL(string: "https://myanimelist.net/manga/\(mal)") {
            links.append(MetadataLink(title: "MyAnimeList", url: url))
        }
        let cover = media["coverImage"] as? [String: Any]
        let details = MetadataDetails(
            candidate: candidate,
            title: volume.map { String(localized: "\(candidate.title), том \(ComicQuery.format($0))") } ?? candidate.title,
            authors: candidate.authors, year: candidate.year, annotation: JSONField.plainText(media["description"] as? String),
            tags: tags, coverURL: JSONField.url(cover?["large"]) ?? candidate.coverURL, isbn: nil, isbns: [],
            series: SeriesRef(source: .aniList, id: candidate.remoteID, name: candidate.title), seriesIndex: volume,
            publisher: nil, credits: credits, ageRating: (media["isAdult"] as? Bool) == true ? "Adults Only 18+" : nil,
            links: links, issueNumber: volume.map(ComicQuery.format)
        )
        return (details, JSONField.int(media["volumes"]))
    }
}
