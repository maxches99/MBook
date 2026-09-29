import Foundation
@testable import MBookTypeset
import Testing
@testable import MBookReader

/// Подделка модели связей: если в куске есть оба имени — «связь» между ними,
/// плюс одно событие. Записывает запросы.
final class FakeRelationsModel: RecapLanguageModel, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [RecapRequest] = []
    var overflowAbove = Int.max
    var refuseAll = false
    var response: (@Sendable (String) -> String)?

    var requests: [RecapRequest] { lock.withLock { recorded } }

    func stream(_ request: RecapRequest) -> AsyncThrowingStream<String, any Error> {
        lock.withLock { recorded.append(request) }
        let overflow = request.prompt.utf16.count > overflowAbove
        let refuse = refuseAll
        let text = response?(request.prompt) ?? Self.defaultResponse(request.prompt)
        return AsyncThrowingStream { continuation in
            if overflow { continuation.finish(throwing: RecapModelError.contextOverflow); return }
            if refuse { continuation.finish(throwing: RecapModelError.refused); return }
            continuation.yield(text)
            continuation.finish()
        }
    }

    static func defaultResponse(_ prompt: String) -> String {
        var lines: [String] = []
        if prompt.contains("Alice"), prompt.contains("Bob") { lines.append("REL: Alice | Bob | friend | courier") }
        if prompt.contains("Carol"), prompt.contains("Bob") { lines.append("REL: Carol | Bob | enemy | rival") }
        if !lines.isEmpty { lines.append("EVENT: Something happened.") }
        return lines.joined(separator: "\n")
    }
}

@Suite("Связи персонажей и хронология")
struct RelationsTests {
    static func entry(_ name: String, spine: Int, offset: Int, count: Int = 5) -> NameIndex.Entry {
        NameIndex.Entry(name: name, stem: BookSearch.stem(name), count: count, firstSpine: spine, firstOffset: offset)
    }

    static let names = [entry("Alice", spine: 1, offset: 0), entry("Bob", spine: 1, offset: 60), entry("Carol", spine: 2, offset: 80)]

    static func rel(_ a: String, _ b: String, _ kind: RelationKind = .friend, _ label: String = "", spine: Int, offset: Int) -> RelationFact {
        RelationFact(relation: ExtractedRelation(a: a, b: b, kind: kind, label: label), spine: spine, offset: offset)
    }

    static func cache(max: Int = RelationsCache.defaultMaxEntries, root: URL? = nil) -> RelationsCache {
        RelationsCache(book: "test", root: root ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("relations-tests-\(UUID().uuidString)", isDirectory: true), maxEntries: max)
    }

    static let budget = RecapBudget(chunk: 400, input: 900, tail: 120, fragments: 600, summaries: 300)

    // MARK: - Порог спойлеров

    @Test("Порог: видно всё не позже места чтения, ровно на границе — видно")
    func threshold() {
        let limit = RecapLimit(spineIndex: 2, offset: 300)
        #expect(RelationsSnapshot.isVisible(spine: 1, offset: 99_999, limit: limit))
        #expect(RelationsSnapshot.isVisible(spine: 2, offset: 300, limit: limit))
        #expect(!RelationsSnapshot.isVisible(spine: 2, offset: 301, limit: limit))
        #expect(!RelationsSnapshot.isVisible(spine: 3, offset: 0, limit: limit))
    }

    @Test("Связи и события дальше места чтения не попадают в граф и ленту")
    func factsBeyondLimitHidden() {
        let facts = RelationsFacts(
            relations: [
                Self.rel("Alice", "Bob", spine: 1, offset: 200),
                Self.rel("Carol", "Bob", .enemy, spine: 2, offset: 250),
                Self.rel("Carol", "Alice", .ally, spine: 2, offset: 900),
            ],
            events: [
                EventFact(text: "early", spine: 1, offset: 200),
                EventFact(text: "on the edge", spine: 2, offset: 300),
                EventFact(text: "future", spine: 2, offset: 301),
                EventFact(text: "much later", spine: 5, offset: 10),
            ])
        let snapshot = RelationsSnapshot.make(facts: facts, names: Self.names, limit: RecapLimit(spineIndex: 2, offset: 300))
        #expect(Set(snapshot.edges.map(\.id)).count == 2)
        #expect(snapshot.edges.count == 2)
        #expect(!snapshot.edges.contains { $0.kind == .ally })
        #expect(snapshot.events.map(\.text) == ["early", "on the edge"])
        #expect(snapshot.nodes.count == 3)
    }

