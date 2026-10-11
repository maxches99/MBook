import Foundation
import Testing
@testable import MBookOPDS
@testable import MBookUpdates

/// Подменный сайт для проверок исправности и подписки на набор правил: ответ по
/// пути — код, тело, заголовки или сетевая ошибка. Свой, чтобы не делить
/// состояние с `ComicSiteStub` соседних наборов.
final class RulesSiteStub: URLProtocol, @unchecked Sendable {
    enum Reply {
        case page(Int, String, [String: String])
        case failure(URLError.Code)
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var routes: [String: Reply] = [:]
    nonisolated(unsafe) private static var seen: [URLRequest] = []

    /// Пути у наборов разные, а идут они параллельно: ответы дополняются, а не
    /// заменяются целиком.
    static func reset(_ newRoutes: [String: Reply]) {
        lock.withLock { routes.merge(newRoutes) { $1 } }
    }

    static var requests: [URLRequest] { lock.withLock { seen } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        let reply = Self.lock.withLock {
            Self.seen.append(request)
            return Self.routes[url.path()]
        }
        switch reply ?? .page(404, "", [:]) {
        case .failure(let code):
            client?.urlProtocol(self, didFailWithError: URLError(code))
        case .page(let status, let body, let headers):
            var fields = headers
            fields["Content-Type"] = fields["Content-Type"] ?? "text/html; charset=utf-8"
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: fields)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
    }
    override func stopLoading() {}

    static var configuration: URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RulesSiteStub.self]
        return configuration
    }
}

@Suite("Обмен правилами и подписка на набор", .serialized)
struct RuleExchangeTests {
    /// Правила из примера RULE-SOURCES.md с версией и датой.
    static func rules(version: Int? = nil, updated: String? = nil, title: String = "Пример") -> RuleSource {
        var rules = RuleSourceTests.rules
        rules.version = version
        rules.updated = updated
        rules.title = title
        return rules
    }

    static func json(_ value: some Encodable) -> String {
        String(decoding: try! RuleSourceStore.encode(value), as: UTF8.self)
    }

    // MARK: - Файл .mbookrules

    @Test func singleRulesFileIsAPackage() throws {
        let package = try RuleSourcePackage.parse(Data(RuleSourceTests.rulesJSON.utf8))
        #expect(package.entries.count == 1)
        #expect(package.sources.map(\.id) == ["example"])
        #expect(package.entries[0].problem == nil)
    }

    @Test func setKeepsGoodRulesAndShowsBroken() throws {
        var broken = Self.rules()
        broken.id = "broken"
        broken.series.title = Extract(css: "h1[")
        let text = """
        {"mbookrules": 1, "title": "Набор Пети", "updated": "2026-10-01", "sources": [
          \(Self.json(Self.rules(version: 2))),
          \(Self.json(broken)),
          {"id": "no-base", "title": "Без адреса", "series": {}, "chapter": {"pages": "img@src"}}
        ]}
        """
        let package = try RuleSourcePackage.parse(Data(text.utf8))
        #expect(package.title == "Набор Пети")
        #expect(package.entries.count == 3)
        #expect(package.sources.map(\.id) == ["example"])
        #expect(package.sources.first?.version == 2)
        // Селектор с ошибкой: правила разобрались, но не проходят проверку.
        #expect(package.entries[1].rules != nil)
        #expect(package.entries[1].problem != nil)
        // Нет обязательного ключа: видно, какого.
        #expect(package.entries[2].rules == nil)
        #expect(package.entries[2].label == "Без адреса")
        #expect(package.entries[2].problem?.contains("baseURL") == true)
    }

