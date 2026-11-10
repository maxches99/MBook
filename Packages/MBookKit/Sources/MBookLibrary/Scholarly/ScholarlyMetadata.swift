import Foundation
import MBookDomain

/// Научные сведения о книге или статье (ADR-118): тип работы, DOI, номер arXiv, журнал или
/// сборник, том, выпуск, страницы, город. Год и издательство — общие поля записи
/// (`BookRecord.year`, `.publisher`): они есть и у обычных книг. Все поля необязательные,
/// тип — строкой: запись с типом из будущей версии читается и старой.
public struct ScholarlyMetadata: Codable, Hashable, Sendable {
    /// Тип работы — как его понимают ГОСТ, APA, BibTeX и RIS.
    public enum Kind: String, Codable, CaseIterable, Sendable, Identifiable {
        case article, book, chapter, preprint, proceedings, thesis, report, other

        public var id: String { rawValue }

        public var title: String {
            switch self {
            case .article: String(localized: "Статья")
            case .book: String(localized: "Книга")
            case .chapter: String(localized: "Глава в книге")
            case .preprint: String(localized: "Препринт")
            case .proceedings: String(localized: "Доклад конференции")
            case .thesis: String(localized: "Диссертация")
            case .report: String(localized: "Отчёт")
            case .other: String(localized: "Другое")
            }
        }
    }

    /// `Kind.rawValue`; неизвестное значение — `.other`.
    public var type: String?
    public var doi: String?
    /// Номер arXiv без «arXiv:» («2401.01234v2», «hep-th/9901001»).
    public var arxiv: String?
    /// Журнал, сборник, книга (у главы), материалы конференции.
    public var container: String?
    public var volume: String?
    public var issue: String?
    /// Страницы в журнале или сборнике: «10–20», «e1234».
    public var pages: String?
    /// Город издательства — для ГОСТ («М. : Наука, 2019»).
    public var place: String?
    /// Редакторы сборника — у главы.
    public var editors: [String]?
    /// Авторы с разобранными фамилией и именем — от Crossref и arXiv. По ним ссылка
    /// ставит инициалы правильно и у «Гарсиа Маркеса», и у «van der Waals». У записей,
    /// заполненных вручную, их нет: фамилия угадывается по строке автора.
    public var people: [PersonName]?
    /// Страница работы, если это не doi.org (у препринта — arxiv.org/abs).
    public var url: URL?
    public var issn: String?

    public init(
        kind: Kind? = nil, doi: String? = nil, arxiv: String? = nil, container: String? = nil, volume: String? = nil,
        issue: String? = nil, pages: String? = nil, place: String? = nil, editors: [String]? = nil,
        people: [PersonName]? = nil, url: URL? = nil, issn: String? = nil
    ) {
        type = kind?.rawValue
        self.doi = doi
        self.arxiv = arxiv
        self.container = container
        self.volume = volume
        self.issue = issue
        self.pages = pages
        self.place = place
        self.editors = editors
        self.people = people
        self.url = url
        self.issn = issn
    }

    public var kind: Kind? {
        get { type.map { Kind(rawValue: $0) ?? .other } }
        set { type = newValue?.rawValue }
    }

    public var arxivID: ArXivID? { arxiv.flatMap(ArXivID.parse) }

    /// Чем открыть работу: DOI, иначе arXiv.
    public var identifier: ScholarlyID? {
        if let doi, let id = ScholarlyID.parse(doi) { return id }
        return arxivID.map(ScholarlyID.arxiv)
    }

    /// Пустые строки — nil, пробелы по краям — прочь. Пусто совсем — nil целиком.
    public var cleaned: ScholarlyMetadata? {
        func clean(_ value: String?) -> String? {
            guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
            return value
        }
        var copy = self
        copy.type = clean(type)
        copy.doi = clean(doi).map { ScholarlyID.normalizedDOI($0) ?? ScholarlyID.parse($0)?.doi ?? $0 }
        copy.arxiv = clean(arxiv).map { ArXivID.parse($0)?.string ?? (ScholarlyID.parse($0).flatMap { id -> String? in
            if case .arxiv(let arxiv) = id { return arxiv.string }
            return nil
        } ?? $0) }
        copy.container = clean(container)
        copy.volume = clean(volume)
        copy.issue = clean(issue)
        copy.pages = clean(pages)
        copy.place = clean(place)
        copy.editors = editors?.compactMap(clean).nilIfEmpty
        copy.people = people?.filter { !$0.family.isEmpty }.nilIfEmpty
        copy.issn = clean(issn)
        return copy == ScholarlyMetadata() ? nil : copy
    }

    /// Первая и последняя страница из «10–20», «10-20», «S10–S20». Номер статьи («e1234») —
    /// только первая.
    public var pageRange: (first: String, last: String?)? {
        guard let pages = pages?.trimmingCharacters(in: .whitespaces), !pages.isEmpty else { return nil }
        let parts = pages.components(separatedBy: CharacterSet(charactersIn: "-–—")).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard let first = parts.first else { return nil }
        return (first, parts.count > 1 ? parts.last : nil)
    }
}

