import Foundation
import MBookDomain

/// Место в потоковом комиксе (OPDS-PSE, источник по правилам): у него нет файла и
/// SHA-256, поэтому ключ — тот же, что у прочитанных глав (ADR-075): источник
/// (`opds:<id каталога>` или `rules:<id правил>`) и канонический адрес главы — у
/// OPDS-PSE шаблон потока страниц. Синхронизируется профилем (ADR-074): побеждает
/// более позднее место.
public struct StreamPlace: Codable, Hashable, Sendable {
    public var source: String
    /// Канонический адрес (`StreamPlace.canonical`).
    public var url: String
    /// Страница потока, с нуля.
    public var page: Int?
    /// Доля страницы над верхним краем в ленте (ADR-076).
    public var fraction: Double?
    public var updatedAt: Date

    public init(source: String, url: String, page: Int? = nil, fraction: Double? = nil, updatedAt: Date) {
        self.source = source
        self.url = url
        self.page = page
        self.fraction = fraction
        self.updatedAt = updatedAt
    }

    public var key: String { Self.key(source: source, url: url) }

    public static func key(source: String, url: String) -> String { source + "|" + url }

    /// Адрес как ключ — как у прочитанных глав (`ChapterReadMarks.canonical`): схема и
    /// хост в нижнем регистре, без порта по умолчанию, фрагмента и косой черты в
    /// конце. Шаблоны OPDS-PSE с `{pageNumber}` разбираются строкой.
    public static func canonical(_ address: String) -> String { ChapterReadMarks.canonical(address) }

    public static func canonical(_ url: URL) -> String { canonical(url.absoluteString) }
}

public actor StreamPlaceStore {
    public static let shared = StreamPlaceStore(root: ProfileFiles.defaultRoot())
    /// Потоков больше — самые давние забываются.
    public static let limit = 2000

    private let url: URL
    private var cache: [String: StreamPlace]?

    /// Файл подменили в обход хранилища (восстановление резервной копии, ADR-095):
    /// перечитать его при следующем обращении.
    public func dropCache() {
        cache = nil
    }

    public init(root: URL) {
        url = root.appendingPathComponent("stream-places.json")
    }

    public func all() -> [StreamPlace] {
        Array(places.values).sorted { ($0.updatedAt, $0.key) > ($1.updatedAt, $1.key) }
    }

    public func place(source: String, url: String) -> StreamPlace? {
        places[StreamPlace.key(source: source, url: url)]
    }

    public func setPage(_ page: Int, fraction: Double = 0, source: String, url: String, at date: Date = Date()) {
        var place = self.place(source: source, url: url) ?? StreamPlace(source: source, url: url, updatedAt: date)
        guard place.page != page || (place.fraction ?? 0) != fraction else { return }
        place.page = page
        place.fraction = fraction == 0 ? nil : fraction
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
