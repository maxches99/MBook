import Foundation

/// Карточка книги по ISBN или по корешку (ADR-119): Open Library и FantLab знают
/// издание — с числом страниц, издательством и обложкой именно этого издания.
public enum PaperCatalog {
    /// Что показать до «Добавить»: из записи каталога и, если есть, из издания.
    public struct Card: Hashable, Identifiable, Sendable {
        public var title: String
        public var authors: [String]
        public var isbn: String?
        public var year: Int?
        public var publisher: String?
        public var pageCount: Int?
        public var coverURL: URL?
        public var link: URL?
        public var series: String?
        public var seriesIndex: Double?
        public var annotation: String?
        public var tags: [String] = []
        public var language: String?
        public var source: MetadataSource?

        public init(title: String, authors: [String], isbn: String? = nil) {
            self.title = title
            self.authors = authors
            self.isbn = isbn
        }

        /// Из строки выдачи поиска: для корешков этого хватает.
        public init(candidate: MetadataCandidate, isbn: String? = nil) {
            self.init(title: candidate.title, authors: candidate.authors, isbn: isbn)
            year = candidate.year
            coverURL = candidate.coverURL
            link = candidate.link
            series = candidate.series
            seriesIndex = candidate.seriesIndex
            tags = candidate.tags
            source = candidate.source
            publisher = candidate.publisher
        }

        public var id: String { [source?.rawValue ?? "", link?.absoluteString ?? "", isbn ?? "", title].joined(separator: "|") }
        public var authorLine: String {
            authors.isEmpty ? String(localized: "Автор неизвестен") : authors.joined(separator: ", ")
        }
        public var matchKey: BookMatching.Key { BookMatching.Key(title: title, authors: authors, isbn: isbn) }
    }

    // MARK: Open Library: издание по ISBN

    /// Издание: `openlibrary.org/isbn/<ISBN>.json` (перенаправляет на `/books/OL…M.json`).
    public static func openLibraryEditionURL(_ isbn: String) -> URL {
        URL(string: "https://openlibrary.org/isbn/\(isbn).json")!
    }

    /// Что берём из издания Open Library: авторов там нет по именам — только ключи.
    public struct Edition: Hashable, Sendable {
        public var title: String?
        public var pageCount: Int?
        public var publisher: String?
        public var year: Int?
        public var coverID: Int?
        public var workKey: String?
        public var language: String?
        public var key: String?
    }

    public static func parseOpenLibraryEdition(_ data: Data) throws -> Edition {
        let root = try JSONField.object(data)
        guard JSONField.string(root["key"]) != nil || JSONField.string(root["title"]) != nil else { throw MetadataError.badResponse }
        var edition = Edition()
        edition.title = JSONField.string(root["title"])
        edition.pageCount = JSONField.int(root["number_of_pages"]) ?? pages(fromPagination: JSONField.string(root["pagination"]))
        edition.publisher = JSONField.strings(root["publishers"]).first
        edition.year = JSONField.string(root["publish_date"]).flatMap(year)
        edition.coverID = (root["covers"] as? [Any] ?? []).compactMap(JSONField.int).first { $0 > 0 }
        edition.workKey = (root["works"] as? [[String: Any]])?.first.flatMap { JSONField.string($0["key"]) }
        edition.language = (root["languages"] as? [[String: Any]])?.first.flatMap { JSONField.string($0["key"]) }.flatMap(languageCode)
        edition.key = JSONField.string(root["key"])
        return edition
    }

    /// «300p.», «xii, 310 p.» → 300 / 310: последнее число перед «p».
    static func pages(fromPagination text: String?) -> Int? {
        guard let text else { return nil }
        let numbers = text.matches(of: /(\d+)\s*(?:p|с|стр)/.ignoresCase()).compactMap { Int($0.1) }
        return numbers.last.flatMap { $0 > 0 ? $0 : nil }
    }

    /// Год из «Jul 26, 1974», «2012», «1974-07».
    static func year(_ text: String) -> Int? {
        guard let match = text.firstMatch(of: /(1[5-9]\d\d|20\d\d)/) else { return nil }
        return Int(match.1)
    }

    /// «/languages/rus» → «ru».
    static func languageCode(_ key: String) -> String? {
        let code = key.components(separatedBy: "/").last ?? key
        let map = ["eng": "en", "rus": "ru", "ukr": "uk", "bel": "be", "ger": "de", "fre": "fr", "spa": "es", "ita": "it",
                   "pol": "pl", "jpn": "ja", "chi": "zh", "por": "pt", "dut": "nl", "swe": "sv", "cze": "cs"]
        return map[code]
    }

