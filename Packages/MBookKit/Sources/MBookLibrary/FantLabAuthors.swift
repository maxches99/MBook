import Foundation

/// Автор на FantLab — строка выдачи `search-autors` (ADR-116).
public struct FantLabAuthor: Sendable, Hashable, Codable {
    public var id: String
    /// Имя по-русски («Фрэнк Герберт»).
    public var name: String
    /// Имя в оригинале («Frank Herbert»), если оно другое.
    public var originalName: String?
    /// Сколько оценок у его книг: из тёзок берём самого читаемого.
    public var popularity: Int

    public init(id: String, name: String, originalName: String? = nil, popularity: Int = 0) {
        self.id = id
        self.name = name
        self.originalName = originalName
        self.popularity = popularity
    }

    public var link: URL { URL(string: "\(FantLab.site)/autor\(id)")! }
}

/// Библиография автора на FantLab (ADR-116): книги — романы, повести, сборники — и
/// циклы с составом по порядку (те же правила, что у `FantLab.parseCycle`).
public struct AuthorBibliography: Sendable, Hashable {
    public struct Work: Sendable, Hashable, Identifiable {
        /// Номер произведения FantLab.
        public var id: String
        public var title: String
        public var authors: [String]
        public var year: Int?
        /// Вид по FantLab: `novel`, `story` (повесть), `collection`, `documental`.
        public var kind: String
        /// Издано: не в планах, не «пишется».
        public var isPublished: Bool

        public init(id: String, title: String, authors: [String], year: Int?, kind: String, isPublished: Bool) {
            self.id = id
            self.title = title
            self.authors = authors
            self.year = year
            self.kind = kind
            self.isPublished = isPublished
        }

        public var link: URL { FantLab.pageURL(id) }
    }

    public var author: FantLabAuthor
    public var works: [Work]
    public var cycles: [SeriesListing]

    public init(author: FantLabAuthor, works: [Work], cycles: [SeriesListing]) {
        self.author = author
        self.works = works
        self.cycles = cycles
    }
}

extension FantLab {
    /// Что считается книгой автора: роман, повесть, сборник, документальная книга.
    /// Рассказы, статьи, стихи и интервью отдельной книгой обычно не выходят.
    public static let bookKinds: Set<String> = ["novel", "story", "collection", "documental"]

    /// Блоки циклов, которые смотрим: свои циклы и романы-эпопеи. Межавторские
    /// проекты — нет: следующую книгу там пишет кто угодно.
    static let authorCycleBlocks: Set<String> = ["cycle", "epic"]

    public static func authorSearchURL(_ name: String) -> URL {
        var components = URLComponents(string: "\(api)/search-autors")!
        components.queryItems = [URLQueryItem(name: "q", value: name), URLQueryItem(name: "page", value: "1")]
        return components.url!
    }

    /// Автор с библиографией по блокам. Ответ большой (у плодовитого автора — сотни
    /// килобайт без сжатия), поэтому он кэшируется, а проверка новинок ходит за ним
    /// не чаще раза в неделю.
    public static func authorURL(_ id: String) -> URL {
        URL(string: "\(api)/autor/\(id)?biblio_blocks=1")!
    }

    /// Выдача `search-autors`.
    public static func parseAuthorSearch(_ data: Data) throws -> [FantLabAuthor] {
        let root = try JSONField.object(data)
        guard let matches = root["matches"] as? [[String: Any]] else { throw MetadataError.badResponse }
        return matches.compactMap { match in
            guard let id = JSONField.int(match["autor_id"]), id > 0,
                  let name = JSONField.string(match["rusname"]) ?? JSONField.string(match["name"]) else { return nil }
            let original = JSONField.string(match["name"]).flatMap { $0 == name ? nil : $0 }
            return FantLabAuthor(id: String(id), name: name, originalName: original, popularity: JSONField.int(match["markcount"]) ?? 0)
        }
    }

    /// Автор из выдачи, который и есть автор с полки: имя по-русски или в оригинале
    /// совпадает (`AuthorName.same`); из нескольких тёзок — самый читаемый.
    public static func pickAuthor(_ name: String, among candidates: [FantLabAuthor]) -> FantLabAuthor? {
        let wanted = AuthorName(name)
        return candidates
            .filter { candidate in
                [candidate.name, candidate.originalName].compactMap { $0 }.contains { AuthorName.same(wanted, AuthorName($0)) }
            }
            .max { $0.popularity < $1.popularity }
    }