    @Test func arrayOfRulesAndRoundTrip() throws {
        var second = Self.rules()
        second.id = "second"
        let data = try RuleSourcePackage.encode([Self.rules(version: 3, updated: "2026-10-10"), second], title: "Два")
        let package = try RuleSourcePackage.parse(data)
        #expect(package.title == "Два")
        #expect(package.sources.map(\.id) == ["example", "second"])
        #expect(package.sources[0].version == 3)
        #expect(package.sources[0].updated == "2026-10-10")

        let array = "[\(Self.json(Self.rules())), \(Self.json(second))]"
        #expect(try RuleSourcePackage.parse(Data(array.utf8)).sources.count == 2)

        let file = try RuleSourcePackage.write([Self.rules()])
        #expect(file.pathExtension == "mbookrules")
        #expect(RuleSourcePackage.isPackage(file))
        #expect(try RuleSourcePackage.parse(Data(contentsOf: file)).sources.first == Self.rules())
    }

    @Test func notRulesAndNewerFormat() {
        #expect(throws: RuleSourcePackage.Failure.notRules) { try RuleSourcePackage.parse(Data("<html>".utf8)) }
        #expect(throws: RuleSourcePackage.Failure.notRules) { try RuleSourcePackage.parse(Data(#"{"a": 1}"#.utf8)) }
        #expect(throws: RuleSourcePackage.Failure.notRules) { try RuleSourcePackage.parse(Data(#"{"sources": []}"#.utf8)) }
        #expect(throws: RuleSourcePackage.Failure.newerFormat(9)) {
            try RuleSourcePackage.parse(Data(#"{"mbookrules": 9, "sources": [{}]}"#.utf8))
        }
    }

    @Test func requestHostsAndFingerprint() {
        let rules = Self.rules()
        // Сайт и хост картинок из приставки `//img.comics.example/pages/`.
        #expect(rules.requestHosts == ["comics.example", "img.comics.example"])
        #expect(rules.fingerprint == Self.rules().fingerprint)
        var edited = rules
        edited.requestDelay = 2
        #expect(edited.fingerprint != rules.fingerprint)
    }

    @Test func newerByVersionThenDate() {
        #expect(Self.rules(version: 3).isNewer(than: Self.rules(version: 2)))
        #expect(!Self.rules(version: 2).isNewer(than: Self.rules(version: 3)))
        #expect(Self.rules(version: 2, updated: "2026-10-10").isNewer(than: Self.rules(version: 2, updated: "2026-10-01")))
        #expect(Self.rules(updated: "2026-10-10T12:00:00Z").isNewer(than: Self.rules(updated: "2026-10-09")))
        #expect(!Self.rules().isNewer(than: Self.rules()))
    }

    @Test func importConflictsReplaceKeepBothSkip() {
        let existing = [Self.rules(title: "Мой пример")]
        let incoming = Self.rules(version: 2)
        #expect(RuleImport.defaultResolution(for: incoming, existing: existing) == .replace)
        #expect(RuleImport.defaultResolution(for: existing[0], existing: existing) == .skip)
        #expect(RuleImport.defaultResolution(for: incoming, existing: []) == .add)

        #expect(RuleImport.resolve([(incoming, .replace)], existing: existing).map(\.id) == ["example"])
        #expect(RuleImport.resolve([(incoming, .skip)], existing: existing).isEmpty)
        let both = RuleImport.resolve([(incoming, .keepBoth)], existing: existing + [{ var r = Self.rules(); r.id = "example-2"; return r }()])
        #expect(both.map(\.id) == ["example-3"])
        #expect(both.first?.title == "Пример (3)")
    }

    // MARK: - Подписка на набор

    static func package(_ sources: [RuleSource]) -> RuleSourcePackage {
        try! RuleSourcePackage.parse(RuleSourcePackage.encode(sources, title: "Набор"))
    }

    @Test func subscriptionAddsAndUpdatesUntouchedSources() {
        var subscription = RuleSubscription(url: URL(string: "https://rules.example/set.json")!, title: "?")
        let v1 = Self.rules(version: 1)
        var changes = subscription.absorb(Self.package([v1]), local: [])
        #expect(changes.save == [v1])
        #expect(changes.added == ["Пример"])
        #expect(subscription.title == "Набор")

        // Ничего не поменялось — ничего не делаем.
        changes = subscription.absorb(Self.package([v1]), local: [v1])
        #expect(changes.isEmpty)

        // Вышла версия 2, а вы правила не трогали — заменяются сами.
        let v2 = Self.rules(version: 2, title: "Пример 2")
        changes = subscription.absorb(Self.package([v2]), local: [v1])
        #expect(changes.save == [v2])
        #expect(changes.updated == ["Пример 2"])
        #expect(changes.pending.isEmpty)
    }

    @Test func locallyEditedRulesAreNotOverwritten() {
        var subscription = RuleSubscription(url: URL(string: "https://rules.example/set.json")!, title: "Набор")
        let v1 = Self.rules(version: 1)
        _ = subscription.absorb(Self.package([v1]), local: [])
        var mine = v1
        mine.requestDelay = 3

        let v2 = Self.rules(version: 2)
        var changes = subscription.absorb(Self.package([v2]), local: [mine])
        #expect(changes.save.isEmpty)
        #expect(changes.pending == ["Пример"])
        #expect(subscription.pending(for: "example") == v2)

        // Тот же набор ещё раз — второй раз не предлагается.
        changes = subscription.absorb(Self.package([v2]), local: [mine])
        #expect(changes.isEmpty)

        // «Оставить мои»: эта версия больше не предлагается, следующая — да.
        subscription.decline("example")
        #expect(subscription.pending(for: "example") == nil)
        #expect(subscription.absorb(Self.package([v2]), local: [mine]).isEmpty)
        let v3 = Self.rules(version: 3)
        changes = subscription.absorb(Self.package([v3]), local: [mine])
        #expect(changes.pending == ["Пример"])
        #expect(changes.save.isEmpty)

        // «Применить»: источник снова следует набору, и v4 ляжет сама.
        #expect(subscription.accept("example") == v3)
        let v4 = Self.rules(version: 4)
        changes = subscription.absorb(Self.package([v4]), local: [v3])
        #expect(changes.save == [v4])
    }

    @Test func deletedOwnAndOlderRules() {
        var subscription = RuleSubscription(url: URL(string: "https://rules.example/set.json")!, title: "Набор")
        let v2 = Self.rules(version: 2)
        _ = subscription.absorb(Self.package([v2]), local: [])
        // Удалили источник — набор его не возвращает.
        #expect(subscription.absorb(Self.package([Self.rules(version: 3)]), local: []).isEmpty)

        // Откат версии в наборе — пропускается.
        var other = RuleSubscription(url: URL(string: "https://rules.example/set.json")!, title: "Набор")
        _ = other.absorb(Self.package([v2]), local: [])
        #expect(other.absorb(Self.package([Self.rules(version: 1)]), local: [v2]).isEmpty)

        // Свой источник с тем же id: не заменяется, обновление ждёт решения.
        var foreign = RuleSubscription(url: URL(string: "https://rules.example/set.json")!, title: "Набор")
        var own = Self.rules()
        own.title = "Мой"
        let changes = foreign.absorb(Self.package([v2]), local: [own])
        #expect(changes.save.isEmpty)
        #expect(changes.pending == ["Пример"])
        // Свой источник, совпадающий с набором байт в байт, просто становится «из набора».
        var same = RuleSubscription(url: URL(string: "https://rules.example/set.json")!, title: "Набор")
        #expect(same.absorb(Self.package([v2]), local: [v2]).isEmpty)
        #expect(same.origins["example"]?.fingerprint == v2.fingerprint)
    }

    @Test func brokenRulesInSetChangeNothing() throws {
        var subscription = RuleSubscription(url: URL(string: "https://rules.example/set.json")!, title: "Набор")
        let v1 = Self.rules(version: 1)
        _ = subscription.absorb(Self.package([v1]), local: [])
        var broken = Self.rules(version: 2)
        broken.chapter.pages = Extract(regex: "(")
        let changes = subscription.absorb(try RuleSourcePackage.parse(RuleSourcePackage.encode([broken])), local: [v1])
        #expect(changes.save.isEmpty)
        #expect(changes.invalid == ["Пример"])
    }

    @Test func subscriptionClientHTTPSOnlyAndConditional() async throws {
        let body = String(decoding: try RuleSourcePackage.encode([Self.rules(version: 5)], title: "Набор"), as: UTF8.self)
        RulesSiteStub.reset([
            "/set.json": .page(200, body, ["ETag": "\"v5\"", "Content-Type": "application/json"]),
            "/same.json": .page(304, "", [:]),
        ])
        let client = RuleSubscriptionClient(configuration: RulesSiteStub.configuration)
        await #expect(throws: RuleSourcePackage.Failure.insecure) {
            _ = try await client.fetch(URL(string: "http://rules.example/set.json")!)
        }
        guard case .package(let package, let etag, _) = try await client.fetch(URL(string: "https://rules.example/set.json")!) else {
            Issue.record("ждали набор")
            return
        }
        #expect(package.sources.first?.version == 5)
        #expect(etag == "\"v5\"")

        guard case .notModified = try await client.fetch(URL(string: "https://rules.example/same.json")!, etag: "\"v5\"") else {
            Issue.record("ждали 304")
            return
        }
        let conditional = RulesSiteStub.requests.last { $0.url?.path() == "/same.json" }
        #expect(conditional?.value(forHTTPHeaderField: "If-None-Match") == "\"v5\"")
    }