/// Имя автора по частям: фамилия и имя (как у Crossref: `family`, `given`). У организаций
/// («CMS Collaboration») — только `family`, и `literal` говорит, что делить нельзя.
public struct PersonName: Codable, Hashable, Sendable {
    public var family: String
    public var given: String?
    public var literal: Bool?

    public init(family: String, given: String? = nil, literal: Bool = false) {
        self.family = family
        self.given = given.flatMap { $0.isEmpty ? nil : $0 }
        self.literal = literal ? true : nil
    }

    /// Как показывать на полке: «Иван Иванов», «John A. Smith».
    public var display: String {
        guard literal != true, let given else { return family }
        return "\(given) \(family)"
    }

    /// Инициалы имени: «Иван Петрович» → «И. П.», «Jean-Paul» → «J.-P.», «J.R.R.» → «J. R. R.».
    public var initials: String {
        guard literal != true, let given else { return "" }
        let words = given.replacingOccurrences(of: ".", with: ". ").split(whereSeparator: { $0 == " " }).map(String.init)
        return words.compactMap { word -> String? in
            let hyphenated = word.split(separator: "-").compactMap { part in part.first.map { "\($0)." } }
            return hyphenated.isEmpty ? nil : hyphenated.joined(separator: "-")
        }
        .joined(separator: " ")
    }

    /// Имя из строки записи: «Иванов, Иван Петрович», «Иван Петрович Иванов», «Smith J. A.»,
    /// «J. R. R. Tolkien», «Иванов И. И.». Частицы фамилии (van, de, фон) остаются при ней.
    public static func parse(_ text: String) -> PersonName {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let comma = value.firstIndex(of: ",") {
            let family = value[..<comma].trimmingCharacters(in: .whitespaces)
            let given = value[value.index(after: comma)...].trimmingCharacters(in: .whitespaces)
            return PersonName(family: family, given: given)
        }
        let words = value.split(separator: " ").map(String.init)
        guard words.count > 1 else { return PersonName(family: value, literal: false) }
        // «Иванов И. И.», «Smith J.A.» — фамилия первой, за ней инициалы.
        let isInitial: (String) -> Bool = { word in
            let letters = word.filter(\.isLetter)
            return word.contains(".") && letters.count <= 3 || (letters.count == 1 && word.count <= 2)
        }
        if !isInitial(words[0]), words.dropFirst().allSatisfy(isInitial) {
            return PersonName(family: words[0], given: words.dropFirst().joined(separator: " "))
        }
        // Частицы: «Ludwig van Beethoven», «Johannes van der Waals».
        let particles: Set<String> = ["van", "von", "der", "den", "de", "del", "della", "di", "da", "du", "la", "le", "ten", "ter", "фон", "де", "ван"]
        var start = words.count - 1
        while start > 1, particles.contains(words[start - 1].lowercased()) { start -= 1 }
        return PersonName(family: words[start...].joined(separator: " "), given: words[..<start].joined(separator: " "))
    }
}

extension Array {
    var nilIfEmpty: [Element]? { isEmpty ? nil : self }
}

/// Синхронизация научных сведений (ADR-118): блок целиком, свежая правка побеждает. С ним
/// ходят год и издательство (поля записи) и — для только что пришедшей с другого устройства
/// книги — название с авторами: импорт статьи по DOI берёт их у Crossref, а файл PDF на
/// другом устройстве их часто не знает.
public struct SyncedScholarly: Codable, Hashable, Sendable {
    public var metadata: ScholarlyMetadata?
    public var year: Int?
    public var publisher: String?
    public var title: String?
    public var authors: [String]?
    public var updatedAt: Date

    public init(metadata: ScholarlyMetadata?, year: Int?, publisher: String?, title: String?, authors: [String]?, updatedAt: Date) {
        self.metadata = metadata
        self.year = year
        self.publisher = publisher
        self.title = title
        self.authors = authors
        self.updatedAt = updatedAt
    }

    public init?(_ record: BookRecord) {
        guard let updatedAt = record.scholarlyUpdatedAt else { return nil }
        // Название и авторы — только у научной записи: обычной книге их не навязываем.
        let scholarly = record.scholarly != nil
        self.init(metadata: record.scholarly, year: record.year, publisher: record.publisher,
                  title: scholarly ? record.title : nil, authors: scholarly ? record.authors : nil, updatedAt: updatedAt)
    }

    /// Самая свежая правка среди копий; своя — если не старше.
    public static func newest(local: SyncedScholarly?, remote: [SyncedScholarly]) -> SyncedScholarly? {
        let all = [local].compactMap { $0 } + remote
        return all.max { $0.updatedAt < $1.updatedAt }
    }
}
