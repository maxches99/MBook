import Foundation

/// Поля записи, которые можно взять у источника.
public enum MetadataField: String, CaseIterable, Identifiable, Hashable, Sendable {
    case cover, title, authors, series, year, annotation, tags, isbn

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .cover: String(localized: "Обложка")
        case .title: String(localized: "Название")
        case .authors: String(localized: "Авторы")
        case .series: String(localized: "Серия и номер")
        case .year: String(localized: "Год")
        case .annotation: String(localized: "Аннотация")
        case .tags: String(localized: "Жанры и теги")
        case .isbn: "ISBN"
        }
    }
}

/// Одно поле на экране «было / станет».
public struct MetadataChange: Identifiable, Hashable, Sendable {
    public var field: MetadataField
    public var current: String?
    public var proposed: String
    /// У книги поле пустое — заполнить можно без раздумий.
    public var isCurrentEmpty: Bool { current == nil }
    /// Уже совпадает — менять нечего.
    public var isSame: Bool { current == proposed }

    public var id: MetadataField { field }
}

/// Сведения источника против записи полки: что поменяется, что заполнится.
/// Ничего не перезаписывается само: на экране сравнения — галочки, пакетом —
/// только пустые поля.
public enum MetadataMerge {
    /// Что заполняется пакетом. Название — то, по чему узнали книгу, его не
    /// трогаем; ISBN — у произведения десятки изданий, чужой хуже пустого.
    public static let batchFields: Set<MetadataField> = [.cover, .authors, .series, .year, .annotation, .tags]

    /// Поля, которые источник может предложить, с текущими значениями книги.
    public static func changes(for record: BookRecord, details: MetadataDetails) -> [MetadataChange] {
        var result: [MetadataChange] = []
        if details.coverURL != nil {
            result.append(MetadataChange(field: .cover, current: record.hasCover ? String(localized: "Есть") : nil,
                                         proposed: String(localized: "Обложка \(details.source.title)")))
        }
        result.append(MetadataChange(field: .title, current: nonEmpty(record.title), proposed: details.title))
        if !details.authors.isEmpty {
            result.append(MetadataChange(field: .authors, current: nonEmpty(record.authors.joined(separator: ", ")),
                                         proposed: details.authors.joined(separator: ", ")))
        }
        if let series = details.series {
            result.append(MetadataChange(field: .series, current: nonEmpty(record.series).map { seriesLine($0, record.seriesIndex) },
                                         proposed: seriesLine(series.name, details.seriesIndex)))
        }
        if let year = details.year {
            result.append(MetadataChange(field: .year, current: record.year.map(String.init), proposed: String(year)))
        }
        if let annotation = details.annotation {
            result.append(MetadataChange(field: .annotation, current: nonEmpty(record.annotation), proposed: annotation))
        }
        if !details.tags.isEmpty {
            result.append(MetadataChange(field: .tags, current: nonEmpty((record.tags ?? []).joined(separator: ", ")),
                                         proposed: details.tags.joined(separator: ", ")))
        }
        if let isbn = details.isbn {
            result.append(MetadataChange(field: .isbn, current: record.isbn, proposed: isbn))
        }
        // Обложка «Есть» против новой — всегда разные: сравнить можно только глазами.
        return result.filter { !$0.isSame || $0.field == .cover }
    }

    /// Галочки по умолчанию: пустое — заполнить, заполненное — оставить как было.
    /// ISBN без спроса не ставится: это ISBN одного из изданий, а не обязательно вашего.
    public static func defaultSelection(_ changes: [MetadataChange]) -> Set<MetadataField> {
        Set(changes.filter { $0.isCurrentEmpty && $0.field != .isbn }.map(\.field))
    }

    /// Запись с отмеченными полями из источника. Обложка — отдельно (это файл).
    public static func apply(_ details: MetadataDetails, to record: BookRecord, fields: Set<MetadataField>) -> BookRecord {
        var result = record
        if fields.contains(.title), !details.title.isEmpty { result.title = details.title }
        if fields.contains(.authors), !details.authors.isEmpty { result.authors = details.authors }
        if fields.contains(.series), let series = details.series {
            if sameSeries(record.series, series.name) {
                result.seriesIndex = details.seriesIndex ?? record.seriesIndex
            } else {
                result.series = series.name
                result.seriesIndex = details.seriesIndex
            }
        }
        if fields.contains(.year), let year = details.year { result.year = year }
        if fields.contains(.annotation), let annotation = details.annotation { result.annotation = annotation }
        if fields.contains(.tags), !details.tags.isEmpty { result.tags = details.tags }
        if fields.contains(.isbn), let isbn = details.isbn { result.isbn = isbn }
        return result
    }

