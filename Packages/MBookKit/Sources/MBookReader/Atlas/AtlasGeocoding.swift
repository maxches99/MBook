import CoreLocation
import Foundation

/// Геокодер: название → что нашлось. За протоколом — в тестах подделка, на
/// устройстве `SystemAtlasGeocoder` (CLGeocoder).
public protocol AtlasGeocoder: Sendable {
    /// `language` — язык книги: ответ приходит с названиями на нём, а «Москва» в
    /// русской книге ищется как русская «Москва». `near` — центр уже найденных мест книги.
    func geocode(_ query: String, language: String?, near: AtlasCoordinate?) async throws -> [AtlasGeocodeHit]
}

public enum AtlasGeocodeError: Error, Equatable {
    /// Нет сети — геокодер на устройстве ходит в сеть Apple.
    case offline
    /// Слишком часто — подождать и продолжить.
    case throttled
}

// MARK: - Отбор

/// Отбор ответов геокодера: город и страна — да, кафе и улица с тем же названием — нет;
/// ответ, далёкий от остальных мест книги и в чужой стране, — со штрафом.
public enum AtlasGeocodeFilter {
    /// Ниже — не показываем: лучше без точки, чем «Москва» в Бруклине.
    public static let threshold = 0.6

    public static func kind(_ hit: AtlasGeocodeHit) -> AtlasPlaceKind {
        let name = hit.name.map(normalized)
        func same(_ field: String?) -> Bool { field.map(normalized) == name && name != nil }
        if !hit.pointsOfInterest.isEmpty { return .poi }
        if hit.thoroughfare != nil { return .address }
        if same(hit.country) { return .country }
        if same(hit.water) { return .water }
        if same(hit.locality) { return .city }
        if same(hit.administrativeArea) { return .region }
        if same(hit.subLocality) { return .district }
        return .other
    }

    static func base(_ kind: AtlasPlaceKind) -> Double {
        switch kind {
        case .country: 0.95
        case .city: 0.9
        case .region, .water: 0.85
        case .district: 0.7
        case .other: 0.65
        case .address: 0.3
        case .poi: 0.15
        }
    }

    /// Совпало ли название ответа с местом книги: целиком, по основе или никак.
    static func nameMatch(_ hit: AtlasGeocodeHit, query: String, stem: String) -> Double {
        let names = [hit.name, hit.locality, hit.administrativeArea, hit.country, hit.water, hit.subLocality]
            .compactMap { $0 }.map(normalized)
        let query = normalized(query), stem = normalized(stem)
        if names.contains(query) { return 1 }
        if names.contains(where: { $0.hasPrefix(stem) && $0.count - stem.count <= 3 }) { return 0.85 }
        if names.contains(where: { $0.split(separator: " ").contains { $0.hasPrefix(stem) } }) { return 0.6 }
        return 0.4
    }

    public static func confidence(_ hit: AtlasGeocodeHit, query: String, stem: String) -> Double {
        base(kind(hit)) * nameMatch(hit, query: query, stem: stem)
    }

    static func normalized(_ string: String) -> String {
        string.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .replacingOccurrences(of: "ё", with: "е")
    }

    static func label(_ hit: AtlasGeocodeHit) -> String {
        var parts: [String] = []
        for part in [hit.name, hit.administrativeArea, hit.country].compactMap({ $0 }) where !parts.contains(part) {
            parts.append(part)
        }
        return parts.joined(separator: ", ")
    }

    /// Что спросили про место и что получили.
    public struct Answer: Sendable, Hashable {
        public var query: String
        public var hits: [AtlasGeocodeHit]

        public init(query: String, hits: [AtlasGeocodeHit]) {
            self.query = query
            self.hits = hits
        }
    }

