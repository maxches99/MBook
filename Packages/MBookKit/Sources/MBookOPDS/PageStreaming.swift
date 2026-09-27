import CryptoKit
import Foundation
import MBookDomain
import MBookXML

/// Постраничная раздача комикса — OPDS Page Streaming Extension 1.1/1.2
/// (Komga, Kavita, Ubooquity, Calibre-web). У записи есть ссылка-шаблон
/// `…/pages/{pageNumber}?width={maxWidth}` и число страниц: картинки можно
/// брать по одной, не скачивая архив целиком.
public struct OPDSPageStream: Sendable, Hashable {
    public static let relation = "http://vaemendis.net/opds-pse/stream"
    /// Ширина, которую просим у сервера, если он умеет уменьшать: с запасом на
    /// Retina-экран Mac и увеличение на iPhone, но без оригиналов по 5000 точек.
    public static let defaultMaxWidth = 2048

    /// Шаблон адреса с `{pageNumber}` и, возможно, `{maxWidth}` — уже абсолютный.
    public var template: String
    public var count: Int
    /// Последняя прочитанная страница по данным сервера — индекс с нуля, как `{pageNumber}`.
    public var lastRead: Int?
    public var lastReadDate: Date?

    public init(template: String, count: Int, lastRead: Int? = nil, lastReadDate: Date? = nil) {
        self.template = template
        self.count = count
        self.lastRead = lastRead
        self.lastReadDate = lastReadDate
    }

    /// Ссылка из Atom: `<link rel="…/opds-pse/stream" href="…{pageNumber}…" pse:count="42"/>`.
    /// Префикс `pse:` разбор XML отбрасывает, имена приходят в нижнем регистре.
    init?(link: MarkupElement, base: URL) {
        guard let href = link["href"], href.contains("{pageNumber}"),
              let template = OPDSParser.resolveTemplate(href, base: base),
              let count = link["count"].flatMap({ Int($0.trimmed) }), count > 0 else { return nil }
        self.template = template
        self.count = count
        lastRead = link["lastread"].flatMap { Int($0.trimmed) }.map { min(max($0, 0), count - 1) }
        lastReadDate = link["lastreaddate"].flatMap(Self.date)
    }

    /// Адрес страницы: номер с нуля (так в спецификации), ширина — в точках экрана.
    /// Незнакомые подстановки убираются, как у поиска.
    public func url(page: Int, maxWidth: Int = defaultMaxWidth) -> URL? {
        var result = template
            .replacingOccurrences(of: "{pageNumber}", with: String(page))
            .replacingOccurrences(of: "{maxWidth}", with: String(maxWidth))
        while let open = result.firstIndex(of: "{"), let close = result[open...].firstIndex(of: "}") {
            result.removeSubrange(open...close)
        }
        return URL(string: result)
    }

    /// Откуда начинать: своя закладка или серверная — какая свежее. Без дат
    /// своя важнее: сервер про чтение в MBook не знает.
    public func startPage(local: (page: Int, date: Date)?) -> Int {
        let page: Int
        switch (local, lastRead) {
        case (let local?, let server?):
            if let serverDate = lastReadDate, serverDate > local.date { page = server } else { page = local.page }
        case (let local?, nil): page = local.page
        case (nil, let server?): page = server
        case (nil, nil): page = 0
        }
        return min(max(page, 0), count - 1)
    }

    static func date(_ text: String) -> Date? {
        let text = text.trimmed
        let formatter = ISO8601DateFormatter()
        if let date = formatter.date(from: text) { return date }
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: text)
    }
}

