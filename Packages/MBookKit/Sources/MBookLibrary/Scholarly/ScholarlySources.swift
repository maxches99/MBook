import Foundation
import MBookDomain
import MBookXML

/// Работа, как её описал источник (Crossref или arXiv): чем заполнить запись книги.
public struct ScholarlyWork: Sendable, Equatable {
    public var title: String
    public var authors: [PersonName]
    public var abstract: String?
    public var language: String?
    public var year: Int?
    public var publisher: String?
    public var isbn: String?
    public var metadata: ScholarlyMetadata
    /// PDF, который можно скачать без подписки: у arXiv — всегда.
    public var pdfURL: URL?
    /// Препринт той же работы на arXiv (Crossref: `relation.has-preprint`) — открытая версия,
    /// когда у журнала её нет.
    public var preprint: ArXivID?
    /// Рубрики arXiv («hep-th», «cs.LG») — в теги.
    public var subjects: [String]

    public init(title: String, authors: [PersonName] = [], abstract: String? = nil, language: String? = nil, year: Int? = nil,
                publisher: String? = nil, isbn: String? = nil, metadata: ScholarlyMetadata = ScholarlyMetadata(),
                pdfURL: URL? = nil, preprint: ArXivID? = nil, subjects: [String] = []) {
        self.title = title
        self.authors = authors
        self.abstract = abstract
        self.language = language
        self.year = year
        self.publisher = publisher
        self.isbn = isbn
        self.metadata = metadata
        self.pdfURL = pdfURL
        self.preprint = preprint
        self.subjects = subjects
    }

    public var authorLine: [String] { authors.map(\.display) }
}

public enum ScholarlySourceError: LocalizedError, Equatable, Sendable {
    case notFound
    case malformed
    case http(Int)
    case notPDF
    /// HTML-версии у статьи нет или LaTeXML её не осилил (ADR-123) — берётся PDF.
    case noHTML

    public var errorDescription: String? {
        switch self {
        case .notFound: String(localized: "Такой работы нет: источник не знает этот идентификатор.")
        case .malformed: String(localized: "Источник ответил чем-то непонятным.")
        case .http(let code): String(localized: "Сервер ответил ошибкой \(code).")
        case .notPDF: String(localized: "По ссылке открытой версии не PDF, а страница сайта.")
        case .noHTML: String(localized: "У статьи нет HTML-версии на arXiv.")
        }
    }
}

// MARK: - Crossref

/// Crossref REST API: `api.crossref.org/works/{doi}` — метаданные по DOI, без ключа.
public enum Crossref {
    public static func url(doi: String) -> URL {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~/():"))
        let path = doi.addingPercentEncoding(withAllowedCharacters: allowed) ?? doi
        return URL(string: "https://api.crossref.org/works/" + path)!
    }

    /// Тип Crossref → тип работы.
    static func kind(_ type: String?) -> ScholarlyMetadata.Kind {
        switch type ?? "" {
        case "journal-article", "journal-issue", "journal": .article
        case "book", "monograph", "edited-book", "reference-book", "book-set", "book-series": .book
        case "book-chapter", "book-section", "book-part", "reference-entry": .chapter
        case "posted-content": .preprint
        case "proceedings-article", "proceedings": .proceedings
        case "dissertation": .thesis
        case "report", "report-series", "standard": .report
        default: .other
        }
    }