    @Test func subscriptionStoreRoundTrip() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rule-subs-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        var subscription = RuleSubscription(url: URL(string: "https://rules.example/set.json")!, title: "Набор")
        _ = subscription.absorb(Self.package([Self.rules(version: 1)]), local: [])
        var mine = Self.rules(version: 1)
        mine.requestDelay = 1
        _ = subscription.absorb(Self.package([Self.rules(version: 2)]), local: [mine])
        try await RuleSubscriptionStore(root: root).save(subscription)
        let loaded = await RuleSubscriptionStore(root: root).all()
        // Даты в файле — с точностью до секунды, поэтому сравниваем без них.
        #expect(loaded.map(\.id) == [subscription.id])
        #expect(loaded.first?.origins == subscription.origins)
        #expect(loaded.first?.pending(for: "example")?.version == 2)
    }
}

@Suite("Исправность источников по правилам", .serialized)
struct RuleSourceHealthTests {
    static let listPage = """
    <html><body>
    <div class="card"><h3><a href="/series/1-alpha.html">Альфа</a></h3></div>
    </body></html>
    """

    static let monday = Date(timeIntervalSince1970: 1_791_000_000)

    @Test func offlineIsNotBreakage() {
        var health = RuleSourceHealth()
        for _ in 0..<5 { health.record(.offline, at: Self.monday) }
        health.record(.browserCheck, at: Self.monday)
        #expect(health.failures == 0)
        #expect(!health.isBroken)
        // Срок не сдвинулся — проверка повторится, как только появится сеть.
        #expect(health.checkedAt == nil)
        #expect(health.isDue(now: Self.monday))
    }

