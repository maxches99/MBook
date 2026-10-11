import CoreGraphics
import Foundation
import MBookDomain
import MBookLibrary
@testable import MBookReader
@testable import MBookTypeset
import Testing

/// Подделка геокодера: ответы по запросу, счётчик запросов, «нет сети» по желанию.
final class FakeAtlasGeocoder: AtlasGeocoder, @unchecked Sendable {
    private let lock = NSLock()
    private var answers: [String: [AtlasGeocodeHit]]
    private var recorded: [String] = []
    var failure: AtlasGeocodeError?

    init(_ answers: [String: [AtlasGeocodeHit]]) { self.answers = answers }

    var queries: [String] { lock.withLock { recorded } }

    func geocode(_ query: String, language: String?, near: AtlasCoordinate?) async throws -> [AtlasGeocodeHit] {
        let (failure, hits) = lock.withLock { () -> (AtlasGeocodeError?, [AtlasGeocodeHit]) in
            recorded.append(query)
            return (self.failure, answers[query] ?? [])
        }
        if let failure { throw failure }
        return hits
    }
}

/// Часы и сон без ожидания: сон двигает часы.
final class FakeAtlasClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = Date(timeIntervalSince1970: 1_000_000)
    private var slept: [TimeInterval] = []

    var now: Date { lock.withLock { current } }
    var sleeps: [TimeInterval] { lock.withLock { slept } }

    func sleep(_ seconds: TimeInterval) {
        lock.withLock {
            slept.append(seconds)
            current += seconds
        }
    }
}

@Suite("Атлас книги")
struct AtlasTests {
    static func city(_ name: String, country: String, code: String, lat: Double, lon: Double) -> AtlasGeocodeHit {
        AtlasGeocodeHit(name: name, locality: name, administrativeArea: nil, country: country, countryCode: code,
                        coordinate: AtlasCoordinate(latitude: lat, longitude: lon))
    }

    static func entry(_ name: String, spine: Int = 0, offset: Int = 0, count: Int = 5) -> NameIndex.Entry {
        NameIndex.Entry(name: name, stem: BookSearch.stem(name), count: count, firstSpine: spine, firstOffset: offset)
    }