    public static func parse(_ data: Data) throws -> ScholarlyWork {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            // На неизвестный DOI Crossref отвечает 404 строкой «Resource not found.».
            if String(decoding: data.prefix(64), as: UTF8.self).lowercased().contains("not found") { throw ScholarlySourceError.notFound }
            throw ScholarlySourceError.malformed
        }
        guard let message = root["message"] as? [String: Any] else { throw ScholarlySourceError.malformed }
        func first(_ key: String) -> String? {
            (message[key] as? [String])?.first.map(clean).flatMap { $0.isEmpty ? nil : $0 }
        }
        func string(_ key: String) -> String? {
            (message[key] as? String).map(clean).flatMap { $0.isEmpty ? nil : $0 }
        }
        var title = first("title") ?? ""
        if let subtitle = first("subtitle"), !title.isEmpty, !title.contains(subtitle) {
            title += (title.hasSuffix("?") || title.hasSuffix("!") || title.hasSuffix(".") ? " " : ": ") + subtitle
        }
        let kind = kind(message["type"] as? String)
        let authors = people(message["author"])
        let editors = people(message["editor"])
        var metadata = ScholarlyMetadata(
            kind: kind,
            doi: string("DOI"),
            container: first("container-title"),
            volume: string("volume"),
            issue: string("issue"),
            pages: (string("page") ?? string("article-number")).map { $0.replacingOccurrences(of: "-", with: "–") },
            place: string("publisher-location"),
            editors: editors.isEmpty ? nil : editors.map(\.display),
            people: authors.isEmpty ? nil : authors,
            issn: first("ISSN")
        )
        if kind == .book { metadata.container = nil }
        // Препринт на arXiv: relation.has-preprint с id-type arxiv или DOI 10.48550.
        var preprint: ArXivID?
        if let relation = message["relation"] as? [String: Any], let items = relation["has-preprint"] as? [[String: Any]] {
            for item in items {
                guard let id = item["id"] as? String else { continue }
                if let parsed = ScholarlyID.parse(id), case .arxiv(let arxiv) = parsed { preprint = arxiv; break }
            }
        }
        if kind == .preprint, let doi = metadata.doi, case .arxiv(let arxiv)? = ScholarlyID.parse(doi) {
            metadata.arxiv = arxiv.string
        }
        return ScholarlyWork(
            title: title,
            authors: authors,
            abstract: (message["abstract"] as? String).map(stripJATS).flatMap { $0.isEmpty ? nil : $0 },
            language: string("language"),
            year: year(message),
            publisher: string("publisher"),
            isbn: first("ISBN").flatMap(BookMatching.normalizedISBN),
            metadata: metadata,
            preprint: preprint,
            subjects: (message["subject"] as? [String]) ?? []
        )
    }

    /// Год: печатный выпуск, иначе онлайн, иначе `issued`.
    static func year(_ message: [String: Any]) -> Int? {
        for key in ["published-print", "published-online", "issued", "published", "created"] {
            if let date = message[key] as? [String: Any], let parts = date["date-parts"] as? [[Any]],
               let year = parts.first?.first.flatMap({ ($0 as? Int) ?? ($0 as? NSNumber)?.intValue }) {
                return year
            }
        }
        return nil
    }

    static func people(_ value: Any?) -> [PersonName] {
        ((value as? [[String: Any]]) ?? []).compactMap { person in
            if let family = (person["family"] as? String).map(clean), !family.isEmpty {
                return PersonName(family: family, given: (person["given"] as? String).map(clean))
            }
            if let name = (person["name"] as? String).map(clean), !name.isEmpty { return PersonName(family: name, literal: true) }
            return nil
        }
    }

    /// Аннотация Crossref — JATS: `<jats:p>`, `<jats:italic>`. Теги прочь, абзацы — переводом строки.
    static func stripJATS(_ text: String) -> String {
        var value = text
        for closing in ["</jats:p>", "</p>", "</jats:title>", "</jats:sec>"] { value = value.replacingOccurrences(of: closing, with: "\n") }
        value = value.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
        value = Entities.decode(value)
        let lines = value.components(separatedBy: "\n").map(clean).filter { !$0.isEmpty }
        // «Abstract» первой строкой — заголовок, не текст.
        let body = lines.first.map { ["abstract", "аннотация", "summary"].contains($0.lowercased()) } == true ? Array(lines.dropFirst()) : lines
        return body.joined(separator: "\n")
    }

    static func clean(_ text: String) -> String {
        Entities.decode(text.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression))
            .components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
    }
}

// MARK: - arXiv

/// arXiv API: `export.arxiv.org/api/query?id_list=…` — Atom с записью препринта.
public enum ArXivAPI {
    public static let host = "export.arxiv.org"

    public static func url(_ id: ArXivID) -> URL {
        var components = URLComponents(string: "https://export.arxiv.org/api/query")!
        components.queryItems = [URLQueryItem(name: "id_list", value: id.string), URLQueryItem(name: "max_results", value: "1")]
        return components.url!
    }

    /// Сразу несколько работ — одним запросом (проверка версий, ADR-123): номера без версии,
    /// ответ — последние версии.
    public static func url(ids: [ArXivID]) -> URL {
        var components = URLComponents(string: "https://\(host)/api/query")!
        components.queryItems = [
            URLQueryItem(name: "id_list", value: ids.map(\.id).joined(separator: ",")),
            URLQueryItem(name: "max_results", value: String(ids.count)),
        ]
        return components.url!
    }

    /// Поиск (ADR-123): `search_query` из запроса, страница `start`.
    public static func searchURL(_ query: ArXivQuery, start: Int = 0, count: Int = 25) -> URL? {
        guard let expression = query.expression else { return nil }
        var components = URLComponents(string: "https://\(host)/api/query")!
        components.queryItems = [
            URLQueryItem(name: "search_query", value: expression),
            URLQueryItem(name: "start", value: String(start)),
            URLQueryItem(name: "max_results", value: String(count)),
            URLQueryItem(name: "sortBy", value: query.sort.rawValue),
            URLQueryItem(name: "sortOrder", value: "descending"),
        ]
        // `+` в выражении arXiv — пробел; плюс из текста запроса кодируется, чтобы им не стать.
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return components.url
    }