    /// Что пакет может заполнить у этой книги: пустое у неё и есть у источника.
    /// Серия с тем же названием, но без номера, — тоже пустое место.
    public static func fillableFields(_ record: BookRecord, details: MetadataDetails) -> Set<MetadataField> {
        var fields = Set<MetadataField>()
        if !record.hasCover, details.coverURL != nil { fields.insert(.cover) }
        if record.authors.isEmpty, !details.authors.isEmpty { fields.insert(.authors) }
        if let series = details.series {
            if nonEmpty(record.series) == nil {
                fields.insert(.series)
            } else if record.seriesIndex == nil, details.seriesIndex != nil, sameSeries(record.series, series.name) {
                fields.insert(.series)
            }
        }
        if record.year == nil, details.year != nil { fields.insert(.year) }
        if nonEmpty(record.annotation) == nil, details.annotation != nil { fields.insert(.annotation) }
        if (record.tags ?? []).isEmpty, !details.tags.isEmpty { fields.insert(.tags) }
        return fields.intersection(batchFields)
    }

    /// Каких полей книге не хватает — для отбора в пакет.
    public static func missingFields(_ record: BookRecord) -> Set<MetadataField> {
        var fields = Set<MetadataField>()
        if !record.hasCover { fields.insert(.cover) }
        if record.authors.isEmpty { fields.insert(.authors) }
        if record.year == nil { fields.insert(.year) }
        if nonEmpty(record.annotation) == nil { fields.insert(.annotation) }
        if (record.tags ?? []).isEmpty { fields.insert(.tags) }
        return fields
    }

    public static func seriesLine(_ name: String, _ index: Double?) -> String {
        guard let index else { return name }
        let number = index == index.rounded() ? String(Int(index)) : String(index)
        return "\(name) · \(number)"
    }

    static func sameSeries(_ a: String?, _ b: String) -> Bool {
        guard let a = nonEmpty(a) else { return false }
        return BookMatching.normalizedTitle(a) == BookMatching.normalizedTitle(b)
    }

    static func nonEmpty(_ text: String?) -> String? {
        guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }
}

/// Уверенное совпадение для пакета: ISBN или название с автором (`BookMatching`).
public enum MetadataPick {
    public enum Decision: Sendable, Equatable {
        case confident(MetadataCandidate)
        /// Что-то нашлось, но уверенности нет — человеку на выбор.
        case uncertain([MetadataCandidate])
        case none
    }

    /// Во сколько раз самая известная из совпавших книг должна обгонять вторую,
    /// чтобы брать её без спроса: роман «Ночной Дозор» против одноимённого стихотворения.
    static let dominance = 10

    public static func decide(_ record: BookRecord, candidates: [MetadataCandidate]) -> Decision {
        guard !candidates.isEmpty else { return .none }
        if let isbn = record.isbn.flatMap(BookMatching.normalizedISBN) {
            let byISBN = candidates.filter { $0.isbns.contains(isbn) }
            if byISBN.count == 1 { return .confident(byISBN[0]) }
        }
        let key = BookMatching.key(record)
        let matching = candidates.filter { BookMatching.matches(key, $0.matchKey) }
        guard let first = matching.first else { return .uncertain(Array(candidates.prefix(8))) }
        if matching.count == 1 { return .confident(first) }
        let ranked = matching.sorted { $0.popularity > $1.popularity }
        if ranked[0].popularity >= max(1, ranked[1].popularity) * dominance { return .confident(ranked[0]) }
        return .uncertain(ranked)
    }
}

/// Поиск и сведения: FantLab и Open Library за одним интерфейсом.
public struct MetadataLookup: Sendable {
    public let client: MetadataClient

    public init(client: MetadataClient = .shared) {
        self.client = client
    }

    /// Запрос по книге полки: название и имя первого автора.
    public static func query(for record: BookRecord) -> String {
        [title(of: record), record.authors.first.map(authorName) ?? ""].filter { !$0.isEmpty }.joined(separator: " ")
    }

    static func title(of record: BookRecord) -> String {
        BookMatching.titleWithoutSeries(record.title).trimmingCharacters(in: .whitespaces)
    }

