import Foundation
import MBookDomain

/// Сеть научного режима (ADR-118): Crossref, arXiv, Unpaywall и скачивание PDF. Вежливо:
/// одна попытка без повторов, таймаут 15 секунд на ответ, User-Agent с адресом — только если
/// читатель разрешил им подписываться.
public struct ScholarlyClient: Sendable {
    let session: URLSession
    public let settings: ScholarlySettings

    public init(settings: ScholarlySettings = .load(), protocolClasses: [AnyClass]? = nil) {
        self.settings = settings
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 120
        configuration.waitsForConnectivity = false
        configuration.httpAdditionalHeaders = ["User-Agent": settings.userAgent]
        if let protocolClasses { configuration.protocolClasses = protocolClasses }
        session = URLSession(configuration: configuration)
    }

    /// Запрос с нужными заголовками — без сети, для проверки тестами.
    public func request(_ url: URL, accept: String) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.setValue(settings.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(accept, forHTTPHeaderField: "Accept")
        return request
    }

    func fetch(_ url: URL, accept: String) async throws -> (Data, HTTPURLResponse?) {
        let (data, response) = try await session.data(for: request(url, accept: accept))
        return (data, response as? HTTPURLResponse)
    }

    /// Сведения о работе: DOI — Crossref, arXiv — его API.
    public func work(for id: ScholarlyID) async throws -> ScholarlyWork {
        switch id {
        case .doi(let doi):
            let (data, response) = try await fetch(Crossref.url(doi: doi), accept: "application/json")
            if response?.statusCode == 404 { throw ScholarlySourceError.notFound }
            if let code = response?.statusCode, code >= 400 { throw ScholarlySourceError.http(code) }
            return try Crossref.parse(data)
        case .arxiv(let arxiv):
            let (data, response) = try await fetch(ArXivAPI.url(arxiv), accept: "application/atom+xml")
            if let code = response?.statusCode, code >= 400 { throw ScholarlySourceError.http(code) }
            return try ArXivAPI.parse(data, requested: arxiv)
        }
    }

    /// Открытая версия по DOI. Без адреса и включённого Unpaywall — nil, запроса нет.
    public func openAccess(doi: String) async throws -> Unpaywall.OpenAccess? {
        guard let email = settings.unpaywallEmail, let url = Unpaywall.url(doi: doi, email: email) else { return nil }
        let (data, response) = try await fetch(url, accept: "application/json")
        if response?.statusCode == 404 { return nil }
        if let code = response?.statusCode, code >= 400 { throw ScholarlySourceError.http(code) }
        return try Unpaywall.parse(data)
    }

    /// PDF во временную папку. Сайт журнала вместо PDF отдал страницу — ошибка `notPDF`.
    public func downloadPDF(_ url: URL, name: String) async throws -> URL {
        let (data, response) = try await fetch(url, accept: "application/pdf")
        if let code = response?.statusCode, code >= 400 { throw ScholarlySourceError.http(code) }
        guard ScholarlyImporter.isPDF(data) else { throw ScholarlySourceError.notPDF }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("Scholarly-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent(name + ".pdf")
        try data.write(to: file, options: .atomic)
        return file
    }
}

/// Импорт работы по идентификатору (ADR-118): сведения у Crossref или arXiv, PDF — у arXiv,
/// у препринта, на который указывает Crossref, или открытая версия Unpaywall. PDF нет —
/// запись в «Хочу прочитать» с DOI и ссылкой.
public struct ScholarlyImporter: Sendable {
    public enum Outcome: Sendable {
        case added(BookRecord)
        case duplicate(BookRecord)
        case wishlisted(WishlistItem, reason: WishReason)
    }

    public enum WishReason: Sendable, Equatable {
        /// Unpaywall выключен или без адреса — открытую версию не искали.
        case unpaywallOff
        /// Искали, открытой версии нет.
        case noOpenVersion
        /// Открытая версия есть, но скачать PDF не вышло (страница вместо файла, ошибка).
        case downloadFailed(String)
    }

    public let store: LibraryStore
    public let client: ScholarlyClient

    public init(store: LibraryStore, client: ScholarlyClient = ScholarlyClient()) {
        self.store = store
        self.client = client
    }

    public func importWork(_ id: ScholarlyID) async throws -> Outcome {
        let work = try await client.work(for: id)
        var openAccess: Unpaywall.OpenAccess?
        var reason = WishReason.unpaywallOff
        if case .doi(let doi) = id, Self.pdfURL(for: id, work: work, openAccess: nil) == nil, client.settings.unpaywallEmail != nil {
            openAccess = try? await client.openAccess(doi: doi)
            reason = .noOpenVersion
        }
        if let pdf = Self.pdfURL(for: id, work: work, openAccess: openAccess) {
            do {
                let file = try await client.downloadPDF(pdf, name: Self.fileName(for: id))
                defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
                switch try await store.importBook(from: file) {
                case .imported(let record):
                    return .added(await store.applyScholarlyWork(work, bookID: record.id) ?? record)
                case .duplicate(let record):
                    // Уже на полке — дополнить сведения, если их не было.
                    if record.scholarly?.doi == nil, record.scholarly?.arxiv == nil {
                        return .duplicate(await store.applyScholarlyWork(work, bookID: record.id, replacingTitle: false) ?? record)
                    }
                    return .duplicate(record)
                }
            } catch {
                reason = .downloadFailed(error.localizedDescription)
            }
        }
        let item = Self.wishlistItem(for: id, work: work, landing: openAccess?.landingURL)
        let saved = (try? await store.saveWishlistItem(item)) ?? item
        return .wishlisted(saved, reason: reason)
    }

    /// Откуда брать PDF: arXiv — свой; DOI — открытая версия Unpaywall, иначе препринт той же
    /// работы на arXiv (Crossref знает о нём сам, без Unpaywall), иначе — неоткуда.
    public static func pdfURL(for id: ScholarlyID, work: ScholarlyWork, openAccess: Unpaywall.OpenAccess?) -> URL? {
        switch id {
        case .arxiv(let arxiv): return work.pdfURL ?? arxiv.pdfURL
        case .doi: return openAccess?.pdfURL ?? work.pdfURL ?? work.preprint?.pdfURL
        }
    }

    /// Запись «Хочу прочитать»: название и авторы от Crossref, ссылка — doi.org (или открытая
    /// страница), DOI и журнал — в заметке. Id — от DOI: повторный импорт не плодит записи.
    public static func wishlistItem(for id: ScholarlyID, work: ScholarlyWork, landing: URL?, now: Date = Date()) -> WishlistItem {
        let doi = work.metadata.doi ?? id.doi
        var item = WishlistItem(
            id: BookMatching.stableID("doi:" + ScholarlyID.doiKey(doi)),
            title: work.title.isEmpty ? doi : work.title,
            authors: work.authorLine,
            isbn: work.isbn,
            link: landing ?? ScholarlyID.doiURL(doi),
            addedAt: now
        )
        let venue = [work.metadata.container, work.year.map(String.init)].compactMap { $0 }.joined(separator: ", ")
        item.note = "DOI: \(doi)" + (venue.isEmpty ? "" : ". \(venue)")
        item.recommendedBy = work.metadata.container ?? "Crossref"
        return item
    }

    static func fileName(for id: ScholarlyID) -> String {
        switch id {
        case .arxiv(let arxiv): arxiv.string.replacingOccurrences(of: "/", with: "_")
        case .doi(let doi): String(doi.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_").prefix(80))
        }
    }

    static func isPDF(_ data: Data) -> Bool {
        data.prefix(1024).range(of: Data("%PDF-".utf8)) != nil
    }
}