/// Страницы комикса на диске (Caches): каждая страница качается один раз, соседние —
/// заранее. Одновременные просьбы об одной странице сливаются в один запрос.
/// Кэш общий на все комиксы и ограничен по размеру: при открытии удаляются
/// давно не открывавшиеся комиксы.
public actor PageStreamCache {
    public typealias Loader = @Sendable (URL) async throws -> Data

    public nonisolated let stream: OPDSPageStream
    public nonisolated let directory: URL
    nonisolated let maxWidth: Int
    private let load: Loader
    private let limit: Int
    private var inFlight: [Int: Task<Data, any Error>] = [:]

    /// Страницы — тем же клиентом, что и фид: пароль каталога отдаётся по запросу сервера.
    public init(
        stream: OPDSPageStream, client: OPDSClient, maxWidth: Int = OPDSPageStream.defaultMaxWidth,
        root: URL = PageStreamCache.defaultRoot(), limit: Int = 500 << 20
    ) {
        self.init(stream: stream, maxWidth: maxWidth, root: root, limit: limit) { url in
            try await client.data(at: url)
        }
    }

    public init(
        stream: OPDSPageStream, maxWidth: Int = OPDSPageStream.defaultMaxWidth, root: URL, limit: Int = 500 << 20,
        load: @escaping Loader
    ) {
        self.stream = stream
        self.maxWidth = maxWidth
        self.load = load
        self.limit = limit
        directory = root.appendingPathComponent(Self.key(stream.template, maxWidth: maxWidth), isDirectory: true)
    }

    public static func defaultRoot() -> URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return caches.appendingPathComponent("PageStream", isDirectory: true)
    }

    /// Папка комикса — по шаблону адреса: у одной книги он не меняется между сеансами.
    static func key(_ template: String, maxWidth: Int) -> String {
        let digest = SHA256.hash(data: Data("\(template)|\(maxWidth)".utf8))
        return digest.prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    /// Папка на месте и отмечена свежей; старые комиксы сверх лимита — долой.
    public func prepare() {
        let manager = FileManager.default
        try? manager.createDirectory(at: directory, withIntermediateDirectories: true)
        try? manager.setAttributes([.modificationDate: Date()], ofItemAtPath: directory.path)
        Self.trim(root: directory.deletingLastPathComponent(), limit: limit, keeping: directory)
    }

    public nonisolated func cachedFile(_ index: Int) -> URL {
        directory.appendingPathComponent("\(index)")
    }

    public nonisolated func isCached(_ index: Int) -> Bool {
        FileManager.default.fileExists(atPath: cachedFile(index).path)
    }

    /// Картинка страницы: с диска или из сети (и тогда — на диск).
    public func page(_ index: Int) async throws -> Data {
        guard (0..<stream.count).contains(index) else { throw OPDSError.http(404) }
        if let data = try? Data(contentsOf: cachedFile(index)), !data.isEmpty { return data }
        if let running = inFlight[index] { return try await running.value }
        guard let url = stream.url(page: index, maxWidth: maxWidth) else { throw OPDSError.http(-1) }
        let file = cachedFile(index)
        let directory = directory
        let load = load
        let task = Task<Data, any Error> {
            let data = try await load(url)
            // Страница входа с кодом 200 вместо картинки — не кэшируем.
            if case .html(let preview) = BookSniffer.format(of: data.prefix(4096)) { throw OPDSError.notABook(preview) }
            guard !data.isEmpty else { throw OPDSError.http(204) }
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try? data.write(to: file, options: .atomic)
            return data
        }
        inFlight[index] = task
        defer { inFlight[index] = nil }
        return try await task.value
    }

    /// Соседние страницы заранее: две вперёд и одну назад — листают чаще вперёд.
    public func prefetch(around index: Int, ahead: Int = 2, behind: Int = 1) {
        let range = (index - behind)...(index + ahead)
        for neighbor in range where neighbor != index && (0..<stream.count).contains(neighbor) {
            guard inFlight[neighbor] == nil, !isCached(neighbor) else { continue }
            Task { _ = try? await self.page(neighbor) }
        }
    }

    /// Удаляет самые давние комиксы, пока кэш больше лимита. Текущий не трогаем.
    static func trim(root: URL, limit: Int, keeping current: URL? = nil) {
        let manager = FileManager.default
        let keys: [URLResourceKey] = [.contentModificationDateKey, .totalFileAllocatedSizeKey, .fileSizeKey]
        guard let folders = try? manager.contentsOfDirectory(at: root, includingPropertiesForKeys: keys) else { return }
        var sized: [(url: URL, date: Date, size: Int)] = folders.map { folder in
            let date = (try? folder.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let files = (try? manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys)) ?? []
            let size = files.reduce(0) { total, file in
                let values = try? file.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .fileSizeKey])
                return total + (values?.totalFileAllocatedSize ?? values?.fileSize ?? 0)
            }
            return (folder, date, size)
        }
        var total = sized.reduce(0) { $0 + $1.size }
        sized.sort { $0.date < $1.date }
        for folder in sized where total > limit {
            if let current, folder.url.standardizedFileURL == current.standardizedFileURL { continue }
            try? manager.removeItem(at: folder.url)
            total -= folder.size
        }
    }
}
