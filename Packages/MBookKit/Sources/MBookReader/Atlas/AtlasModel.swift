import Foundation
import MBookTypeset

/// Место в тексте книги: глава и смещение в единицах читателя (как у `ReadingLocator`).
public struct AtlasPosition: Sendable, Hashable, Comparable, Codable {
    public var spine: Int
    public var offset: Int

    public init(spine: Int, offset: Int) {
        self.spine = spine
        self.offset = max(0, offset)
    }

    public init(_ limit: RecapLimit) {
        self.init(spine: limit.spineIndex, offset: limit.offset)
    }

    public static func < (lhs: AtlasPosition, rhs: AtlasPosition) -> Bool {
        (lhs.spine, lhs.offset) < (rhs.spine, rhs.offset)
    }
}

/// Точка на Земле, градусы.
public struct AtlasCoordinate: Sendable, Hashable, Codable {
    public var latitude: Double
    public var longitude: Double

    public init(latitude: Double, longitude: Double) {
        self.latitude = latitude
        self.longitude = longitude
    }

    /// Расстояние по большому кругу, км.
    public func distance(to other: AtlasCoordinate) -> Double {
        let radius = 6371.0
        let lat1 = latitude * .pi / 180, lat2 = other.latitude * .pi / 180
        let dLat = lat2 - lat1, dLon = (other.longitude - longitude) * .pi / 180
        let a = sin(dLat / 2) * sin(dLat / 2) + cos(lat1) * cos(lat2) * sin(dLon / 2) * sin(dLon / 2)
        return 2 * radius * atan2(a.squareRoot(), (1 - a).squareRoot())
    }
}

/// Точка на рисунке-карте из книги: доли ширины и высоты, 0…1.
public struct AtlasImagePoint: Sendable, Hashable, Codable {
    public var x: Double
    public var y: Double

    public init(x: Double, y: Double) {
        self.x = min(max(x, 0), 1)
        self.y = min(max(y, 0), 1)
    }
}

/// Что геокодер вернул на один запрос — без CoreLocation, чтобы кэш и отбор
/// проверялись тестами. Поля — как у `CLPlacemark`.
public struct AtlasGeocodeHit: Sendable, Hashable, Codable {
    public var name: String?
    public var locality: String?
    public var subLocality: String?
    public var administrativeArea: String?
    public var country: String?
    public var countryCode: String?
    /// Река, озеро, море, океан.
    public var water: String?
    /// Улица — значит, это адрес, а не город.
    public var thoroughfare: String?
    /// Заведения и достопримечательности: кафе «Москва» в Бруклине — сюда.
    public var pointsOfInterest: [String]
    public var coordinate: AtlasCoordinate

    public init(
        name: String?, locality: String? = nil, subLocality: String? = nil, administrativeArea: String? = nil,
        country: String? = nil, countryCode: String? = nil, water: String? = nil, thoroughfare: String? = nil,
        pointsOfInterest: [String] = [], coordinate: AtlasCoordinate
    ) {
        self.name = name
        self.locality = locality
        self.subLocality = subLocality
        self.administrativeArea = administrativeArea
        self.country = country
        self.countryCode = countryCode
        self.water = water
        self.thoroughfare = thoroughfare
        self.pointsOfInterest = pointsOfInterest
        self.coordinate = coordinate
    }
}

/// Чем оказалось найденное место.
public enum AtlasPlaceKind: String, Sendable, Codable {
    case country, region, city, district, water, other, address, poi
}

/// Место книги, привязанное к Земле: лучший ответ геокодера, прошедший отбор.
public struct AtlasResolved: Sendable, Hashable, Codable {
    public var coordinate: AtlasCoordinate
    /// «Москва, Россия» — подпись под точкой.
    public var label: String
    public var countryCode: String?
    public var kind: AtlasPlaceKind
    public var confidence: Double

    public init(coordinate: AtlasCoordinate, label: String, countryCode: String?, kind: AtlasPlaceKind, confidence: Double) {
        self.coordinate = coordinate
        self.label = label
        self.countryCode = countryCode
        self.kind = kind
        self.confidence = confidence
    }
}

/// Правки читателя — у книги, рядом с её файлом (`atlas.json`), а не в кэше:
/// кэш расходный, а поставленную вручную точку терять нельзя.
public struct AtlasEdits: Sendable, Equatable, Codable {
    public static let fileName = "atlas.json"