    /// Карточка Open Library: строка поиска по ISBN (авторы, работа, серия) и издание
    /// (страницы, издательство, обложка именно этого издания).
    public static func card(openLibrary candidate: MetadataCandidate?, edition: Edition?, isbn: String) -> Card? {
        let title = candidate?.title ?? edition?.title
        guard let title else { return nil }
        var card = candidate.map { Card(candidate: $0, isbn: isbn) } ?? Card(title: title, authors: [], isbn: isbn)
        card.source = .openLibrary
        if let edition {
            card.pageCount = edition.pageCount
            card.publisher = edition.publisher ?? card.publisher
            card.year = edition.year ?? card.year
            card.language = edition.language
            if let cover = edition.coverID { card.coverURL = OpenLibrary.coverURL(cover, size: "M") }
            if candidate == nil, let key = edition.key { card.link = URL(string: "https://openlibrary.org\(key)") }
        }
        return card
    }

    // MARK: FantLab: издание по ISBN

    /// Поиск изданий: ISBN FantLab находит и с дефисами, и без.
    public static func fantLabEditionsURL(_ isbn: String) -> URL {
        var components = URLComponents(string: "\(FantLab.api)/search-editions")!
        components.queryItems = [URLQueryItem(name: "q", value: isbn)]
        return components.url!
    }

    public static func fantLabEditionURL(_ id: Int) -> URL {
        URL(string: "\(FantLab.api)/edition/\(id)")!
    }

    /// Номера изданий, у которых в списке ISBN есть искомый. Поиск полнотекстовый —
    /// без проверки он вернул бы и издания с похожими цифрами.
    public static func parseFantLabEditions(_ data: Data, isbn: String) throws -> [Int] {
        let root = try JSONField.object(data)
        guard let matches = root["matches"] as? [[String: Any]] else { throw MetadataError.badResponse }
        return matches.compactMap { match in
            guard let id = JSONField.int(match["edition_id"]), id > 0 else { return nil }
            let isbns = (JSONField.string(match["isbn"]) ?? "").components(separatedBy: ",").compactMap(ISBN.parse)
            return isbns.contains(isbn) ? id : nil
        }
    }

    /// Издание FantLab: название, авторы, издательство, год, страницы, обложка.
    public static func parseFantLabEdition(_ data: Data, isbn: String) throws -> Card {
        let root = try JSONField.object(data)
        guard let id = JSONField.int(root["edition_id"]), let title = JSONField.string(root["edition_name"]) else {
            throw MetadataError.badResponse
        }
        let creators = root["creators"] as? [String: Any]
        let authors = (creators?["authors"] as? [[String: Any]] ?? []).compactMap { JSONField.string($0["name"]) }
        let publishers = (creators?["publishers"] as? [[String: Any]] ?? []).compactMap { JSONField.string($0["name"]) }
        var card = Card(title: title, authors: authors, isbn: isbn)
        card.source = .fantLab
        card.publisher = publishers.isEmpty ? nil : publishers.joined(separator: ", ")
        card.year = JSONField.int(root["year"]).flatMap { $0 > 0 ? $0 : nil }
        card.pageCount = JSONField.int(root["pages"]).flatMap { $0 > 0 ? $0 : nil }
        card.coverURL = FantLab.imageURL(JSONField.string(root["image"]))
        card.language = JSONField.string(root["lang_code"])
        card.link = URL(string: "\(FantLab.site)/edition\(id)")
        return card
    }

    // MARK: Сеть

    /// Карточки по ISBN: русские издания (978-5) — сначала FantLab, остальные — Open
    /// Library; второй источник спрашивается, только если первый ничего не нашёл.
    /// Ошибка — только если не ответил ни один.
    public static func cards(isbn: String, lookup: MetadataLookup) async throws -> [Card] {
        let russian = isbn.hasPrefix("9785") || isbn.hasPrefix("9786")
        let order: [MetadataSource] = russian ? [.fantLab, .openLibrary] : [.openLibrary, .fantLab]
        var failure: (any Error)?
        for source in order {
            do {
                let found = source == .fantLab
                    ? try await fantLabCards(isbn: isbn, client: lookup.client)
                    : try await openLibraryCards(isbn: isbn, client: lookup.client)
                if !found.isEmpty { return found }
            } catch {
                failure = error
            }
        }
        if let failure { throw failure }
        return []
    }

    static func fantLabCards(isbn: String, client: MetadataClient) async throws -> [Card] {
        let ids = try parseFantLabEditions(await client.data(fantLabEditionsURL(isbn)), isbn: isbn)
        var cards: [Card] = []
        for id in ids.prefix(2) {
            if let card = try? parseFantLabEdition(await client.data(fantLabEditionURL(id)), isbn: isbn) { cards.append(card) }
        }
        return cards
    }

    static func openLibraryCards(isbn: String, client: MetadataClient) async throws -> [Card] {
        let candidates = try OpenLibrary.parseSearch(await client.data(OpenLibrary.isbnURL(isbn)))
        // Издания может не быть, а строка поиска есть — и наоборот: 404 издания — не ошибка.
        let edition = try? parseOpenLibraryEdition(await client.data(openLibraryEditionURL(isbn)))
        guard let card = card(openLibrary: candidates.first, edition: edition, isbn: isbn) else { return [] }
        return [card]
    }
}