    @Test("Узел, впервые встреченный после места чтения, не показывается, даже если связь «раньше»")
    func nodeFirstSeenLater() {
        let facts = RelationsFacts(relations: [Self.rel("Alice", "Carol", spine: 1, offset: 100)])
        // Carol в словаре впервые — во второй главе, а читатель — в первой.
        let snapshot = RelationsSnapshot.make(facts: facts, names: Self.names, limit: RecapLimit(spineIndex: 1, offset: 500))
        #expect(snapshot.edges.isEmpty)
        #expect(snapshot.nodes.isEmpty)
    }

    @Test("Вернулся назад по книге — граф сжимается, а не остаётся с прежними связями")
    func movingBackShrinks() {
        let facts = RelationsFacts(relations: [
            Self.rel("Alice", "Bob", spine: 1, offset: 200),
            Self.rel("Carol", "Bob", .enemy, spine: 2, offset: 250),
        ])
        let ahead = RelationsSnapshot.make(facts: facts, names: Self.names, limit: RecapLimit(spineIndex: 2, offset: 400))
        let back = RelationsSnapshot.make(facts: facts, names: Self.names, limit: RecapLimit(spineIndex: 1, offset: 250))
        #expect(ahead.edges.count == 2 && ahead.nodes.count == 3)
        #expect(back.edges.count == 1 && back.nodes.map(\.name).sorted() == ["Alice", "Bob"])
    }

    @Test("Имена в падежах сводятся к одной записи словаря; чужих людей из головы модели нет")
    func nameResolution() {
        let names = [Self.entry("Наташа", spine: 0, offset: 0), Self.entry("Пьер", spine: 0, offset: 5)]
        let facts = RelationsFacts(relations: [
            Self.rel("Наташей", "Пьеру", .romantic, "друг", spine: 0, offset: 50),
            Self.rel("Наташа", "Незнакомец", spine: 0, offset: 60),
        ])
        let snapshot = RelationsSnapshot.make(facts: facts, names: names, limit: RecapLimit(spineIndex: 0, offset: 100))
        #expect(snapshot.edges.count == 1)
        #expect(Set(snapshot.nodes.map(\.name)) == ["Наташа", "Пьер"])
    }

    @Test("Из нескольких видов связи у пары — самый подтверждённый; направление «работает на» сохраняется")
    func mergeEdges() {
        let facts = RelationsFacts(relations: [
            Self.rel("Alice", "Bob", .friend, "pal", spine: 1, offset: 10),
            Self.rel("Bob", "Alice", .friend, "pal", spine: 1, offset: 20),
            Self.rel("Alice", "Bob", .enemy, "rival", spine: 1, offset: 30),
            Self.rel("Carol", "Bob", .worksFor, "boss", spine: 2, offset: 10),
        ])
        let snapshot = RelationsSnapshot.make(facts: facts, names: Self.names, limit: RecapLimit(spineIndex: 2, offset: 500))
        let pair = snapshot.edges.first { Set([$0.from, $0.to]) == Set([Self.names[0].id, Self.names[1].id]) }
        #expect(pair?.kind == .friend)
        #expect(pair?.weight == 3)
        let directed = snapshot.edges.first { $0.kind == .worksFor }
        #expect(directed?.from == Self.names[2].id && directed?.to == Self.names[1].id)
    }

    @Test("Событий на главу не больше лимита")
    func eventCap() {
        let events = (0..<20).map { EventFact(text: "e\($0)", spine: 1, offset: $0) }
        let shown = RelationsSnapshot.visibleEvents(events, limit: RecapLimit(spineIndex: 1, offset: 100))
        #expect(shown.count == RelationsSnapshot.maxEventsPerChapter)
        #expect(shown.first?.text == "e0")
    }

    // MARK: - Разбор ответа

    @Test("Терпимый разбор: маркеры, регистр, мусор, неизвестный вид, лимиты")
    func parser() {
        let response = """
        Sure! Here are the facts:
        - REL: Alice | Bob | Friend | courier
        * rel: Carol | Bob | archenemy
        REL: Alice | Alice | friend | self
        REL: broken line
        REL: Dan | Eve | works_for | boss
        event: They met.
        EVENT: They met.
        EVENT: Then they parted.
        """
        let parsed = RelationsParser.parse(response)
        #expect(parsed.relations.map(\.kind) == [.friend, .other, .worksFor])
        #expect(parsed.relations.first?.label == "courier")
        #expect(parsed.events == ["They met.", "Then they parted."])
        let many = (1...20).map { "REL: A\($0) | B\($0) | ally" }.joined(separator: "\n")
        #expect(RelationsParser.parse(many).relations.count == RelationsParser.maxRelations)
    }