    /// Автор с библиографией: `/autor/<id>?biblio_blocks=1`. Книги — из всех блоков
    /// (в том числе «Планы автора» и «Неопубликованное» — с пометкой «не издано»), без
    /// повторов; циклы — из блоков циклов и эпопей, вместе с подциклами.
    public static func parseAuthor(_ data: Data) throws -> AuthorBibliography {
        let root = try JSONField.object(data)
        guard let id = JSONField.int(root["autor_id"]) ?? JSONField.int(root["id"]),
              let name = JSONField.string(root["name"]) else { throw MetadataError.badResponse }
        let author = FantLabAuthor(id: String(id), name: name, originalName: JSONField.string(root["name_orig"]))

        var works: [AuthorBibliography.Work] = []
        var known: [String: Int] = [:]
        func add(_ item: [String: Any]) {
            guard let workID = JSONField.int(item["work_id"]),
                  let kind = JSONField.string(item["work_type_name"]), bookKinds.contains(kind),
                  let title = JSONField.string(item["work_name"]) ?? JSONField.string(item["work_name_orig"]) else { return }
            let authors = (item["authors"] as? [[String: Any]] ?? []).compactMap { JSONField.string($0["name"]) }
            let work = AuthorBibliography.Work(
                id: String(workID), title: title, authors: authors.isEmpty ? [name] : authors,
                year: JSONField.int(item["work_year"]).flatMap { $0 > 0 ? $0 : nil }, kind: kind,
                isPublished: JSONField.int(item["work_published"]) != 0 && JSONField.int(item["work_preparing"]) != 1
            )
            if let index = known[work.id] {
                // Один роман бывает и в «Романах», и в «Планах»: изданным считаем, если так сказано хоть где-то.
                works[index].isPublished = works[index].isPublished || work.isPublished
                works[index].year = works[index].year ?? work.year
            } else {
                known[work.id] = works.count
                works.append(work)
            }
        }

        var cycles: [SeriesListing] = []
        for block in blocks(root["cycles_blocks"]) {
            let isCycleBlock = authorCycleBlocks.contains(JSONField.string(block["name"]) ?? "")
            for cycle in block["list"] as? [[String: Any]] ?? [] {
                let children = cycle["children"] as? [[String: Any]] ?? []
                for child in children { add(child) }
                guard isCycleBlock, let cycleID = JSONField.int(cycle["work_id"]),
                      let cycleName = JSONField.string(cycle["work_name"]) else { continue }
                let cycleAuthors = (cycle["authors"] as? [[String: Any]] ?? []).compactMap { JSONField.string($0["name"]) }
                cycles.append(cycleListing(id: cycleID, name: cycleName, authors: cycleAuthors.isEmpty ? [name] : cycleAuthors,
                                           children: children))
                // Подцикл («Школа Инквизиции» внутри «Дозоров») — свой цикл из следующих за ним глубже.
                for (index, child) in children.enumerated() where cycleTypeIDs.contains(JSONField.int(child["work_type_id"]) ?? 0) {
                    guard let subID = JSONField.int(child["work_id"]), let subName = JSONField.string(child["work_name"]),
                          let depth = JSONField.int(child["deep"]) else { continue }
                    let inner = children[(index + 1)...].prefix { (JSONField.int($0["deep"]) ?? 0) > depth }
                    let listing = cycleListing(id: subID, name: subName, authors: cycleAuthors.isEmpty ? [name] : cycleAuthors,
                                               children: Array(inner), depth: depth)
                    if !listing.entries.isEmpty { cycles.append(listing) }
                }
            }
        }
        for block in blocks(root["works_blocks"]) {
            for item in block["list"] as? [[String: Any]] ?? [] { add(item) }
        }
        return AuthorBibliography(author: author, works: works, cycles: cycles)
    }

    /// Блоки библиографии — словарь «номер → блок»; по возрастанию номера, как на сайте.
    static func blocks(_ value: Any?) -> [[String: Any]] {
        guard let dictionary = value as? [String: Any] else { return [] }
        return dictionary.sorted { (Int($0.key) ?? 0) < (Int($1.key) ?? 0) }.compactMap { $0.value as? [String: Any] }
    }
}