    @Test func brokenAfterThresholdInARowSince() {
        var health = RuleSourceHealth()
        let days = (0..<4).map { Self.monday.addingTimeInterval(Double($0) * 86_400) }
        health.record(.empty, at: days[0])
        health.record(.offline, at: days[1])
        health.record(.http(500), at: days[1])
        #expect(!health.isBroken)
        health.record(.invalidRules("css"), at: days[2])
        #expect(health.isBroken)
        #expect(health.failingSince == days[0])
        #expect(health.lastError?.contains("css") == true)

        // Удача обнуляет счёт; одна неудача после неё ещё не поломка.
        health.record(.ok(12), at: days[3])
        #expect(!health.isBroken)
        #expect(health.failingSince == nil)
        health.record(.empty, at: days[3])
        #expect(health.failures == 1)
        #expect(health.failingSince == days[3])
    }

    @Test func oncePerDay() {
        var health = RuleSourceHealth()
        #expect(health.isDue(now: Self.monday))
        health.record(.ok(3), at: Self.monday)
        #expect(!health.isDue(now: Self.monday.addingTimeInterval(23 * 3600)))
        #expect(health.isDue(now: Self.monday.addingTimeInterval(24 * 3600)))
    }

    @Test func classifyErrors() {
        #expect(RuleSourceProbe.classify(URLError(.notConnectedToInternet)) == .offline)
        #expect(RuleSourceProbe.classify(URLError(.timedOut)) == .offline)
        #expect(RuleSourceProbe.classify(URLError(.networkConnectionLost)) == .offline)
        #expect(RuleSourceProbe.classify(URLError(.cannotFindHost)).isFailure)
        #expect(RuleSourceProbe.classify(RuleSourceClient.Failure.http(503)) == .http(503))
        #expect(RuleSourceProbe.classify(RuleSourceClient.Failure.browserCheck(URL(string: "https://a.example")!)) == .browserCheck)
    }

