import Foundation
import MBookFormatEPUB
import MBookFormats

/// Поиск сведений о комиксах и манге (ADR-092) — те же шаги, что у книг:
/// выдача, сведения о выбранном, серия по порядку, пакетное дополнение.
extension MetadataLookup {
    /// Источники для комикса по порядку: манга — MangaUpdates, затем AniList;
    /// западный — Metron, затем ComicVine, если для них вписаны токен и ключ.
    public func comicSources(for query: ComicQuery) -> [MetadataSource] {
        query.isManga ? [.mangaUpdates, .aniList] : [.metron, .comicVine].filter(credentials.has)
    }

    func comicSearch(_ query: ComicQuery, in source: MetadataSource) async throws -> [MetadataCandidate] {
        guard !query.series.isEmpty else { return [] }
        switch source {
        case .metron:
            let issue = query.isManga ? nil : query.issue
            let request = try Metron.request(Metron.issueSearchURL(series: query.series, number: issue), credentials: credentials)
            var found = try Metron.parseIssueList(await client.data(request)).items
            // Номер в файле бывает с ведущими нулями или дробным — без номера найдётся вся серия.
            if found.isEmpty, issue != nil {
                let all = try Metron.request(Metron.issueSearchURL(series: query.series, number: nil), credentials: credentials)
                found = try Metron.parseIssueList(await client.data(all)).items
            }
            return found
        case .comicVine:
            guard let key = MetadataMerge.nonEmpty(credentials.comicVineKey) else { throw MetadataError.missingCredentials(.comicVine) }
            let volumes = try ComicVine.parseVolumes(await client.data(ComicVine.request(ComicVine.volumeSearchURL(query.series, key: key))))
            // Серии с тем же названием — вперёд; одним запросом выпуски до пяти серий: квота.
            let same = volumes.filter { query.matchesSeries($0.name) }
            var picked = Array((same.isEmpty ? volumes : same).prefix(5))
            if let year = query.seriesYear, let exact = picked.first(where: { $0.startYear == year }) {
                picked = [exact] + picked.filter { $0.id != exact.id }
            }
            guard !picked.isEmpty else { return [] }
            let number = query.isManga ? nil : query.issue
            let url = ComicVine.issuesURL(volumes: picked.map(\.id), number: number, key: key)
            return try ComicVine.parseIssues(await client.data(ComicVine.request(url)), volumes: picked)
        case .mangaUpdates:
            return try MangaUpdates.parseSearch(await client.data(MangaUpdates.searchRequest(query.series)))
        case .aniList:
            return try AniList.parseSearch(await client.data(AniList.searchRequest(query.series)))
        case .fantLab, .openLibrary:
            return []
        }
    }

    func comicDetails(_ candidate: MetadataCandidate, query: ComicQuery?, language: String?) async throws -> MetadataDetails {
        switch candidate.source {
        case .metron:
            var details = try Metron.parseIssue(await client.data(Metron.request(Metron.issueURL(candidate.remoteID), credentials: credentials)))
            if details.coverURL == nil { details.coverURL = candidate.coverURL }
            return details
        case .comicVine:
            guard let key = MetadataMerge.nonEmpty(credentials.comicVineKey) else { throw MetadataError.missingCredentials(.comicVine) }
            let data = try await client.data(ComicVine.request(ComicVine.issueURL(candidate.remoteID, key: key)))
            return try ComicVine.parseIssue(data, candidate: candidate)
        case .mangaUpdates:
            var (details, _) = try MangaUpdates.parseSeries(
                await client.data(MangaUpdates.seriesURL(candidate.remoteID)), volume: query?.number, language: language
            )
            if details.coverURL == nil { details.coverURL = candidate.coverURL }
            return details
        case .aniList:
            return try AniList.parseMedia(await client.data(AniList.mediaRequest(candidate.remoteID)), volume: query?.number).0
        case .fantLab, .openLibrary:
            throw MetadataError.badResponse
        }
    }

    func comicSeries(_ ref: SeriesRef) async throws -> SeriesListing {
        switch ref.source {
        case .metron:
            // Постранично; дальше десяти страниц не идём — это сотни выпусков.
            var issues: [MetadataCandidate] = []
            var next: URL? = Metron.seriesIssuesURL(ref.id)
            var pages = 0
            while let url = next, pages < 10 {
                let page = try Metron.parseIssueList(await client.data(Metron.request(url, credentials: credentials)))
                issues += page.items
                next = page.next
                pages += 1
            }
            return Metron.listing(ref, issues: issues)
        case .comicVine:
            guard let key = MetadataMerge.nonEmpty(credentials.comicVineKey) else { throw MetadataError.missingCredentials(.comicVine) }
            return try ComicVine.parseVolume(await client.data(ComicVine.request(ComicVine.volumeURL(ref.id, key: key))), ref: ref)
        case .mangaUpdates:
            let data = try await client.data(MangaUpdates.seriesURL(ref.id))
            let (details, volumes) = try MangaUpdates.parseSeries(data, volume: nil, language: nil)
            guard let volumes else { return SeriesListing(ref: ref, entries: []) }
            return ComicListing.volumes(ref, count: volumes, authors: details.authors, page: details.link)
        case .aniList:
            let (details, volumes) = try AniList.parseMedia(await client.data(AniList.mediaRequest(ref.id)), volume: nil)
            guard let volumes else { return SeriesListing(ref: ref, entries: []) }
            return ComicListing.volumes(ref, count: volumes, authors: details.authors, page: details.link)
        case .fantLab, .openLibrary:
            return SeriesListing(ref: ref, entries: [])
        }
    }