    /// Точки мест книги. Два прохода: сначала уверенные ответы сами по себе; по ним —
    /// «страны книги» (хотя бы два места и четверть всех) и середина. Потом каждый ответ ещё раз:
    /// в стране книги — плюс 0,1, в чужой — минус 0,15, дальше 3 000 км от середины —
    /// ещё минус 0,15 (кроме стран: их точка — центр, он всегда далеко). Так «Париж» в
    /// книге о Франции — французский, а не техасский. Ниже порога — места на карте нет.
    public static func resolve(_ answers: [String: [Answer]], stems: [String: String] = [:]) -> [String: AtlasResolved] {
        func best(_ key: String, adjust: (AtlasGeocodeHit, Double) -> Double) -> AtlasResolved? {
            var top: AtlasResolved?
            for answer in answers[key] ?? [] {
                for hit in answer.hits {
                    let score = adjust(hit, confidence(hit, query: answer.query, stem: stems[key] ?? key))
                    if score > (top?.confidence ?? -1) {
                        top = AtlasResolved(coordinate: hit.coordinate, label: label(hit), countryCode: hit.countryCode,
                                            kind: kind(hit), confidence: score)
                    }
                }
            }
            return top
        }
        let first = answers.keys.compactMap { key in best(key) { $1 }.map { (key, $0) } }.filter { $0.1.confidence >= threshold }
        var dominant = Set<String>()
        var center: AtlasCoordinate?
        if first.count >= 3 {
            var counts: [String: Int] = [:]
            for (_, place) in first { if let code = place.countryCode { counts[code, default: 0] += 1 } }
            dominant = Set(counts.filter { $0.value >= 2 && Double($0.value) >= Double(first.count) * 0.25 }.keys)
            let latitudes = first.map(\.1.coordinate.latitude).sorted(), longitudes = first.map(\.1.coordinate.longitude).sorted()
            center = AtlasCoordinate(latitude: latitudes[latitudes.count / 2], longitude: longitudes[longitudes.count / 2])
        }
        var result: [String: AtlasResolved] = [:]
        for key in answers.keys {
            let place = best(key) { hit, score in
                var score = score
                if !dominant.isEmpty, let code = hit.countryCode {
                    score += dominant.contains(code) ? 0.1 : -0.15
                }
                if let center, kind(hit) != .country, hit.coordinate.distance(to: center) > 3000 { score -= 0.15 }
                return min(score, 1)
            }
            if let place, place.confidence >= threshold { result[key] = place }
        }
        return result
    }
}

// MARK: - Частота

/// Не больше `maxRequests` запросов за `window` секунд: геокодер Apple сам режет
/// частые запросы, и лучше ждать, чем получать отказы.
public struct AtlasRateLimit: Sendable {
    public let maxRequests: Int
    public let window: TimeInterval
    private var stamps: [Date] = []

    public init(maxRequests: Int = 40, window: TimeInterval = 60) {
        self.maxRequests = max(maxRequests, 1)
        self.window = window
    }

    /// Сколько ждать перед следующим запросом.
    public mutating func delay(now: Date) -> TimeInterval {
        stamps.removeAll { now.timeIntervalSince($0) >= window }
        guard stamps.count >= maxRequests, let oldest = stamps.first else { return 0 }
        return max(0, window - now.timeIntervalSince(oldest))
    }

    public mutating func record(_ date: Date) {
        stamps.append(date)
    }
}

// MARK: - Кэш