    /// Имя для поиска: «Herbert, Frank» → «Frank Herbert», инициалы («Толстой Л. Н.») — прочь:
    /// у сервисов они записаны по-своему и только мешают.
    static func authorName(_ author: String) -> String {
        var name = author
        if let comma = author.firstIndex(of: ",") {
            name = author[author.index(after: comma)...].trimmingCharacters(in: .whitespaces) + " " + author[..<comma]
        }
        return name.split(separator: " ").filter { !$0.hasSuffix(".") && $0.count > 1 }.joined(separator: " ")
    }

    /// Поиск по тексту — то, что человек ввёл в поле.
    public func search(_ text: String, in source: MetadataSource) async throws -> [MetadataCandidate] {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return [] }
        switch source {
        case .fantLab: return try FantLab.parseSearch(await client.data(FantLab.searchURL(text)))
        case .openLibrary: return try OpenLibrary.parseSearch(await client.data(OpenLibrary.searchURL(text)))
        }
    }

    /// Поиск для книги полки: в Open Library сначала по ISBN, потом по названию
    /// и автору раздельно; в FantLab — «название фамилия».
    public func search(for record: BookRecord, in source: MetadataSource) async throws -> [MetadataCandidate] {
        switch source {
        case .fantLab:
            // С отчеством или именем в другой форме FantLab может не найти ничего — тогда по одному названию.
            let found = try await search(Self.query(for: record), in: .fantLab)
            return found.isEmpty ? try await search(Self.title(of: record), in: .fantLab) : found
        case .openLibrary:
            var result: [MetadataCandidate] = []
            if let isbn = record.isbn.flatMap(BookMatching.normalizedISBN) {
                result = (try? OpenLibrary.parseSearch(await client.data(OpenLibrary.isbnURL(isbn)))) ?? []
            }
            let url = OpenLibrary.searchURL(title: Self.title(of: record), author: record.authors.first.map(Self.authorName))
            let more = try OpenLibrary.parseSearch(await client.data(url))
            let known = Set(result.map(\.id))
            return result + more.filter { !known.contains($0.id) }
        }
    }

    /// Сведения о выбранном произведении — с номером в цикле, если он есть.
    public func details(_ candidate: MetadataCandidate) async throws -> MetadataDetails {
        switch candidate.source {
        case .fantLab:
            var details = try FantLab.parseWork(await client.data(FantLab.workURL(candidate.remoteID)))
            if details.coverURL == nil { details.coverURL = candidate.coverURL }
            if let series = details.series, let listing = try? await self.series(series) {
                details.seriesIndex = listing.index(of: candidate.remoteID)
            }
            return details
        case .openLibrary:
            return try OpenLibrary.parseWork(await client.data(OpenLibrary.workURL(candidate.remoteID)), candidate: candidate)
        }
    }

    /// Весь цикл по порядку.
    public func series(_ ref: SeriesRef) async throws -> SeriesListing {
        switch ref.source {
        case .fantLab: return try FantLab.parseCycle(await client.data(FantLab.cycleURL(ref.id)))
        case .openLibrary: return try OpenLibrary.parseSeries(await client.data(OpenLibrary.seriesURL(ref.id)), ref: ref)
        }
    }

    public func image(_ url: URL) async throws -> Data {
        try await client.data(url)
    }

    /// Итог пакетного дополнения одной книги.
    public enum AutoFill: Sendable {
        /// Уверенное совпадение, есть что заполнить: новая запись и какие поля.
        case filled(BookRecord, fields: Set<MetadataField>, details: MetadataDetails)
        /// Совпало, но всё, что источник знает, у книги уже есть.
        case unchanged(MetadataDetails)
        case uncertain([MetadataCandidate])
        case notFound
        case failed(MetadataError)
    }

    /// Дополнить одну книгу: основной источник по языку (или выбранный), при
    /// пустой выдаче — запасной. Заполняются только пустые поля.
    public func autoFill(_ record: BookRecord, source: MetadataSource? = nil) async -> AutoFill {
        let sources = source.map { [$0] } ?? [MetadataSource.preferred(for: record), MetadataSource.preferred(for: record).other]
        var uncertain: [MetadataCandidate]?
        for source in sources {
            let candidates: [MetadataCandidate]
            do {
                candidates = try await search(for: record, in: source)
            } catch let error as MetadataError {
                if error == .notFound { continue }
                return .failed(error)
            } catch {
                return .failed(.network(error.localizedDescription))
            }
            switch MetadataPick.decide(record, candidates: candidates) {
            case .none:
                continue
            case .uncertain(let list):
                if uncertain == nil { uncertain = list }
                continue
            case .confident(let candidate):
                do {
                    let details = try await details(candidate)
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
        return .notFound
    }
}