    @Test func probeOnStubSite() async {
        var rules = RuleSourceTests.rules
        rules.encoding = nil
        let client = { RuleSourceClient(rules: rules, configuration: RulesSiteStub.configuration) }

        RulesSiteStub.reset(["/page/1/": .page(200, Self.listPage, [:])])
        #expect(await RuleSourceProbe.run(rules, client: client()) == .ok(1))

        RulesSiteStub.reset(["/page/1/": .page(200, "<html><body>Новый дизайн</body></html>", [:])])
        #expect(await RuleSourceProbe.run(rules, client: client()) == .empty)

        RulesSiteStub.reset(["/page/1/": .page(500, "<p>oops</p>", [:])])
        #expect(await RuleSourceProbe.run(rules, client: client()) == .http(500))

        RulesSiteStub.reset(["/page/1/": .failure(.notConnectedToInternet)])
        #expect(await RuleSourceProbe.run(rules, client: client()) == .offline)

        var broken = rules
        broken.latest?.item = "div["
        guard case .invalidRules = await RuleSourceProbe.run(broken, client: client()) else {
            Issue.record("ждали ошибку правил")
            return
        }
        var noLatest = rules
        noLatest.latest = nil
        #expect(await RuleSourceProbe.run(noLatest, client: client()) == .noLatest)
    }

    @Test func healthStorePersists() async {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rule-health-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = RuleSourceHealthStore(root: root)
        for _ in 0..<3 { await store.record(.empty, for: "example", at: Self.monday) }
        #expect(await RuleSourceHealthStore(root: root).health("example").isBroken)
        await store.reset("example")
        #expect(await RuleSourceHealthStore(root: root).health("example").failures == 0)
    }
}

@Suite("Подписка на серию и прочитанные главы")
struct RuleSeriesTests {
    static func chapters(_ numbers: ClosedRange<Int>) -> [RuleSourceChapter] {
        numbers.map { RuleSourceChapter(title: "Глава \($0)", url: URL(string: "https://comics.example/read/1/\($0)/")!) }
    }

    @Test func newChaptersAreCounted() {
        var subscription = RuleSeriesSubscription(
            sourceID: "example", seriesURL: URL(string: "https://comics.example/series/1")!, title: "Альфа",
            chapters: Self.chapters(1...3)
        )
        #expect(subscription.absorb(Self.chapters(1...3)).isEmpty)

        let fresh = subscription.absorb(Self.chapters(1...5))
        #expect(fresh.map(\.title) == ["Глава 4", "Глава 5"])
        #expect(fresh.map(\.number) == [4, 5])
        #expect(subscription.newChapters.count == 2)
        // Те же новые второй раз не считаются; ещё одна — прибавляется.
        #expect(subscription.absorb(Self.chapters(1...5)).isEmpty)
        #expect(subscription.absorb(Self.chapters(1...6)).count == 1)
        #expect(subscription.newChapters.count == 3)

        subscription.markSeen()
        #expect(subscription.newChapters.isEmpty)
        #expect(subscription.absorb(Self.chapters(1...6)).isEmpty)
    }