/// Ответы геокодера на диске, общие на все книги:
///
///     Caches/atlas/geocode.json — { "версия|язык|запрос": [ответы] }
///
/// Пустой ответ тоже запоминается: «Лысые Горы» не найдутся и в следующий раз,
/// незачем спрашивать снова. Не больше `maxEntries` записей, старые вытесняются.
/// Кэш расходный: потерялся — спросим заново.
public actor AtlasGeocodeCache {
    static let version = 1
    public static let defaultMaxEntries = 5000

    public nonisolated let fileURL: URL
    private let maxEntries: Int
    private var entries: [String: [AtlasGeocodeHit]]?
    private var order: [String] = []
    private var isDirty = false

    private struct Stored: Codable {
        var order: [String]
        var entries: [String: [AtlasGeocodeHit]]
    }

    public init(root: URL? = nil, maxEntries: Int = AtlasGeocodeCache.defaultMaxEntries) {
        let base = root ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("atlas", isDirectory: true)
        fileURL = base.appendingPathComponent("geocode.json")
        self.maxEntries = max(maxEntries, 1)
    }

    public static func key(query: String, language: String?) -> String {
        "\(version)|\((language ?? "").lowercased())|\(query.lowercased())"
    }

    public func hits(_ key: String) -> [AtlasGeocodeHit]? {
        load()[key]
    }

    public func store(_ hits: [AtlasGeocodeHit], for key: String) {
        var all = load()
        order.removeAll { $0 == key }
        order.append(key)
        all[key] = hits
        while all.count > maxEntries, let oldest = order.first {
            order.removeFirst()
            all[oldest] = nil
        }
        entries = all
        isDirty = true
    }

    public func flush() {
        guard isDirty, let entries else { return }
        isDirty = false
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(Stored(order: order, entries: entries)).write(to: fileURL, options: .atomic)
        } catch {
            // Кэш расходный.
        }
    }

    public var count: Int { load().count }

    private func load() -> [String: [AtlasGeocodeHit]] {
        if let entries { return entries }
        let stored = (try? Data(contentsOf: fileURL)).flatMap { try? JSONDecoder().decode(Stored.self, from: $0) }
        let loaded = stored?.entries ?? [:]
        order = (stored?.order ?? []).filter { loaded[$0] != nil }
        entries = loaded
        return loaded
    }
}

// MARK: - Проход по местам

/// Геокодирование мест книги: кэш, частота, остановка без сети. Запросы — по одному,
/// варианты места — пока не нашёлся уверенный ответ.
public actor AtlasGeocodingService {
    public typealias Sleep = @Sendable (TimeInterval) async throws -> Void
    public typealias Clock = @Sendable () -> Date

    private let geocoder: any AtlasGeocoder
    private let cache: AtlasGeocodeCache
    private var limit: AtlasRateLimit
    private let sleep: Sleep
    private let now: Clock
    private let retryDelay: TimeInterval
    /// Сколько раз спросили сеть — для тестов кэша.
    public private(set) var requests = 0

    public init(geocoder: any AtlasGeocoder, cache: AtlasGeocodeCache, limit: AtlasRateLimit = AtlasRateLimit(),
                sleep: @escaping Sleep = { try await Task.sleep(for: .seconds($0)) }, now: @escaping Clock = { Date() },
                retryDelay: TimeInterval = 8) {
        self.retryDelay = retryDelay
        self.geocoder = geocoder
        self.cache = cache
        self.limit = limit
        self.sleep = sleep
        self.now = now
    }

    public struct Outcome: Sendable {
        public var answers: [String: [AtlasGeocodeFilter.Answer]] = [:]
        /// Остановились без сети: что успели — в `answers`, остальное в следующий раз.
        public var isOffline = false
    }

    public func run(
        _ candidates: [AtlasCandidates.Candidate], language: String?,
        progress: (@Sendable (Int, Int) -> Void)? = nil,
        partial: (@Sendable ([String: [AtlasGeocodeFilter.Answer]]) -> Void)? = nil
    ) async throws -> Outcome {
        var outcome = Outcome()
        for (number, candidate) in candidates.enumerated() {
            if Task.isCancelled {
                await cache.flush()
                throw CancellationError()
            }
            var answers: [AtlasGeocodeFilter.Answer] = []
            for query in candidate.queries {
                let hits: [AtlasGeocodeHit]
                let key = AtlasGeocodeCache.key(query: query, language: language)
                if let cached = await cache.hits(key) {
                    hits = cached
                } else if outcome.isOffline {
                    break
                } else {
                    do {
                        hits = try await ask(query, language: language, near: Self.center(outcome.answers))
                        await cache.store(hits, for: key)
                    } catch AtlasGeocodeError.offline {
                        outcome.isOffline = true
                        break
                    }
                }
                answers.append(.init(query: query, hits: hits))
                if hits.contains(where: { AtlasGeocodeFilter.confidence($0, query: query, stem: candidate.key) >= AtlasGeocodeFilter.threshold }) {
                    break
                }
            }
            if !answers.isEmpty { outcome.answers[candidate.key] = answers }
            progress?(number + 1, candidates.count)
            if number % 5 == 4 {
                partial?(outcome.answers)
                await cache.flush()
            }
        }
        await cache.flush()
        return outcome
    }

    /// Один запрос с ожиданием по частоте. «Слишком часто» или сбой сети — подождать
    /// `retryDelay` и ещё раз; второй сбой подряд — сети нет, проход останавливается.
    private func ask(_ query: String, language: String?, near: AtlasCoordinate?) async throws -> [AtlasGeocodeHit] {
        for attempt in 0..<2 {
            let wait = limit.delay(now: now())
            if wait > 0 { try await sleep(wait) }
            limit.record(now())
            requests += 1
            do {
                return try await geocoder.geocode(query, language: language, near: near)
            } catch AtlasGeocodeError.throttled {
                if attempt == 0 { try await sleep(retryDelay) }
            }
        }
        throw AtlasGeocodeError.offline
    }

    /// Середина уверенно найденных мест — подсказка геокодеру, где искать дальше.
    static func center(_ answers: [String: [AtlasGeocodeFilter.Answer]]) -> AtlasCoordinate? {
        let found = AtlasGeocodeFilter.resolve(answers).values
        guard found.count >= 3 else { return nil }
        let latitudes = found.map(\.coordinate.latitude).sorted(), longitudes = found.map(\.coordinate.longitude).sorted()
        return AtlasCoordinate(latitude: latitudes[latitudes.count / 2], longitude: longitudes[longitudes.count / 2])
    }
}

