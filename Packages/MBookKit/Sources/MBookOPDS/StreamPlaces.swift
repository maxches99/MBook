import Foundation
import MBookDomain

/// Место в потоковом комиксе (OPDS-PSE, источник по правилам): у него нет файла и
/// SHA-256, поэтому ключ — id источника (каталога или источника по правилам) и
/// канонический адрес потока главы или карточки серии. Синхронизируется профилем
/// (ADR-074): побеждает более позднее место.
public struct StreamPlace: Codable, Hashable, Sendable {
    public var source: String
    /// Канонический адрес (`StreamPlace.canonical`).
    public var url: String
    /// Страница потока, с нуля.
    public var page: Int?
    /// Последняя открытая глава серии — её канонический адрес.
    public var chapter: String?
    public var updatedAt: Date

    public init(source: String, url: String, page: Int? = nil, chapter: String? = nil, updatedAt: Date) {
        self.source = source
        self.url = url
        self.page = page
        self.chapter = chapter
        self.updatedAt = updatedAt
    }

    public var key: String { Self.key(source: source, url: url) }

    public static func key(source: String, url: String) -> String { source + "|" + url }

    /// Адрес как ключ: схема и хост в нижнем регистре, без порта по умолчанию,
    /// фрагмента и пустого запроса. Шаблоны OPDS-PSE с `{pageNumber}` разбираются
    /// как строка: `URL` их не всегда принимает.
    public static func canonical(_ address: String) -> String {
        var text = address.trimmingCharacters(in: .whitespacesAndNewlines)
        if let hash = text.firstIndex(of: "#") { text = String(text[..<hash]) }
        if text.hasSuffix("?") { text.removeLast() }
        guard let schemeEnd = text.range(of: "://") else { return text }
        let scheme = text[..<schemeEnd.lowerBound].lowercased()
        let rest = text[schemeEnd.upperBound...]
        let hostEnd = rest.firstIndex { $0 == "/" || $0 == "?" } ?? rest.endIndex
        var host = rest[..<hostEnd].lowercased()
        if scheme == "https", host.hasSuffix(":443") { host.removeLast(4) }
        if scheme == "http", host.hasSuffix(":80") { host.removeLast(3) }
        var path = String(rest[hostEnd...])
        if path.isEmpty { path = "/" }
        return scheme + "://" + host + path
    }

    public static func canonical(_ url: URL) -> String { canonical(url.absoluteString) }
}

public actor StreamPlaceStore {
    public static let shared = StreamPlaceStore(root: ProfileFiles.defaultRoot())
    /// Потоков больше — самые давние забываются.
    public static let limit = 2000

    private let url: URL
    private var cache: [String: StreamPlace]?

    public init(root: URL) {
        url = root.appendingPathComponent("stream-places.json")
    }

    public func all() -> [StreamPlace] {
        Array(places.values).sorted { ($0.updatedAt, $0.key) > ($1.updatedAt, $1.key) }
    }

    public func place(source: String, url: String) -> StreamPlace? {
        places[StreamPlace.key(source: source, url: url)]
    }

    public func setPage(_ page: Int, source: String, url: String, at date: Date = Date()) {
        var place = self.place(source: source, url: url) ?? StreamPlace(source: source, url: url, updatedAt: date)
        guard place.page != page else { return }
        place.page = page
        place.updatedAt = max(date, place.updatedAt)
        store(place)
    }

    public func setChapter(_ chapter: String, source: String, url: String, at date: Date = Date()) {
        var place = self.place(source: source, url: url) ?? StreamPlace(source: source, url: url, updatedAt: date)
        guard place.chapter != chapter else { return }
        place.chapter = chapter
        place.updatedAt = max(date, place.updatedAt)
        store(place)
    }

    /// Итог слияния с другими устройствами.
    public func replace(_ list: [StreamPlace]) throws {
        let map = Dictionary(list.map { ($0.key, $0) }, uniquingKeysWith: { a, b in a.updatedAt >= b.updatedAt ? a : b })
        try ProfileFiles.write(Array(map.values).sorted { $0.key < $1.key }, to: url)
        cache = map
    }

    private var places: [String: StreamPlace] {
        if let cache { return cache }
        let list = ProfileFiles.read([StreamPlace].self, from: url) ?? []
        let map = Dictionary(list.map { ($0.key, $0) }, uniquingKeysWith: { a, b in a.updatedAt >= b.updatedAt ? a : b })
        cache = map
        return map
    }

    private func store(_ place: StreamPlace) {
        var map = places
        map[place.key] = place
        if map.count > Self.limit {
            for old in map.values.sorted(by: { ($0.updatedAt, $0.key) < ($1.updatedAt, $1.key) }).prefix(map.count - Self.limit) {
                map[old.key] = nil
            }
        }
        try? ProfileFiles.write(Array(map.values).sorted { $0.key < $1.key }, to: url)
        cache = map
        ProfileFiles.announce()
    }
}
