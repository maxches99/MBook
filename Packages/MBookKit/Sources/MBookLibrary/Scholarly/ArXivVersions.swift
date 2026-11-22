import Foundation
import MBookDomain

/// Новые версии препринтов на полке и их выход в журнале (ADR-123). Один запрос к arXiv API
/// на сорок статей (`id_list` без версий — в ответе последние), раз в неделю, в той же проверке
/// обновлений. Новая версия — обычное обновление книги: файл скачивается, «Обновить» переносит
/// место, цитаты и заметки (ADR-111). Вышла в журнале — журнал и DOI дописываются в сведения.
public struct ArXivVersionCheck: Sendable {
    public struct Finding: Sendable {
        public let bookID: UUID
        public let title: String
        public let known: ArXivID
        public let latest: ArXivID
        public let work: ScholarlyWork
        /// Номер версии вырос.
        public let isNewVersion: Bool
        /// Журнал или DOI, которых у книги ещё не было: «Phys. Rev. D 76, 013009 (2007)».
        public let publication: String?
    }

    /// Номеров в одном запросе: адрес остаётся коротким, ответ — в пределах сотни килобайт.
    public static let batchSize = 40
    /// Не чаще: arXiv выпускает новое раз в сутки, а версии статей меняются за месяцы.
    public static let interval: TimeInterval = 7 * 86400

    public let client: ScholarlyClient

    public init(client: ScholarlyClient = ScholarlyClient()) {
        self.client = client
    }

    /// Книги со статьёй arXiv: номер из сведений. Без номера версии — тоже: журнал дописать можно,
    /// а новизну версии без своей не понять.
    public static func candidates(_ books: [BookRecord]) -> [(record: BookRecord, id: ArXivID)] {
        books.compactMap { record in
            guard record.format == .pdf || record.format == .epub,
                  let value = record.scholarly?.arxiv, let id = ArXivID.parse(value) else { return nil }
            return (record, id)
        }
    }

    /// Что изменилось у работы с тех пор, как она легла на полку.
    public static func compare(_ record: BookRecord, known: ArXivID, work: ScholarlyWork) -> Finding? {
        guard let latest = work.metadata.arxiv.flatMap(ArXivID.parse), latest.id == known.id else { return nil }
        var isNew = false
        if let old = known.version, let new = latest.version { isNew = new > old }
        var publication: String?
        let journalDOI = work.metadata.doi.flatMap { ScholarlyID.parse($0) }.flatMap { id -> String? in
            if case .doi(let doi) = id { return doi }
            return nil  // DOI препринта (10.48550/arXiv.…) — не журнал.
        }
        let scholarly = record.scholarly
        if let container = work.metadata.container, scholarly?.container?.isEmpty ?? true {
            publication = container
        } else if let journalDOI, scholarly?.doi?.isEmpty ?? true {
            publication = "DOI \(journalDOI)"
        }
        guard isNew || publication != nil else { return nil }
        return Finding(bookID: record.id, title: record.title, known: known, latest: latest, work: work,
                       isNewVersion: isNew, publication: publication)
    }

    /// Проверить книги пачками. Нет сети или arXiv ответил ошибкой — nil: срок проверки не
    /// сдвигается, попробуем в следующий раз.
    public func check(_ candidates: [(record: BookRecord, id: ArXivID)]) async -> [Finding]? {
        var findings: [Finding] = []
        var index = 0
        while index < candidates.count {
            if Task.isCancelled { return nil }
            let batch = Array(candidates[index..<min(index + Self.batchSize, candidates.count)])
            index += batch.count
            var unique: [ArXivID] = []
            for item in batch where !unique.contains(where: { $0.id == item.id.id }) { unique.append(ArXivID(id: item.id.id)) }
            guard let works = try? await client.works(ids: unique) else { return nil }
            let byID = Dictionary(works.compactMap { work in work.metadata.arxiv.flatMap(ArXivID.parse).map { ($0.id, work) } },
                                  uniquingKeysWith: { first, _ in first })
            for item in batch {
                guard let work = byID[item.id.id], let finding = Self.compare(item.record, known: item.id, work: work) else { continue }
                findings.append(finding)
            }
        }
        return findings
    }

    /// Файл новой версии — в том же виде, что книга на полке: EPUB из HTML-версии или PDF.
    /// Смена вида сломала бы перенос места и цитат.
    public func file(for finding: Finding, format: BookFormat) async throws -> URL {
        if format == .epub { return try await client.htmlBook(finding.latest, work: finding.work) }
        return try await client.downloadPDF(finding.latest.pdfURL, name: ScholarlyImporter.fileName(for: .arxiv(finding.latest)))
    }
}

extension ScholarlyClient {
    /// Последние версии нескольких работ одним запросом.
    public func works(ids: [ArXivID]) async throws -> [ScholarlyWork] {
        guard !ids.isEmpty else { return [] }
        let (data, response) = try await fetch(ArXivAPI.url(ids: ids), accept: "application/atom+xml")
        if let code = response?.statusCode, code >= 400 { throw ScholarlySourceError.http(code) }
        return try ArXivAPI.works(data).works
    }

    /// Поиск: работы и сколько всего нашлось.
    public func search(_ query: ArXivQuery, start: Int = 0, count: Int = 25) async throws -> (works: [ScholarlyWork], total: Int?) {
        guard let url = ArXivAPI.searchURL(query, start: start, count: count) else { return ([], 0) }
        let (data, response) = try await fetch(url, accept: "application/atom+xml")
        if let code = response?.statusCode, code >= 400 { throw ScholarlySourceError.http(code) }
        return try ArXivAPI.works(data)
    }
}

extension LibraryStore {
    /// Препринт вышел в журнале: журнал, том, страницы и DOI — в сведения, тип — статья.
    /// Название, авторы и номер версии не трогаются: файл на полке — прежней версии.
    @discardableResult
    public func notePublication(_ work: ScholarlyWork, bookID: UUID, at date: Date = Date()) async -> BookRecord? {
        await load()
        guard let index = records.firstIndex(where: { $0.id == bookID }) else { return nil }
        var scholarly = records[index].scholarly ?? ScholarlyMetadata()
        let new = work.metadata
        if let container = new.container, scholarly.container?.isEmpty ?? true { scholarly.container = container }
        if let doi = new.doi, !doi.lowercased().hasPrefix("10.48550/"), scholarly.doi?.isEmpty ?? true { scholarly.doi = doi }
        scholarly.volume = scholarly.volume ?? new.volume
        scholarly.issue = scholarly.issue ?? new.issue
        scholarly.pages = scholarly.pages ?? new.pages
        if scholarly.kind == .preprint, scholarly.container != nil || new.kind == .article { scholarly.kind = .article }
        records[index].scholarly = scholarly.cleaned
        records[index].scholarlyUpdatedAt = date
        try? save()
        notifyChanged(bookID)
        return records[index]
    }

    /// Книга обновлена до новой версии препринта — запомнить номер с версией.
    public func setArXivVersion(_ id: ArXivID, bookID: UUID, at date: Date = Date()) async {
        await load()
        guard let index = records.firstIndex(where: { $0.id == bookID }) else { return }
        var scholarly = records[index].scholarly ?? ScholarlyMetadata(kind: .preprint)
        scholarly.arxiv = id.string
        scholarly.url = id.absURL
        records[index].scholarly = scholarly.cleaned
        records[index].scholarlyUpdatedAt = date
        try? save()
        notifyChanged(bookID)
    }
}
