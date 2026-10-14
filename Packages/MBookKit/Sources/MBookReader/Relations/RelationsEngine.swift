import Foundation
import MBookTypeset

/// Связи персонажей и события книги: кусок главы → строки `REL:` и `EVENT:`.
/// Считается только по тому, что читатель уже прочитал: в работу берётся кусок,
/// целиком лежащий до места чтения. Каждый ответ кладётся в кэш по отпечатку
/// куска — второй проход и следующая глава стоят только новых кусков.
public actor RelationsEngine {
    public let book: RecapBook
    private let model: any RecapLanguageModel
    private let cache: RelationsCache
    private let names: [NameIndex.Entry]
    private var budget: RecapBudget
    /// Сколько кусков одной главы читаем: длинные главы — по равномерной выборке.
    private let maxChunksPerChapter: Int

    public init(
        book: RecapBook, model: any RecapLanguageModel, cache: RelationsCache, names: [NameIndex.Entry],
        budget: RecapBudget? = nil, maxChunksPerChapter: Int = 6
    ) {
        self.book = book
        self.model = model
        self.cache = cache
        self.names = names
        self.budget = budget ?? .forLanguage(book.language)
        self.maxChunksPerChapter = max(maxChunksPerChapter, 1)
    }

    /// Ход работы: сколько кусков из запланированных готово.
    public typealias ProgressHandler = @Sendable (_ done: Int, _ total: Int) -> Void
    /// Промежуточный итог после каждой главы.
    public typealias FactsHandler = @Sendable (RelationsFacts) -> Void

    /// Куски, которые читатель дочитал: до места чтения целиком, и не больше
    /// `maxChunksPerChapter` на главу. Чистая функция — тестируется без модели.
    static func eligible(
        chunks: [RecapText.Chunk], spine: Int, limit: RecapLimit, maxPerChapter: Int
    ) -> [RecapText.Chunk] {
        if let route = limit.route {
            let planned = chunks.count <= maxPerChapter ? chunks : (0..<maxPerChapter).map { chunks[$0 * chunks.count / maxPerChapter] }
            return planned.filter { route.contains(spine: spine, start: $0.range.location, end: $0.range.location + $0.range.length) }
        }
        guard spine <= limit.spineIndex else { return [] }
        let planned: [RecapText.Chunk]
        if chunks.count <= maxPerChapter {
            planned = chunks
        } else {
            // Равномерная выборка по всей главе — определяется только текстом, не местом чтения.
            planned = (0..<maxPerChapter).map { chunks[$0 * chunks.count / maxPerChapter] }
        }
        return planned.filter { chunk in
            spine < limit.spineIndex || chunk.range.location + chunk.range.length <= limit.offset
        }
    }

    /// Разобрать книгу до места чтения. `generate: false` — только то, что уже
    /// в кэше: без единого запроса к модели (быстро показать сохранённое).
    @discardableResult
    public func process(
        upTo limit: RecapLimit, generate: Bool = true,
        progress: ProgressHandler = { _, _ in }, facts update: FactsHandler = { _ in }
    ) async throws -> RelationsFacts {
        var facts = RelationsFacts()
        guard book.chapterCount > 0 else { return facts }
        // Сначала считаем план целиком, чтобы полоса хода не прыгала.
        var plan: [(spine: Int, chunks: [RecapText.Chunk])] = []
        for spine in limit.chaptersInReadingOrder(count: book.chapterCount) {
            try Task.checkCancellation()
            let text = await book.text(spine)
            let chunks = Self.eligible(chunks: RecapText.chunks(of: text, spineIndex: spine, size: budget.chunk),
                                       spine: spine, limit: limit, maxPerChapter: maxChunksPerChapter)
            if !chunks.isEmpty { plan.append((spine, chunks)) }
        }
        let total = plan.reduce(0) { $0 + $1.chunks.count }
        var done = 0
        for (_, chunks) in plan {
            for chunk in chunks {
                try Task.checkCancellation()
                if let result = try await extract(chunk, generate: generate) {
                    Self.append(result, from: chunk, to: &facts)
                }
                done += 1
                progress(done, total)
            }
            await cache.flush()
            update(facts)
        }
        return facts
    }

    static func append(_ result: ExtractedChunk, from chunk: RecapText.Chunk, to facts: inout RelationsFacts) {
        let end = chunk.range.location + chunk.range.length
        for relation in result.relations {
            facts.relations.append(RelationFact(relation: relation, spine: chunk.spineIndex, offset: end))
        }
        for event in result.events {
            facts.events.append(EventFact(text: event, spine: chunk.spineIndex, offset: end))
        }
    }

    // MARK: - Один кусок

    /// nil — куска нет в кэше, а модель звать нельзя.
    func extract(_ chunk: RecapText.Chunk, generate: Bool) async throws -> ExtractedChunk? {
        let key = RelationsCache.key(spine: chunk.spineIndex, text: chunk.text)
        if let cached = await cache.chunk(key) { return cached }
        guard generate else { return nil }
        let result: ExtractedChunk
        do {
            let request = RelationsPrompts.chunk(chunk.text, names: Self.namesPresent(in: chunk.text, among: names), language: book.language)
            result = RelationsParser.grounded(RelationsParser.parse(try await model.respond(request)), in: chunk.text)
        } catch RecapModelError.refused {
            // Фильтр модели не пропустил кусок — без него, но дальше.
            result = .empty
        } catch RecapModelError.contextOverflow where chunk.range.length > 200 {
            // Не влезло — пополам, и итоги половинок вместе.
            var merged = ExtractedChunk.empty
            for half in RecapText.chunks(of: chunk.text, spineIndex: chunk.spineIndex, size: chunk.range.length / 2 + 1) {
                let shifted = RecapText.Chunk(spineIndex: half.spineIndex,
                                              range: NSRange(location: chunk.range.location + half.range.location, length: half.range.length),
                                              text: half.text)
                if let part = try await extract(shifted, generate: true) {
                    merged.relations.append(contentsOf: part.relations)
                    merged.events.append(contentsOf: part.events)
                }
            }
            result = merged
        }
        await cache.store(result, for: key)
        return result
    }

    /// Имена из словаря, которые есть в куске: подсказка модели, кого искать.
    static func namesPresent(in text: String, among names: [NameIndex.Entry], limit: Int = 14) -> [String] {
        let lower = text.lowercased()
        return names.filter { lower.contains($0.stem.lowercased()) }.prefix(limit).map(\.name)
    }
}

/// Инструкции — по-английски, как и у пересказа; формат ответа — простые строки:
/// их проще разбирать и не жалко потерять половину.
enum RelationsPrompts {
    static func chunk(_ text: String, names: [String], language: String) -> RecapRequest {
        let known = names.isEmpty ? "" : "\nCharacters likely present: " + names.joined(separator: ", ") + "."
        return RecapRequest(
            kind: .relations,
            instructions: """
            You extract facts from a passage of a novel for a reader who has just read it. \(RecapPrompts.rules) \
            Output plain lines only, no other text. Relationship lines: `REL: Name A | Name B | kind | short label`, where kind is one of \
            family, romantic, friend, ally, enemy, works_for and the label is 1–3 words (for example "sister", "commander"). \
            For works_for, A works for B. Write a relationship only if the passage states it or it is plain from the passage, \
            and only between two named people from this passage. At most 6. Event lines: `EVENT: one short sentence` \
            about a key event of this passage. At most 3. If there is nothing, output nothing. \
            Write labels and events in \(RecapLanguages.englishName(language)); keep names as written in the passage.\(known)
            """,
            prompt: "Passage:\n\(text)",
            maxTokens: 320
        )
    }
}