    @Test("Связь с именем, которого нет в куске, отбрасывается")
    func grounding() {
        let chunk = ExtractedChunk(relations: [
            ExtractedRelation(a: "Alice", b: "Bob", kind: .friend, label: ""),
            ExtractedRelation(a: "Alice", b: "Zed", kind: .enemy, label: ""),
        ], events: ["x"])
        let grounded = RelationsParser.grounded(chunk, in: "Alice spoke to Bob about the parcel.")
        #expect(grounded.relations.count == 1 && grounded.relations[0].b == "Bob")
        #expect(grounded.events == ["x"])
    }

    // MARK: - Движок: границы

    @Test("Кусок, не дочитанный до конца, в работу не берётся; ни знака после места чтения в промптах")
    func engineNoSpoilers() async throws {
        let chapters = RecapTests.chapters()
        let model = FakeRelationsModel()
        let engine = RelationsEngine(book: RecapTests.book(chapters), model: model, cache: Self.cache(),
                                     names: Self.names, budget: Self.budget, maxChunksPerChapter: 50)
        let limit = RecapLimit(spineIndex: 2, offset: RecapTests.limitOffset)
        let facts = try await engine.process(upTo: limit)
        #expect(!model.requests.isEmpty)
        for request in model.requests {
            #expect(!request.prompt.contains(RecapTests.spoiler), "утечка: \(request.prompt.suffix(120))")
        }
        // Позиции фактов — ни одна не дальше места чтения.
        for fact in facts.relations { #expect(RelationsSnapshot.isVisible(spine: fact.spine, offset: fact.offset, limit: limit)) }
        for event in facts.events { #expect(RelationsSnapshot.isVisible(spine: event.spine, offset: event.offset, limit: limit)) }
        // Главы после места чтения не запрашивались вовсе.
        #expect(!model.requests.contains { $0.prompt.contains("The ending") })
    }

    @Test("eligible: главы позади — целиком, текущая — только дочитанные куски, будущие — ничего")
    func eligibleChunks() {
        let text = RecapTests.chapters()[2]
        let chunks = RecapText.chunks(of: text, spineIndex: 2, size: 200)
        #expect(chunks.count > 3)
        let limit = RecapLimit(spineIndex: 2, offset: chunks[1].range.location + chunks[1].range.length)
        let current = RelationsEngine.eligible(chunks: chunks, spine: 2, limit: limit, maxPerChapter: 100)
        #expect(current.count == 2)
        #expect(RelationsEngine.eligible(chunks: chunks, spine: 2, limit: RecapLimit(spineIndex: 3, offset: 0), maxPerChapter: 100).count == chunks.count)
        #expect(RelationsEngine.eligible(chunks: chunks, spine: 2, limit: RecapLimit(spineIndex: 1, offset: 999), maxPerChapter: 100).isEmpty)
        // Выборка на длинную главу — равномерная и не больше лимита.
        let sampled = RelationsEngine.eligible(chunks: chunks, spine: 2, limit: RecapLimit(spineIndex: 3, offset: 0), maxPerChapter: 3)
        #expect(sampled.count == 3 && sampled.first == chunks.first)
    }

    // MARK: - Кэш и инкрементальность

    @Test("Второй проход не трогает модель; дальше по книге — только новые куски")
    func incremental() async throws {
        let chapters = RecapTests.chapters()
        let model = FakeRelationsModel()
        let cache = Self.cache()
        let engine = RelationsEngine(book: RecapTests.book(chapters), model: model, cache: cache, names: Self.names,
                                     budget: Self.budget, maxChunksPerChapter: 50)
        let first = RecapLimit(spineIndex: 1, offset: 100_000)
        try await engine.process(upTo: first)
        let afterFirst = model.requests.count
        #expect(afterFirst > 0)

        // Тот же рубеж — из кэша.
        let again = try await engine.process(upTo: first)
        #expect(model.requests.count == afterFirst)
        #expect(!again.relations.isEmpty)

        // Дочитали вторую главу — запросы только по её кускам.
        try await engine.process(upTo: RecapLimit(spineIndex: 2, offset: RecapTests.limitOffset))
        let added = model.requests.dropFirst(afterFirst)
        #expect(!added.isEmpty)
        #expect(added.allSatisfy { !$0.prompt.contains("Paragraph") })
    }

    @Test("generate: false отдаёт только сохранённое и не зовёт модель")
    func cacheOnly() async throws {
        let model = FakeRelationsModel()
        let engine = RelationsEngine(book: RecapTests.book(), model: model, cache: Self.cache(), names: Self.names,
                                     budget: Self.budget, maxChunksPerChapter: 50)
        let facts = try await engine.process(upTo: RecapLimit(spineIndex: 2, offset: 10_000), generate: false)
        #expect(model.requests.isEmpty)
        #expect(facts.relations.isEmpty && facts.events.isEmpty)
    }

    @Test("Кэш переживает перезапуск, а правка текста — промах")
    func persistence() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("relations-persist-\(UUID().uuidString)")
        let cache = Self.cache(root: root)
        let key = RelationsCache.key(spine: 1, text: "Alice and Bob")
        await cache.store(ExtractedChunk(relations: [ExtractedRelation(a: "Alice", b: "Bob", kind: .family, label: "sister")],
                                         events: ["e"]), for: key)
        await cache.flush()
        let reopened = Self.cache(root: root)
        #expect(await reopened.chunk(key)?.relations.first?.label == "sister")
        #expect(await reopened.chunk(RelationsCache.key(spine: 1, text: "Alice and Bob!")) == nil)
        #expect(await reopened.chunk(RelationsCache.key(spine: 2, text: "Alice and Bob")) == nil)
        await reopened.clear()
        #expect(await Self.cache(root: root).count == 0)
    }

    @Test("Лимит кэша: самые старые записи вытесняются, размер не растёт")
    func eviction() async {
        let cache = Self.cache(max: 3)
        for index in 0..<10 { await cache.store(.empty, for: "k\(index)") }
        #expect(await cache.count == 3)
        #expect(await cache.chunk("k0") == nil)
        #expect(await cache.chunk("k9") != nil)
    }

    // MARK: - Модель: сбои

    @Test("Отказ модели — пустой итог по куску и работа идёт дальше; итог кэшируется")
    func refusal() async throws {
        let model = FakeRelationsModel()
        model.refuseAll = true
        let cache = Self.cache()
        let engine = RelationsEngine(book: RecapTests.book(), model: model, cache: cache, names: Self.names,
                                     budget: Self.budget, maxChunksPerChapter: 50)
        let facts = try await engine.process(upTo: RecapLimit(spineIndex: 2, offset: RecapTests.limitOffset))
        #expect(facts.relations.isEmpty)
        #expect(await cache.count > 0)
    }

    @Test("Не влезло в окно — кусок делится пополам, связи находятся")
    func overflowSplits() async throws {
        let model = FakeRelationsModel()
        model.overflowAbove = 330
        let engine = RelationsEngine(book: RecapTests.book(), model: model, cache: Self.cache(), names: Self.names,
                                     budget: Self.budget, maxChunksPerChapter: 50)
        let facts = try await engine.process(upTo: RecapLimit(spineIndex: 2, offset: RecapTests.limitOffset))
        #expect(model.requests.count > 6)
        #expect(!facts.relations.isEmpty)
    }

    @Test("Пропала модель — ошибка выходит наружу, а не молчит")
    func unavailableThrows() async {
        let model = FakeRelationsModel()
        let engine = RelationsEngine(book: RecapTests.book(), model: ThrowingModel(), cache: Self.cache(), names: Self.names,
                                     budget: Self.budget)
        _ = model
        await #expect(throws: RecapModelError.unavailable) {
            try await engine.process(upTo: RecapLimit(spineIndex: 2, offset: RecapTests.limitOffset))
        }
    }