    static func tempRoot() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("atlas-tests-\(UUID().uuidString)", isDirectory: true)
    }

    // MARK: - Кандидаты

    static let russian = """
    Пьер приехал в Москву поздно вечером. Наташа ждала Пьера в Москве.
    — Здравствуй, — сказал Пьер. Утром он уехал из Москвы в Петербург.
    В Петербурге было холодно. Наташа писала ему из Москвы. — Скучаю, — сказала Наташа.
    Пьер вернулся из Петербурга. Москва встретила его снегом. Пьер долго стоял у окна.
    """

    static func scan(_ text: String, spine: Int = 0) -> AtlasScan {
        let names = NameIndex.names(in: [(spine: spine, text: text)])
        var scanner = AtlasScanner(names: names)
        scanner.add(spine: spine, text: text)
        return scanner.finish()
    }

    @Test("Места — после «в», «из»; персонажи — рядом с «сказал»; для геокодера — именительный падеж")
    func candidates() {
        let scan = Self.scan(Self.russian)
        let candidates = AtlasCandidates.select(scan, language: "ru")
        let keys = Set(candidates.map(\.key))
        #expect(keys.contains("москв"))
        #expect(keys.contains("петербург"))
        #expect(!keys.contains { $0.hasPrefix("пьер") }, "Пьер говорит — не место")
        #expect(!keys.contains { $0.hasPrefix("наташ") })
        let moscow = candidates.first { $0.key == "москв" }
        #expect(moscow?.queries.first == "Москва", "«из Москвы» → «Москва», а не «Москве»")
        let characters = AtlasCandidates.characters(scan, places: keys).map(\.name)
        #expect(characters.contains("Пьер"))
        #expect(!characters.contains { $0.hasPrefix("Москв") })
    }

    @Test("Запросы: частая форма не после предлога — первой; догадка по роду, если её нет")
    func queries() {
        var feature = AtlasFeatures()
        feature.forms = ["Парижа": 3, "Париже": 2]
        #expect(AtlasCandidates.queries(entry: Self.entry("Париже"), feature: feature, language: "ru").first == "Париж")
        feature = AtlasFeatures()
        feature.forms = ["Москве": 4]
        #expect(AtlasCandidates.queries(entry: Self.entry("Москве"), feature: feature, language: "ru") == ["Москва", "Москв", "Москве"])
        feature = AtlasFeatures()
        feature.forms = ["London": 5]
        feature.plainForms = ["London": 2]
        #expect(AtlasCandidates.queries(entry: Self.entry("London"), feature: feature, language: "en") == ["London"])
    }

    @Test("Английский: «in», «at», «from» — места; «Mr», «said» — люди; разметчик — голос")
    func english() {
        let text = """
        Elizabeth walked to Netherfield. Mr Darcy was at Netherfield that day. "Indeed," said Elizabeth.
        They travelled from London to Pemberley. In London the season began. Darcy said nothing at Pemberley.
        Elizabeth smiled near Netherfield. Darcy left Pemberley for London. Elizabeth said goodbye.
        """
        let scan = Self.scan(text)
        let keys = Set(AtlasCandidates.select(scan, language: "en").map(\.key))
        #expect(keys.contains("london"))
        #expect(keys.contains("netherfield"))
        #expect(!keys.contains("elizabeth"))
        #expect(!keys.contains("darcy"))
        // Разметчик голосует: «Pemberley» дважды после предлога + голоса «место».
        var feature = AtlasFeatures()
        feature.total = 4
        feature.taggedPlace = 3
        #expect(AtlasCandidates.isPlace(feature))
        feature.person = 2
        #expect(!AtlasCandidates.isPlace(feature), "место не говорит")
    }

    @Test("Разметчик видит абзацы с упоминаниями и не больше бюджета")
    func taggerBudget() {
        let text = "Анна жила в Казани.\nВ Казани шёл дождь.\nАнна уехала из Казани.\nКазань опустела."
        let names = [Self.entry("Казани"), Self.entry("Анна")]
        let calls = Counter()
        var scanner = AtlasScanner(names: names, tagger: { paragraph in
            calls.add()
            let location = (paragraph as NSString).range(of: "Казан").location
            return (location == NSNotFound ? [] : [location], [])
        }, taggingBudget: 25)
        scanner.add(spine: 0, text: text)
        let scan = scanner.finish()
        #expect(calls.value == 2, "бюджет 25 знаков — два абзаца")
        #expect(scan.features[0].taggedPlace == 2)
        #expect(scan.features[0].locative == 3)
        #expect(scan.mentions.map(\.paragraph) == [0, 0, 1, 2, 2, 3])
    }

    final class Counter: @unchecked Sendable {
        private(set) var value = 0
        func add() { value += 1 }
    }

    // MARK: - Отбор ответов геокодера

    @Test("«Москва» — город, а не кафе в Бруклине; одно кафе — отсечено")
    func filterPointsOfInterest() {
        let cafe = AtlasGeocodeHit(name: "Москва", locality: "Нью-Йорк", subLocality: "Бруклин", administrativeArea: "Нью-Йорк",
                                   country: "США", countryCode: "US", thoroughfare: "Брайтон-Бич-авеню",
                                   pointsOfInterest: ["Москва"], coordinate: AtlasCoordinate(latitude: 40.57, longitude: -73.96))
        let city = Self.city("Москва", country: "Россия", code: "RU", lat: 55.75, lon: 37.62)
        let both = AtlasGeocodeFilter.resolve(["москв": [.init(query: "Москва", hits: [cafe, city])]])
        #expect(both["москв"]?.countryCode == "RU")
        #expect(both["москв"]?.kind == .city)
        let onlyCafe = AtlasGeocodeFilter.resolve(["москв": [.init(query: "Москва", hits: [cafe])]])
        #expect(onlyCafe["москв"] == nil, "низкоуверенное не показываем")
        let street = AtlasGeocodeHit(name: "улица Москва", thoroughfare: "улица Москва", coordinate: AtlasCoordinate(latitude: 1, longitude: 1))
        #expect(AtlasGeocodeFilter.kind(street) == .address)
        #expect(AtlasGeocodeFilter.confidence(street, query: "Москва", stem: "москв") < AtlasGeocodeFilter.threshold)
    }

    @Test("Страна книги решает спорное: Париж — во Франции, если остальные места французские")
    func filterDominantCountry() {
        let texas = Self.city("Paris", country: "United States", code: "US", lat: 33.66, lon: -95.55)
        let france = Self.city("Paris", country: "France", code: "FR", lat: 48.86, lon: 2.35)
        let answers: [String: [AtlasGeocodeFilter.Answer]] = [
            "paris": [.init(query: "Paris", hits: [texas, france])],
            "lyon": [.init(query: "Lyon", hits: [Self.city("Lyon", country: "France", code: "FR", lat: 45.76, lon: 4.83)])],
            "marseille": [.init(query: "Marseille", hits: [Self.city("Marseille", country: "France", code: "FR", lat: 43.3, lon: 5.37)])],
            "rouen": [.init(query: "Rouen", hits: [Self.city("Rouen", country: "France", code: "FR", lat: 49.44, lon: 1.1)])],
        ]
        let resolved = AtlasGeocodeFilter.resolve(answers)
        #expect(resolved["paris"]?.countryCode == "FR")
        #expect(resolved.count == 4)
        // Чужое название не совпало с местом — ниже порога.
        let other = AtlasGeocodeFilter.resolve(["mordor": [.init(query: "Mordor", hits: [Self.city("Mordano", country: "Italia", code: "IT", lat: 44, lon: 11)])]])
        #expect(other.isEmpty)
    }

    // MARK: - Частота и кэш

    @Test("Ограничение частоты: третий запрос в окне ждёт, пока выйдет первый")
    func rateLimit() {
        var limit = AtlasRateLimit(maxRequests: 2, window: 60)
        let start = Date(timeIntervalSince1970: 0)
        #expect(limit.delay(now: start) == 0)
        limit.record(start)
        limit.record(start + 10)
        #expect(limit.delay(now: start + 20) == 40)
        #expect(limit.delay(now: start + 60) == 0, "первый вышел из окна")
    }

    @Test("Кэш ответов: на диске между запусками, пустой ответ тоже, старые вытесняются")
    func cache() async {
        let root = Self.tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = AtlasGeocodeCache(root: root, maxEntries: 2)
        let moscow = Self.city("Москва", country: "Россия", code: "RU", lat: 55.75, lon: 37.62)
        await cache.store([moscow], for: AtlasGeocodeCache.key(query: "Москва", language: "ru"))
        await cache.store([], for: AtlasGeocodeCache.key(query: "Лысые Горы", language: "ru"))
        await cache.flush()
        let reopened = AtlasGeocodeCache(root: root, maxEntries: 2)
        #expect(await reopened.hits(AtlasGeocodeCache.key(query: "москва", language: "RU")) == [moscow], "ключ без регистра")
        #expect(await reopened.hits(AtlasGeocodeCache.key(query: "Лысые Горы", language: "ru")) == [])
        #expect(await reopened.hits(AtlasGeocodeCache.key(query: "Москва", language: "en")) == nil, "язык — часть ключа")
        await reopened.store([], for: "третий")
        #expect(await reopened.count == 2)
        #expect(await reopened.hits(AtlasGeocodeCache.key(query: "Москва", language: "ru")) == nil, "самый старый вытеснен")
    }

    static let moscowCandidate = AtlasCandidates.Candidate(key: "москв", name: "Москве", queries: ["Москва", "Москве"], score: 1)
    static let hillsCandidate = AtlasCandidates.Candidate(key: "лысогорск", name: "Лысые", queries: ["Лысые Горы", "Лысые"], score: 1)

    @Test("Проход: уверенный ответ — дальше варианты не спрашиваем; второй прогон — из кэша, ноль запросов")
    func serviceCaches() async throws {
        let root = Self.tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let geocoder = FakeAtlasGeocoder(["Москва": [Self.city("Москва", country: "Россия", code: "RU", lat: 55.75, lon: 37.62)]])
        let clock = FakeAtlasClock()
        func service() -> AtlasGeocodingService {
            AtlasGeocodingService(geocoder: geocoder, cache: AtlasGeocodeCache(root: root), sleep: { clock.sleep($0) }, now: { clock.now })
        }
        let first = try await service().run([Self.moscowCandidate, Self.hillsCandidate], language: "ru")
        #expect(geocoder.queries == ["Москва", "Лысые Горы", "Лысые"])
        #expect(first.answers["москв"]?.count == 1)
        #expect(AtlasGeocodeFilter.resolve(first.answers)["москв"] != nil)
        #expect(AtlasGeocodeFilter.resolve(first.answers)["лысогорск"] == nil)
        let again = service()
        let second = try await again.run([Self.moscowCandidate, Self.hillsCandidate], language: "ru")
        #expect(await again.requests == 0)
        #expect(geocoder.queries.count == 3)
        #expect(second.answers.keys.sorted() == first.answers.keys.sorted())
    }

    @Test("Проход ждёт по частоте; без сети — останавливается, найденное остаётся")
    func serviceLimitsAndOffline() async throws {
        let root = Self.tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = FakeAtlasClock()
        let geocoder = FakeAtlasGeocoder([:])
        let service = AtlasGeocodingService(geocoder: geocoder, cache: AtlasGeocodeCache(root: root),
                                            limit: AtlasRateLimit(maxRequests: 2, window: 60),
                                            sleep: { clock.sleep($0) }, now: { clock.now })
        let candidates = (0..<3).map { AtlasCandidates.Candidate(key: "k\($0)", name: "N\($0)", queries: ["N\($0)"], score: 1) }
        _ = try await service.run(candidates, language: "en")
        #expect(clock.sleeps == [60], "третий запрос — после окна")

        let offline = FakeAtlasGeocoder([:])
        offline.failure = .throttled
        let stopping = AtlasGeocodingService(geocoder: offline, cache: AtlasGeocodeCache(root: Self.tempRoot()),
                                             sleep: { clock.sleep($0) }, now: { clock.now }, retryDelay: 5)
        let outcome = try await stopping.run(candidates, language: "en")
        #expect(outcome.isOffline)
        #expect(offline.queries == ["N0", "N0"], "повтор один раз, дальше не ходим")
        #expect(outcome.answers.isEmpty)
    }

    // MARK: - Маршрут и спойлеры

    /// Пьер (0), Москва (1), Петербург (2): упоминания по порядку.
    static func mention(_ entry: Int, _ spine: Int, _ offset: Int, paragraph: Int) -> AtlasMention {
        AtlasMention(entry: entry, position: AtlasPosition(spine: spine, offset: offset), length: 5, paragraph: paragraph)
    }

    static let mentions: [AtlasMention] = [
        mention(0, 0, 10, paragraph: 0), mention(1, 0, 30, paragraph: 0), // Пьер в Москве
        mention(1, 0, 2000, paragraph: 5), // Москва без Пьера — не встреча
        mention(0, 1, 50, paragraph: 0), mention(1, 1, 90, paragraph: 0), // снова в Москве — та же остановка
        mention(0, 2, 100, paragraph: 1), mention(2, 2, 300, paragraph: 2), // соседний абзац, 200 знаков — встреча
        mention(2, 3, 5000, paragraph: 9), mention(0, 3, 10, paragraph: 0), // далеко — нет
        mention(0, 4, 10, paragraph: 0), mention(1, 4, 20, paragraph: 0), // вернулся в Москву
    ]
    static let placeEntries = [1: "москв", 2: "петербург"]

    @Test("Маршрут: соседство в абзаце или в окне, подряд одно место — одна остановка, по порядку текста")
    func route() {
        let visits = AtlasRoute.visits(mentions: Self.mentions, character: 0, places: Self.placeEntries)
        let stops = AtlasRoute.stops(visits)
        #expect(stops.map(\.place) == ["москв", "петербург", "москв"])
        #expect(stops[0].spines == [0, 1])
        #expect(stops[0].visits == 2)
        #expect(stops[0].position == AtlasPosition(spine: 0, offset: 30))
        #expect(stops[2].position.spine == 4)
    }

    @Test("Порог спойлеров: маршрут и места — до границы включительно, глава после границы не видна")
    func gate() {
        let visits = AtlasRoute.visits(mentions: Self.mentions, character: 0, places: Self.placeEntries)
        let all: Set<String> = ["москв", "петербург"]
        let early = AtlasGate.route(visits, visiblePlaces: all, limit: AtlasPosition(spine: 0, offset: 30))
        #expect(early.map(\.place) == ["москв"])
        #expect(early[0].spines == [0], "остановка не несёт главу 1, до неё не дочитали")
        let middle = AtlasGate.route(visits, visiblePlaces: ["москв"], limit: AtlasPosition(spine: 4, offset: 100))
        #expect(middle.map(\.place) == ["москв"], "Петербург не встречен — его отрезка нет, Москва подряд сливается")
        #expect(AtlasGate.route(visits, visiblePlaces: all, limit: nil).count == 3, "«показать всё»")

        let places = [AtlasPlace(key: "москв", name: "Москва", first: AtlasPosition(spine: 0, offset: 30), count: 3),
                      AtlasPlace(key: "петербург", name: "Петербург", first: AtlasPosition(spine: 2, offset: 300), count: 2)]
        #expect(AtlasGate.places(places, limit: AtlasPosition(spine: 2, offset: 299)).map(\.key) == ["москв"])
        #expect(AtlasGate.places(places, limit: AtlasPosition(spine: 2, offset: 300)).count == 2, "граница включительно")
        #expect(AtlasGate.mentions(Self.mentions, limit: AtlasPosition(spine: 0, offset: 30)).count == 2)
    }

    @Test("Граница — самое дальнее место: вернулись назад — уже виденное не прячется")
    func reached() {
        let far = AtlasPosition(spine: 5, offset: 10), near = AtlasPosition(spine: 2, offset: 900)
        #expect(AtlasGate.reached(stored: far, current: near) == far)
        #expect(AtlasGate.reached(stored: near, current: far) == far)
        #expect(AtlasGate.reached(stored: nil, current: near) == near)
        #expect(AtlasGate.reached(stored: nil, current: nil) == nil)
    }

    @Test("Схема: переходы между разными местами подряд, в окне главы или через главу; до границы")
    func transitions() {
        let edges = AtlasTransitions.edges(mentions: Self.mentions, places: Self.placeEntries, limit: nil)
        // Москва(1:90) → Петербург(2:300) — следующая глава; Петербург(3:5000) → Москва(4:20) — следующая.
        #expect(edges.count == 1)
        #expect(edges.first?.from == "москв")
        #expect(edges.first?.to == "петербург")
        #expect(edges.first?.weight == 2)
        #expect(AtlasTransitions.edges(mentions: Self.mentions, places: Self.placeEntries, limit: AtlasPosition(spine: 2, offset: 299)).isEmpty)
    }

    // MARK: - Рисунок-карта

    @Test("Рисунок-карта: подпись «Карта», alt «Map», широкий рисунок в начале; обложка и «картина» — нет")
    func mapImage() {
        func image(_ id: String, alt: String? = nil, size: CGSize? = nil) -> DocumentNode {
            .image(ResourceRef(id), alt: alt, intrinsicSize: size)
        }
        let cover = DocumentNode.block(.section(id: nil), attrs: .none, children: [image("cover.jpg", size: CGSize(width: 1600, height: 900))])
        let front = DocumentNode.block(.section(id: nil), attrs: .none, children: [
            image("ornament.png", size: CGSize(width: 300, height: 100)),
            image("wide.jpg", size: CGSize(width: 1800, height: 1200)),
        ])
        let figure = DocumentNode.block(.figure, attrs: .none, children: [
            image("middle-earth.jpg"),
            .block(.paragraph, attrs: .none, children: [.text("Карта Средиземья")]),
        ])
        let painting = DocumentNode.block(.figure, attrs: .none, children: [
            image("painting.jpg"), .block(.paragraph, attrs: .none, children: [.text("Картина в гостиной")]),
        ])
        let chapter = DocumentNode.block(.section(id: nil), attrs: .none, children: [figure, painting, image("shire.png", alt: "Map of the Shire")])
        let found = AtlasMapImage.find(in: [(0, "Обложка", cover), (1, "Об авторе", front), (12, "Глава 10", chapter)])
        #expect(found.map(\.resource) == ["middle-earth.jpg", "shire.png", "wide.jpg"])
        #expect(found.first?.caption == "Карта Средиземья")
        let titled = AtlasMapImage.find(in: [(20, "Карты", .block(.section(id: nil), attrs: .none, children: [image("a.png")]))])
        #expect(titled.first?.score == 2)
    }

    // MARK: - Правки и места

    @Test("Правки: ручная точка поверх найденной, скрытое убрано, добавленное — место; файл у книги")
    func edits() async throws {
        let names = [Self.entry("Москва", spine: 0, offset: 5), Self.entry("Пьер"), Self.entry("Лысогорск", spine: 3, offset: 0)]
        var edits = AtlasEdits()
        edits.pins["москв"] = AtlasCoordinate(latitude: 55, longitude: 37)
        edits.added.insert("лысогорск")
        edits.imagePoints["лысогорск"] = AtlasImagePoint(x: 1.4, y: 0.2)
        edits.reached = AtlasPosition(spine: 2, offset: 0)
        let found = AtlasResolved(coordinate: AtlasCoordinate(latitude: 40, longitude: -73), label: "Бруклин", countryCode: "US", kind: .poi, confidence: 0.7)
        var places = AtlasPlace.make(candidates: ["москв", "нет-такого"], names: names, resolved: ["москв": found], edits: edits)
        #expect(places.map(\.key) == ["москв", "лысогорск"])
        #expect(places[0].coordinate == AtlasCoordinate(latitude: 55, longitude: 37))
        #expect(places[0].isManual)
        #expect(places[0].label == nil)
        #expect(places[1].imagePoint == AtlasImagePoint(x: 1, y: 0.2), "точка на рисунке — в его пределах")
        #expect(AtlasPlace.isMostlyFictional(places))
        edits.hidden.insert("москв")
        places = AtlasPlace.make(candidates: ["москв"], names: names, resolved: ["москв": found], edits: edits)
        #expect(places.map(\.key) == ["лысогорск"])
        edits.reset("москв")
        #expect(edits.pins["москв"] == nil && !edits.hidden.contains("москв"))

        let root = Self.tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LibraryStore(root: root)
        let book = UUID()
        await store.saveAtlasData(edits.encoded(), for: book)
        #expect(AtlasEdits.decode(await store.atlasData(for: book)) == edits)
        await store.saveAtlasData(nil, for: book)
        #expect(await store.atlasData(for: book) == nil)
        #expect(AtlasEdits.decode(Data("мусор".utf8)) == AtlasEdits())
    }

    @Test("Строчка упоминания: по словам, без соседнего абзаца, подсветка на имени")
    func snippet() {
        let text = "Первый абзац о другом.\nУтром Пьер уехал из Москвы в деревню, где его никто не ждал.\nДальше." as NSString
        let offset = text.range(of: "Москвы").location
        let snippet = AtlasSnippet.make(text: text, offset: offset, length: 6, radius: 20)
        #expect((snippet.text as NSString).substring(with: snippet.highlight) == "Москвы")
        #expect(!snippet.text.contains("абзац"))
        #expect(!snippet.text.contains("Дальше"))
        #expect(snippet.text.hasSuffix("…"))
    }
}