    /// Одна работа по номеру.
    public static func parse(_ data: Data, requested: ArXivID? = nil) throws -> ScholarlyWork {
        let feed = try self.feed(data)
        // Неизвестный номер — пустая лента или запись «Error» с id …/api/errors.
        guard let entry = feed.children(named: "entry").first, let work = work(from: entry, requested: requested) else {
            throw ScholarlySourceError.notFound
        }
        return work
    }

    /// Все работы ответа — поиска или запроса по нескольким номерам. Записи-ошибки пропускаются.
    public static func works(_ data: Data) throws -> (works: [ScholarlyWork], total: Int?) {
        let feed = try self.feed(data)
        let works = feed.children(named: "entry").compactMap { work(from: $0, requested: nil) }
        let total = feed.firstChild(named: "totalresults").flatMap { Int($0.text.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return (works, total)
    }

    static func feed(_ data: Data) throws -> MarkupElement {
        let document = XMLReader.parse(String(decoding: data, as: UTF8.self))
        guard let feed = document.firstDescendant(named: "feed") else { throw ScholarlySourceError.malformed }
        return feed
    }

    static func work(from entry: MarkupElement, requested: ArXivID?) -> ScholarlyWork? {
        guard let idText = entry.firstChild(named: "id")?.text.trimmingCharacters(in: .whitespacesAndNewlines),
              !idText.contains("/api/errors") else { return nil }
        let title = Crossref.clean(entry.firstChild(named: "title")?.text ?? "")
        guard !title.isEmpty, title.lowercased() != "error" else { return nil }
        let parsedID = ScholarlyID.parse(idText).flatMap { id -> ArXivID? in
            if case .arxiv(let arxiv) = id { return arxiv }
            return nil
        } ?? requested
        let authors = entry.children(named: "author").compactMap { author -> PersonName? in
            let name = Crossref.clean(author.firstChild(named: "name")?.text ?? "")
            return name.isEmpty ? nil : PersonName.parse(name)
        }
        let published = entry.firstChild(named: "published")?.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let year = published.flatMap { Int($0.prefix(4)) } ?? parsedID?.year
        let doi = entry.firstChild(named: "doi").map { Crossref.clean($0.text) }.flatMap { $0.isEmpty ? nil : $0 }
        let journal = entry.firstChild(named: "journal_ref").map { Crossref.clean($0.text) }.flatMap { $0.isEmpty ? nil : $0 }
        let pdf = entry.children(named: "link").first { $0["title"] == "pdf" || $0["type"] == "application/pdf" }?["href"]
            .flatMap(URL.init(string:))
            .map { url -> URL in
                // Атом отдаёт http — качаем по https.
                guard url.scheme == "http", var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
                components.scheme = "https"
                return components.url ?? url
            }
        let categories = entry.children(named: "category").compactMap { $0["term"] }
        let primary = entry.firstChild(named: "primary_category")?["term"]
        var subjects = primary.map { [$0] } ?? []
        for category in categories where !subjects.contains(category) { subjects.append(category) }
        var metadata = ScholarlyMetadata(kind: .preprint, doi: doi, arxiv: parsedID?.string, people: authors.isEmpty ? nil : authors,
                                         url: parsedID?.absURL)
        // Опубликовано в журнале: «Phys. Rev. D 76, 013009 (2007)» — тип статьи, журнал строкой.
        if let journal {
            metadata.kind = .article
            metadata.container = journal
        }
        return ScholarlyWork(
            title: title, authors: authors,
            abstract: entry.firstChild(named: "summary").map { Crossref.clean($0.text) }.flatMap { $0.isEmpty ? nil : $0 },
            language: "en", year: year, publisher: journal == nil ? "arXiv" : nil, metadata: metadata,
            pdfURL: pdf ?? parsedID?.pdfURL, subjects: subjects
        )
    }
}

/// Запрос к поиску arXiv (ADR-123): слова, рубрика, автор. Пустой — запроса нет.
public struct ArXivQuery: Codable, Hashable, Sendable {
    public enum Sort: String, Codable, CaseIterable, Sendable {
        case relevance
        case submittedDate
        case lastUpdatedDate
    }

    /// Слова — во всех полях; «фраза в кавычках» — целиком.
    public var text: String
    /// Рубрика: `cs.LG`, `math.AG`, `hep-th`; архив целиком — `cs.*` или `math`.
    public var category: String?
    /// Фамилия автора.
    public var author: String?
    public var sort: Sort

    public init(text: String = "", category: String? = nil, author: String? = nil, sort: Sort = .relevance) {
        self.text = text
        self.category = category
        self.author = author
        self.sort = sort
    }

    /// Выражение `search_query`: `all:слово AND cat:cs.LG AND au:фамилия`.
    public var expression: String? {
        var terms: [String] = []
        for token in Self.tokens(text) {
            terms.append(token.contains(" ") ? "all:\"\(token)\"" : "all:\(token)")
        }
        if let category = category?.trimmingCharacters(in: .whitespaces), !category.isEmpty {
            // Архив без рубрики (`math`, `cs`) — все его рубрики.
            let value = category.contains(".") || category.contains("-") || category.hasSuffix("*") ? category : category + ".*"
            terms.append("cat:\(value)")
        }
        if let author = author?.trimmingCharacters(in: .whitespaces), !author.isEmpty {
            let name = author.replacingOccurrences(of: "\"", with: "")
            terms.append(name.contains(" ") ? "au:\"\(name)\"" : "au:\(name)")
        }
        return terms.isEmpty ? nil : terms.joined(separator: " AND ")
    }

    /// Слова и фразы в кавычках; служебные знаки выражения arXiv — вон.
    static func tokens(_ text: String) -> [String] {
        var tokens: [String] = []
        let parts = text.replacingOccurrences(of: "«", with: "\"").replacingOccurrences(of: "»", with: "\"").split(separator: "\"", omittingEmptySubsequences: false)
        for (index, part) in parts.enumerated() {
            let cleaned = part.components(separatedBy: CharacterSet(charactersIn: "():")).joined(separator: " ")
            if index % 2 == 1 {
                let phrase = cleaned.split(whereSeparator: \.isWhitespace).joined(separator: " ")
                if !phrase.isEmpty { tokens.append(phrase) }
            } else {
                tokens += cleaned.split(whereSeparator: \.isWhitespace).map(String.init)
                    .filter { !["and", "or", "andnot"].contains($0.lowercased()) }
            }
        }
        return tokens
    }

    /// Подпись подписки: «arXiv: cs.LG — mixture experts».
    public var title: String {
        let parts = [category, author, text.isEmpty ? nil : text].compactMap { $0?.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return "arXiv: " + parts.joined(separator: " — ")
    }
}

// MARK: - Unpaywall

/// Unpaywall: открытая версия статьи по DOI. Запрос обязан содержать e-mail — его даёт
/// читатель в настройках; без него Unpaywall не зовём.
public enum Unpaywall {
    public struct OpenAccess: Sendable, Equatable {
        /// Прямая ссылка на PDF, если она есть.
        public var pdfURL: URL?
        /// Страница с открытой версией (репозиторий, сайт журнала).
        public var landingURL: URL?
        /// «publishedVersion», «acceptedVersion», «submittedVersion».
        public var version: String?
        public var license: String?
        public var hostType: String?
    }

    public static func url(doi: String, email: String) -> URL? {
        let address = email.trimmingCharacters(in: .whitespaces)
        guard ScholarlySettings.isPlausibleEmail(address) else { return nil }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~/():"))
        let path = doi.addingPercentEncoding(withAllowedCharacters: allowed) ?? doi
        var components = URLComponents(string: "https://api.unpaywall.org/v2/" + path)
        components?.queryItems = [URLQueryItem(name: "email", value: address)]
        return components?.url
    }

    /// nil — открытой версии нет.
    public static func parse(_ data: Data) throws -> OpenAccess? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw ScholarlySourceError.malformed }
        if root["HTTP_status_code"] as? Int == 404 || (root["error"] as? Bool) == true { throw ScholarlySourceError.notFound }
        guard root["is_oa"] as? Bool == true else { return nil }
        // Лучшее место — то, что выбрал Unpaywall; если в нём нет PDF, ищем PDF среди остальных.
        var locations = [root["best_oa_location"] as? [String: Any]].compactMap { $0 }
        locations += (root["oa_locations"] as? [[String: Any]]) ?? []
        func url(_ value: Any?) -> URL? { (value as? String).flatMap(URL.init(string:)) }
        guard let best = locations.first else { return nil }
        let withPDF = locations.first { url($0["url_for_pdf"]) != nil }
        let chosen = withPDF ?? best
        return OpenAccess(
            pdfURL: url(chosen["url_for_pdf"]),
            landingURL: url(chosen["url_for_landing_page"]) ?? url(chosen["url"]),
            version: chosen["version"] as? String,
            license: chosen["license"] as? String,
            hostType: chosen["host_type"] as? String
        )
    }
}