    /// Пакет для комикса: источники по типу; не пустили (нет токена, неверный ключ,
    /// квота) — следующий источник, а не конец.
    func comicAutoFill(_ record: BookRecord, source: MetadataSource?, info: ComicInfo?) async -> AutoFill {
        let query = ComicQuery(record: record, info: info)
        let sources = source.map { [$0] } ?? comicSources(for: query)
        guard !sources.isEmpty else { return .failed(.missingCredentials(.metron)) }
        var uncertain: [MetadataCandidate]?
        var firstError: MetadataError?
        for source in sources {
            let candidates: [MetadataCandidate]
            do {
                candidates = try await comicSearch(query, in: source)
            } catch let error as MetadataError {
                switch error {
                case .notFound: continue
                case .unauthorized, .missingCredentials, .quota:
                    firstError = firstError ?? error
                    continue
                default: return .failed(error)
                }
            } catch {
                return .failed(.network(error.localizedDescription))
            }
            switch ComicPick.decide(query, candidates: candidates) {
            case .none:
                continue
            case .uncertain(let list):
                if uncertain == nil { uncertain = list }
                continue
            case .confident(let candidate):
                do {
                    let details = try await comicDetails(candidate, query: query, language: record.language)
                    let fields = MetadataMerge.fillableFields(record, details: details)
                    if fields.isEmpty { return .unchanged(details) }
                    return .filled(MetadataMerge.apply(details, to: record, fields: fields), fields: fields, details: details)
                } catch let error as MetadataError {
                    return .failed(error)
                } catch {
                    return .failed(.network(error.localizedDescription))
                }
            }
        }
        if let uncertain { return .uncertain(uncertain) }
        if let firstError { return .failed(firstError) }
        return .notFound
    }
}

/// ComicInfo.xml обратно в CBZ (ADR-092): по желанию, только CBZ.
public enum ComicInfoExport {
    /// Можно ли записать в файл этой книги: CBZ, файл на устройстве.
    public static func canWrite(_ record: BookRecord) -> Bool {
        record.format == .cbz && !record.isOffloaded
    }

    /// Значения ComicInfo по записи полки. Пустое не пишется — старое в файле остаётся.
    public static func values(for record: BookRecord, info: ComicInfo?) -> [(element: String, value: String?)] {
        let manga = ComicQuery(record: record, info: info).isManga
        let credits = record.credits ?? []
        func names(_ roles: Set<CreditRole>) -> String? {
            let list = credits.filter { $0.kind.map(roles.contains) ?? false }.map(\.name)
            return list.isEmpty ? nil : JSONField.unique(list).joined(separator: ", ")
        }
        let number = record.seriesIndex.map(ComicQuery.format)
        var values: [(element: String, value: String?)] = [
            ("Title", record.title),
            ("Series", record.series),
            (manga ? "Volume" : "Number", number),
            ("Summary", record.annotation),
            ("Year", record.year.map(String.init)),
            ("Publisher", record.publisher),
            ("Genre", record.tags.map { $0.joined(separator: ", ") }),
            ("AgeRating", record.ageRating),
        ]
        if credits.isEmpty {
            // Ролей нет (старая запись, вписано вручную) — авторы идут сценаристами, только если в файле никого.
            if info?.writers.isEmpty ?? true { values.append(("Writer", record.authors.isEmpty ? nil : record.authors.joined(separator: ", "))) }
        } else {
            values += [
                ("Writer", names([.writer])), ("Penciller", names([.penciller, .artist])), ("Inker", names([.inker])),
                ("Colorist", names([.colorist])), ("Letterer", names([.letterer])), ("CoverArtist", names([.coverArtist])),
                ("Editor", names([.editor])), ("Translator", names([.translator])),
            ]
        }
        return values
    }

    /// Записать сведения книги в ComicInfo.xml её CBZ. Хеш книги не меняется: страницы
    /// те же, а по хешу живут кэши кадров, обрезки и распознавания (ADR-071, ADR-076).
    public static func write(_ record: BookRecord, store: LibraryStore) async throws {
        guard canWrite(record) else { return }
        let url = await store.fileURL(for: record)
        let existing = Self.existingXML(url)
        let info = existing.map(ComicInfo.init(xml:))
        let xml = ComicInfoWriter.merge(existing, values: values(for: record, info: info))
        let size = try CBZRewriter.replaceComicInfo(at: url, xml: Data(xml.utf8))
        await store.setFileSize(bookID: record.id, size)
    }

    static func existingXML(_ url: URL) -> String? {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe), let archive = try? ZIPArchive(data: data),
              let name = archive.fileNames.first(where: { ($0 as NSString).lastPathComponent.lowercased() == "comicinfo.xml" }),
              let xml = try? archive.data(for: name) else { return nil }
        return TextDecoding.decode(xml)
    }
}