    public var version = 1
    /// Точка на карте мира, поставленная или поправленная вручную. Ключ — `AtlasPlace.key`.
    public var pins: [String: AtlasCoordinate] = [:]
    /// Убранные с атласа: не место или не то место.
    public var hidden: Set<String> = []
    /// Имена, добавленные в места вручную («это место, а не человек»).
    public var added: Set<String> = []
    /// Точки на рисунке-карте книги.
    public var imagePoints: [String: AtlasImagePoint] = [:]
    /// Выбранный рисунок-карта (идентификатор ресурса); пустая строка — «без рисунка».
    public var mapImage: String?
    /// Самое дальнее место, до которого читали, — граница спойлеров. Растёт, но не убывает:
    /// вернулись назад по книге — уже виденное на карте не прячем.
    public var reached: AtlasPosition?

    public init() {}

    public var isEmpty: Bool {
        pins.isEmpty && hidden.isEmpty && added.isEmpty && imagePoints.isEmpty && mapImage == nil
    }

    /// Вернуть место как было: без ручной точки, не скрытое.
    public mutating func reset(_ key: String) {
        pins[key] = nil
        hidden.remove(key)
        imagePoints[key] = nil
    }

    public static func decode(_ data: Data?) -> AtlasEdits {
        data.flatMap { try? JSONDecoder().decode(AtlasEdits.self, from: $0) } ?? AtlasEdits()
    }

    public func encoded() -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try? encoder.encode(self)
    }
}

/// Место на атласе — то, что показывается и тапается.
public struct AtlasPlace: Sendable, Hashable, Identifiable {
    /// Ключ — основа имени строчными, как ключи `NameIndex`.
    public let key: String
    public let name: String
    /// Первое упоминание в книге — по нему место появляется на карте.
    public let first: AtlasPosition
    public let count: Int
    public var coordinate: AtlasCoordinate?
    /// Подпись геокодера: «Москва, Россия».
    public var label: String?
    /// Точку поставил читатель.
    public var isManual: Bool
    public var imagePoint: AtlasImagePoint?

    public var id: String { key }

    public init(key: String, name: String, first: AtlasPosition, count: Int, coordinate: AtlasCoordinate? = nil,
                label: String? = nil, isManual: Bool = false, imagePoint: AtlasImagePoint? = nil) {
        self.key = key
        self.name = name
        self.first = first
        self.count = count
        self.coordinate = coordinate
        self.label = label
        self.isManual = isManual
        self.imagePoint = imagePoint
    }

    public static func key(_ entry: NameIndex.Entry) -> String { entry.stem.lowercased() }
}

extension AtlasPlace {
    /// Места атласа: кандидаты и добавленные вручную, минус скрытые; точки —
    /// ручные поверх найденных геокодером.
    public static func make(
        candidates: [String], names: [NameIndex.Entry], resolved: [String: AtlasResolved], edits: AtlasEdits
    ) -> [AtlasPlace] {
        let byKey = Dictionary(names.map { (key($0), $0) }, uniquingKeysWith: { first, _ in first })
        var keys: [String] = []
        var seen = Set<String>()
        for key in candidates + edits.added.sorted() + edits.pins.keys.sorted() + edits.imagePoints.keys.sorted()
        where !seen.contains(key) && !edits.hidden.contains(key) && byKey[key] != nil {
            seen.insert(key)
            keys.append(key)
        }
        return keys.compactMap { key in
            guard let entry = byKey[key] else { return nil }
            let pin = edits.pins[key]
            let found = resolved[key]
            return AtlasPlace(
                key: key, name: entry.name, first: AtlasPosition(spine: entry.firstSpine, offset: entry.firstOffset),
                count: entry.count, coordinate: pin ?? found?.coordinate, label: pin == nil ? found?.label : nil,
                isManual: pin != nil, imagePoint: edits.imagePoints[key])
        }
    }

    /// Вымышленный мир: реальных точек мало — по ним карты мира не построить,
    /// атлас открывается рисунком из книги или схемой.
    public static func isMostlyFictional(_ places: [AtlasPlace]) -> Bool {
        let located = places.filter { $0.coordinate != nil }.count
        return located < 3 || Double(located) < Double(places.count) * 0.3
    }
}
