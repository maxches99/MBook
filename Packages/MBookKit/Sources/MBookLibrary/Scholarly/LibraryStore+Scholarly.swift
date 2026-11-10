import Foundation
import MBookDomain
import MBookFormats

/// Научные сведения книги и её список литературы на диске (ADR-118).
extension LibraryStore {
    /// DOI или arXiv из самого файла — при импорте: EPUB — из `dc:identifier`, PDF — из
    /// сведений документа, XMP и первых страниц. Правкой это не считается (без отметки
    /// времени): другое устройство найдёт то же в том же файле.
    static func detectedScholarly(_ document: any BookDocument) -> ScholarlyMetadata? {
        var id: ScholarlyID?
        if let doi = document.metadata.doi { id = ScholarlyID.parse(doi) }
        if id == nil, let pdf = document as? PDFBookDocument { id = pdf.scholarlyIdentifier(isReferencesHeading: BibliographyParser.isHeading) }
        switch id {
        case .doi(let doi)?: return ScholarlyMetadata(doi: doi)
        case .arxiv(let arxiv)?: return ScholarlyMetadata(kind: .preprint, arxiv: arxiv.string, url: arxiv.absURL)
        case nil: return nil
        }
    }

    /// Сведения от Crossref или arXiv — книге, только что добавленной по идентификатору:
    /// название и авторы — оттуда (в PDF статьи их часто нет), аннотация, язык, год,
    /// издательство, научные сведения.
    @discardableResult
    public func applyScholarlyWork(_ work: ScholarlyWork, bookID: UUID, replacingTitle: Bool = true, at date: Date = Date()) async -> BookRecord? {
        await load()
        guard let index = records.firstIndex(where: { $0.id == bookID }) else { return nil }
        var record = records[index]
        if replacingTitle || record.title.isEmpty {
            if !work.title.isEmpty { record.title = work.title }
            if !work.authors.isEmpty { record.authors = work.authorLine }
        }
        if let abstract = work.abstract, record.annotation?.isEmpty ?? true { record.annotation = abstract }
        if let language = work.language, record.language == nil { record.language = language }
        record.year = work.year ?? record.year
        record.publisher = work.publisher ?? record.publisher
        record.isbn = work.isbn ?? record.isbn
        if !work.subjects.isEmpty, record.tags?.isEmpty ?? true { record.tags = Array(work.subjects.prefix(6)) }
        record.scholarly = ScholarlyMerge.merged(record.scholarly, work.metadata)
        record.scholarlyUpdatedAt = date
        records[index] = record
        try? save()
        reconcileWishlist()
        notifyChanged(bookID)
        return record
    }

    /// Правка с другого устройства (там она свежее). Название и авторы — только если здесь
    /// научных сведений ещё не было: книга пришла файлом, сведения импорта остались там.
    public func applySyncedScholarly(bookID: UUID, _ synced: SyncedScholarly) async {
        await load()
        guard let index = records.firstIndex(where: { $0.id == bookID }) else { return }
        if records[index].scholarlyUpdatedAt == nil {
            if let title = synced.title, !title.isEmpty { records[index].title = title }
            if let authors = synced.authors, !authors.isEmpty { records[index].authors = authors }
        }
        records[index].scholarly = synced.metadata
        records[index].year = synced.year
        records[index].publisher = synced.publisher
        records[index].scholarlyUpdatedAt = synced.updatedAt
        try? save()
    }

    // MARK: - Список литературы

    struct BibliographyFile: Codable {
        /// Ключ вёрстки книги (`layoutKey`): другой текст — искать заново.
        var key: String
        /// nil — искали, списка нет.
        var bibliography: Bibliography?
    }

    func bibliographyURL(_ bookID: UUID) -> URL {
        bookDirectory(bookID).appendingPathComponent("references.json")
    }

    /// Найденный раньше список литературы: `.some(nil)` — искали и не нашли, `nil` — не искали
    /// (или текст книги с тех пор другой).
    public func cachedBibliography(for bookID: UUID, key: String) -> Bibliography?? {
        guard let file = readJSON(BibliographyFile.self, from: bibliographyURL(bookID)), file.key == key,
              file.bibliography?.version ?? Bibliography.formatVersion == Bibliography.formatVersion else { return nil }
        return .some(file.bibliography)
    }

    public func saveBibliography(_ bibliography: Bibliography?, for bookID: UUID, key: String) {
        try? FileManager.default.createDirectory(at: bookDirectory(bookID), withIntermediateDirectories: true)
        try? writeJSON(BibliographyFile(key: key, bibliography: bibliography), to: bibliographyURL(bookID))
    }
}

/// Слияние научных сведений: новое поверх старого, пустое не затирает заполненное.
public enum ScholarlyMerge {
    public static func merged(_ old: ScholarlyMetadata?, _ new: ScholarlyMetadata) -> ScholarlyMetadata? {
        var result = old ?? ScholarlyMetadata()
        if new.type != nil { result.type = new.type }
        result.doi = new.doi ?? result.doi
        result.arxiv = new.arxiv ?? result.arxiv
        result.container = new.container ?? result.container
        result.volume = new.volume ?? result.volume
        result.issue = new.issue ?? result.issue
        result.pages = new.pages ?? result.pages
        result.place = new.place ?? result.place
        result.editors = new.editors ?? result.editors
        result.people = new.people ?? result.people
        result.url = new.url ?? result.url
        result.issn = new.issn ?? result.issn
        return result.cleaned
    }
}