    @Test func sameChapterWithOtherSpellingIsNotNew() {
        var subscription = RuleSeriesSubscription(
            sourceID: "example", seriesURL: URL(string: "https://comics.example/series/1")!, title: "Альфа",
            chapters: Self.chapters(1...2)
        )
        let respelled = [
            RuleSourceChapter(title: "Глава 1", url: URL(string: "https://COMICS.example/read/1/1#top")!),
            RuleSourceChapter(title: "Глава 2", url: URL(string: "https://comics.example:443/read/1/2")!),
        ]
        #expect(subscription.absorb(respelled).isEmpty)
    }

    @Test func emptyListOrRelinkedSiteIsNotNewChapters() {
        var subscription = RuleSeriesSubscription(
            sourceID: "example", seriesURL: URL(string: "https://comics.example/series/1")!, title: "Альфа",
            chapters: Self.chapters(1...3)
        )
        #expect(subscription.absorb([]).isEmpty)
        #expect(subscription.knownChapters.count == 3)
        // Сайт сменил адреса глав: ни одна прежняя не узнаётся — это не «вышло 4 главы».
        let moved = (1...4).map { RuleSourceChapter(title: "Глава \($0)", url: URL(string: "https://comics.example/c/\($0)")!) }
        #expect(subscription.absorb(moved).isEmpty)
        #expect(subscription.absorb(moved + [RuleSourceChapter(title: "Глава 5", url: URL(string: "https://comics.example/c/5")!)]).count == 1)
    }