// MARK: - CLGeocoder

/// CLGeocoder живёт, пока ждём ответ; сам по себе он не Sendable.
private final class GeocoderBox: @unchecked Sendable {
    let geocoder = CLGeocoder()
}

/// Геокодер на устройстве: CLGeocoder с языком книги и подсказкой области.
/// Ходит в сеть Apple; сетевая ошибка — `throttled` (служба повторит и решит, что сети нет).
public struct SystemAtlasGeocoder: AtlasGeocoder {
    public init() {}

    public func geocode(_ query: String, language: String?, near: AtlasCoordinate?) async throws -> [AtlasGeocodeHit] {
        let locale = language.map { Locale(identifier: $0) }
        let region = near.map {
            CLCircularRegion(center: CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude),
                             radius: 1_500_000, identifier: "atlas")
        }
        let box = GeocoderBox()
        return try await withCheckedThrowingContinuation { continuation in
            box.geocoder.geocodeAddressString(query, in: region, preferredLocale: locale) { placemarks, error in
                // Держим геокодер до ответа.
                _ = box
                if let error = error as? CLError {
                    switch error.code {
                    case .geocodeFoundNoResult, .geocodeFoundPartialResult, .geocodeCanceled:
                        continuation.resume(returning: [])
                    case .network:
                        // CLGeocoder отвечает «network» и на «слишком часто», и на отсутствие
                        // сети; различает служба: повтор не помог — значит, сети нет.
                        continuation.resume(throwing: AtlasGeocodeError.throttled)
                    default:
                        continuation.resume(returning: [])
                    }
                    return
                }
                if error != nil {
                    continuation.resume(returning: [])
                    return
                }
                let hits = (placemarks ?? []).compactMap { placemark -> AtlasGeocodeHit? in
                    guard let location = placemark.location else { return nil }
                    return AtlasGeocodeHit(
                        name: placemark.name, locality: placemark.locality, subLocality: placemark.subLocality,
                        administrativeArea: placemark.administrativeArea, country: placemark.country,
                        countryCode: placemark.isoCountryCode, water: placemark.inlandWater ?? placemark.ocean,
                        thoroughfare: placemark.thoroughfare, pointsOfInterest: placemark.areasOfInterest ?? [],
                        coordinate: AtlasCoordinate(latitude: location.coordinate.latitude, longitude: location.coordinate.longitude))
                }
                continuation.resume(returning: hits)
            }
        }
    }
}