    // MARK: - Раскладка

    @Test("Раскладка детерминирована, помещается в квадрат и сближает связанных")
    func layout() {
        let nodes = ["a", "b", "c", "d", "e"]
        let edges = [("a", "b", 3), ("b", "c", 2), ("d", "e", 1)].map { (from: $0.0, to: $0.1, weight: $0.2) }
        let first = RelationsLayout.positions(nodes: nodes, edges: edges)
        let second = RelationsLayout.positions(nodes: nodes.reversed(), edges: edges)
        #expect(first == second)
        for point in first.values {
            #expect((0...1).contains(point.x) && (0...1).contains(point.y))
        }
        func distance(_ x: String, _ y: String) -> Double {
            let p = first[x]!, q = first[y]!
            return hypot(p.x - q.x, p.y - q.y)
        }
        #expect(distance("a", "b") < distance("a", "e"))
        #expect(RelationsLayout.positions(nodes: [], edges: []).isEmpty)
        #expect(RelationsLayout.positions(nodes: ["x"], edges: []) == ["x": CGPoint(x: 0.5, y: 0.5)])
    }
}

private struct ThrowingModel: RecapLanguageModel {
    func stream(_ request: RecapRequest) -> AsyncThrowingStream<String, any Error> {
        AsyncThrowingStream { $0.finish(throwing: RecapModelError.unavailable) }
    }
}
