import Foundation
import MBookDomain

/// Что нужно о работе, чтобы сослаться на неё (ADR-118): собирается из записи книги —
/// научных сведений, если они есть, и общих полей (название, авторы, год, издательство).
public struct CitationSource: Sendable, Equatable {
    public var kind: ScholarlyMetadata.Kind
    public var title: String
    public var authors: [PersonName]
    public var editors: [PersonName]
    public var container: String?
    public var publisher: String?
    public var place: String?
    public var year: Int?
    public var volume: String?
    public var issue: String?
    public var pages: String?
    public var doi: String?
    public var arxiv: ArXivID?
    public var url: URL?
    public var isbn: String?
    public var issn: String?
    /// Язык работы: от него зависят сокращения ГОСТ («Т.», «С.» или «Vol.», «P.»).
    public var language: String?
    public var abstract: String?

    public init(kind: ScholarlyMetadata.Kind = .book, title: String, authors: [PersonName] = [], editors: [PersonName] = [],
                container: String? = nil, publisher: String? = nil, place: String? = nil, year: Int? = nil,
                volume: String? = nil, issue: String? = nil, pages: String? = nil, doi: String? = nil, arxiv: ArXivID? = nil,
                url: URL? = nil, isbn: String? = nil, issn: String? = nil, language: String? = nil, abstract: String? = nil) {
        self.kind = kind
        self.title = title
        self.authors = authors
        self.editors = editors
        self.container = container
        self.publisher = publisher
        self.place = place
        self.year = year
        self.volume = volume
        self.issue = issue
        self.pages = pages
        self.doi = doi
        self.arxiv = arxiv
        self.url = url
        self.isbn = isbn
        self.issn = issn
        self.language = language
        self.abstract = abstract
    }

    public init(record: BookRecord) {
        let scholarly = record.scholarly
        // Разобранные имена — только если они про тех же авторов (их не правили вручную).
        let people: [PersonName]
        if let structured = scholarly?.people, structured.count == record.authors.count,
           zip(structured, record.authors).allSatisfy({ BibliographyParser.fold($1).contains(BibliographyParser.fold($0.family)) }) {
            people = structured
        } else {
            people = record.authors.map(PersonName.parse)
        }
        let arxiv = scholarly?.arxivID
        let kind = scholarly?.kind ?? (arxiv != nil ? .preprint : .book)
        self.init(
            kind: kind,
            title: record.title,
            authors: people,
            editors: (scholarly?.editors ?? []).map(PersonName.parse),
            container: scholarly?.container,
            publisher: record.publisher,
            place: scholarly?.place,
            year: record.year,
            volume: scholarly?.volume,
            issue: scholarly?.issue,
            pages: scholarly?.pages,
            doi: scholarly?.doi,
            arxiv: arxiv,
            url: scholarly?.url ?? (record.isArticle == true ? record.sourceURL : nil),
            isbn: record.isbn,
            issn: scholarly?.issn,
            language: record.language ?? (record.title.unicodeScalars.contains { (0x0400...0x04FF).contains($0.value) } ? "ru" : nil),
            abstract: record.annotation
        )
    }

    /// Русские сокращения ГОСТ — у кириллических работ.
    public var isCyrillic: Bool {
        if let language { return ["ru", "uk", "be", "bg", "sr", "kk"].contains(String(language.prefix(2)).lowercased()) }
        return title.unicodeScalars.contains { (0x0400...0x04FF).contains($0.value) }
    }

    /// Адрес работы: DOI, иначе arXiv, иначе своя ссылка.
    public var link: URL? {
        if let doi { return ScholarlyID.doiURL(doi) }
        return arxiv?.absURL ?? url
    }
}