    @Test func seriesStoreRoundTrip() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rule-series-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        var subscription = RuleSeriesSubscription(
            sourceID: "example", seriesURL: URL(string: "https://comics.example/series/1")!, title: "Альфа",
            chapters: Self.chapters(1...2)
        )
        _ = subscription.absorb(Self.chapters(1...3))
        subscription.autoDownload = true
        try await RuleSeriesSubscriptionStore(root: root).save(subscription)
        let loaded = await RuleSeriesSubscriptionStore(root: root).all()
        #expect(loaded.first?.newChapters.map(\.title) == ["Глава 3"])
        #expect(loaded.first?.autoDownload == true)
    }

    // MARK: - Прочитанные главы

    @Test func canonicalChapterAddress() {
        #expect(ChapterReadMarks.canonical("HTTPS://Comics.Example:443/read/1/4/#page=2") == "https://comics.example/read/1/4")
        #expect(ChapterReadMarks.canonical("http://comics.example:80/read?id=4") == "http://comics.example/read?id=4")
        #expect(ChapterReadMarks.canonical("https://comics.example/") == "https://comics.example/")
        // Шаблон OPDS-PSE остаётся шаблоном.
        #expect(ChapterReadMarks.canonical("https://komga.local:8080/api/books/7/pages/{pageNumber}?zero_based=true")
                == "https://komga.local:8080/api/books/7/pages/{pageNumber}?zero_based=true")
    }

    @Test func lastPageMarksChapterReadForGood() {
        let start = Date(timeIntervalSince1970: 1_791_000_000)
        var mark = ChapterReadMarks.mark(nil, source: "rules:example", chapter: "https://comics.example/read/1/1", page: 3, pageCount: 20, at: start)
        #expect(mark.isStarted)
        #expect(!mark.finished)
        mark = ChapterReadMarks.mark(mark, source: mark.source, chapter: mark.chapter, page: 19, pageCount: 20, at: start + 60)
        #expect(mark.finished)
        // Перелистали к началу — всё равно прочитана.
        mark = ChapterReadMarks.mark(mark, source: mark.source, chapter: mark.chapter, page: 0, pageCount: 20, at: start + 120)
        #expect(mark.finished)
        #expect(mark.id == "rules:example|https://comics.example/read/1/1")
        #expect(mark.modifiedAt == start + 120)
    }

    @Test func continueFromLastTouchedOrNext() {
        let chapters = (1...4).map { "https://comics.example/read/1/\($0)" }
        let t = Date(timeIntervalSince1970: 1_791_000_000)
        func mark(_ index: Int, page: Int, finished: Bool, at offset: Double) -> (String, ChapterReadMark) {
            (chapters[index], ChapterReadMark(source: "s", chapter: chapters[index], page: page, pageCount: 20, finished: finished, modifiedAt: t + offset))
        }
        #expect(ChapterReadMarks.continuation(chapters: chapters, marks: [:]) == nil)

        var marks = Dictionary(uniqueKeysWithValues: [mark(0, page: 19, finished: true, at: 0), mark(1, page: 7, finished: false, at: 10)])
        #expect(ChapterReadMarks.continuation(chapters: chapters, marks: marks)! == (1, 7))

        // Дочитали вторую — продолжать с третьей, с начала.
        marks[chapters[1]] = mark(1, page: 19, finished: true, at: 20).1
        #expect(ChapterReadMarks.continuation(chapters: chapters, marks: marks)! == (2, 0))

        // Третья уже прочитана раньше (по порядку не обязательно) — четвёртая.
        marks[chapters[2]] = mark(2, page: 19, finished: true, at: 5).1
        #expect(ChapterReadMarks.continuation(chapters: chapters, marks: marks)! == (3, 0))

        // Последняя дочитана — продолжать нечего.
        marks[chapters[3]] = mark(3, page: 19, finished: true, at: 30).1
        #expect(ChapterReadMarks.continuation(chapters: chapters, marks: marks) == nil)
    }

    @Test func mergeKeepsLatestEdit() {
        let t = Date(timeIntervalSince1970: 1_791_000_000)
        let a = ChapterReadMark(source: "s", chapter: "c1", page: 5, pageCount: 10, finished: false, modifiedAt: t)
        let b = ChapterReadMark(source: "s", chapter: "c1", page: 9, pageCount: 10, finished: true, modifiedAt: t + 5)
        let c = ChapterReadMark(source: "s", chapter: "c2", page: 1, pageCount: 10, finished: false, modifiedAt: t)
        let merged = ChapterReadMarks.merge([a, c], [b])
        #expect(merged.count == 2)
        #expect(merged.first { $0.chapter == "c1" }?.finished == true)
        #expect(ChapterReadMarks.merge([b], [a]).first?.page == 9)
    }

    @Test func storeKeepsMarksInOwnFile() async {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("read-chapters-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ChapterReadStore(root: root)
        await store.record(source: "rules:example", chapter: "https://comics.example/read/1/1", page: 9, pageCount: 10)
        await store.record(source: "opds:abc", chapter: "https://komga.local/pages/{pageNumber}", page: 2, pageCount: 10)
        await store.setFinished(true, source: "rules:example", chapter: "https://comics.example/read/1/2")

        let reloaded = ChapterReadStore(root: root)
        let marks = await reloaded.marks(source: "rules:example")
        #expect(marks.count == 2)
        #expect(marks["https://comics.example/read/1/1"]?.finished == true)
        #expect(marks["https://comics.example/read/1/2"]?.finished == true)
        #expect(await reloaded.marks(source: "opds:abc").first?.value.page == 2)
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("read-chapters.json").path))

        await reloaded.setFinished(false, source: "rules:example", chapter: "https://comics.example/read/1/1")
        #expect(await ChapterReadStore(root: root).marks(source: "rules:example")["https://comics.example/read/1/1"]?.finished == false)
    }
}
