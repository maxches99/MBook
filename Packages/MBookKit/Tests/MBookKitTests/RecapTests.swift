import Foundation
@testable import MBookTypeset
import Testing
@testable import MBookReader

/// Подделка модели: записывает запросы и отвечает предсказуемо — первыми
/// словами материала. Так утечка текста из-за места чтения видна и в конспектах.
final class FakeRecapModel: RecapLanguageModel, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [RecapRequest] = []
    /// Конспект куска длиннее — «не влезло в окно».
    var overflowAbove = Int.max
    /// Отказ, если в промпте есть это слово.
    var refuseWord: String?

    var requests: [RecapRequest] { lock.withLock { recorded } }

    func stream(_ request: RecapRequest) -> AsyncThrowingStream<String, any Error> {
        lock.withLock { recorded.append(request) }
        let overflow = request.kind == .chunk && request.prompt.utf16.count > overflowAbove
        let refused = refuseWord.map { request.prompt.contains($0) } ?? false
        return AsyncThrowingStream { continuation in
            if overflow { continuation.finish(throwing: RecapModelError.contextOverflow); return }
            if refused { continuation.finish(throwing: RecapModelError.refused); return }
            let words = request.prompt.split(whereSeparator: \.isWhitespace).dropFirst().prefix(6).joined(separator: " ")
            let answer = "\(request.kind.rawValue.uppercased())(\(words))"
            continuation.yield(String(answer.prefix(answer.count / 2)))
            continuation.yield(answer)
            continuation.finish()
        }
    }
}

@Suite("Что было раньше и вопросы по книге")
struct RecapTests {
    static let spoiler = "SPOILER"

    /// Обложка без текста, длинная первая глава, во второй — место чтения,
    /// дальше — то, чего модель видеть не должна.
    static func chapters() -> [String] {
        let opening = (1...30).map { index in
            index == 1
                ? "Alice was a young courier from Brest who carried letters across the river.\n"
                : "Paragraph \(index): Alice walked along the embankment and thought about the letter from Bob.\n"
        }.joined()
        let middle = "Bob met Alice at the station. They argued about the parcel and Carol listened silently.\n"
            + String(repeating: "The train was late and the platform was cold. ", count: 12)
            + "Carol finally said that the parcel was hers."
        let after = " \(spoiler) Zed stole the parcel and \(spoiler) Carol vanished.\n"
            + String(repeating: "\(spoiler) more future text. ", count: 20)
        return ["", opening, middle + after, "\(spoiler) The ending: Zed wins. \(spoiler)"]
    }

    static var limitOffset: Int {
        let middle = chapters()[2] as NSString
        return middle.range(of: " \(spoiler)").location
    }

    static func book(_ chapters: [String] = chapters()) -> RecapBook {
        RecapBook(key: "test", chapterCount: chapters.count,
                  titles: ["Cover", "Chapter One", "Chapter Two", "Chapter Three"],
                  language: "en", text: { chapters[$0] })
    }

    static let budget = RecapBudget(chunk: 400, input: 900, tail: 120, fragments: 600, summaries: 300)

    static func cache() -> RecapCache {
        RecapCache(book: "test", root: FileManager.default.temporaryDirectory
            .appendingPathComponent("recap-tests-\(UUID().uuidString)", isDirectory: true))
    }

    // MARK: - Нарезка

    @Test("Обрезка по месту чтения не рвёт суррогатную пару и не заходит дальше")
    func prefix() {
        let text = "ab😀cd"
        #expect(RecapText.prefix(text, utf16: 3) == "ab")
        #expect(RecapText.prefix(text, utf16: 4) == "ab😀")
        #expect(RecapText.prefix(text, utf16: 0) == "")
        #expect(RecapText.prefix(text, utf16: 100) == text)
        let limit = RecapLimit(spineIndex: 2, offset: 4)
        #expect(RecapText.readPart(of: text, spineIndex: 1, limit: limit) == text)
        #expect(RecapText.readPart(of: text, spineIndex: 2, limit: limit) == "ab😀")
        #expect(RecapText.readPart(of: text, spineIndex: 3, limit: limit) == nil)
    }

    @Test("Куски покрывают текст без дыр, режутся по абзацам и не длиннее полутора размеров")
    func chunks() {
        let text = Self.chapters()[1]
        let chunks = RecapText.chunks(of: text, spineIndex: 1, size: 400)
        #expect(chunks.count > 3)
        #expect(chunks.map(\.text).joined() == text)
        for chunk in chunks {
            #expect(chunk.range.length <= 600)
            #expect(chunk.text.hasSuffix("\n") || chunk == chunks.last)
        }
        // Один и тот же текст — одни и те же куски: на этом держится кэш.
        #expect(RecapText.chunks(of: text, spineIndex: 1, size: 400) == chunks)
        #expect(RecapText.chunks(of: "   \n  ", spineIndex: 0, size: 400).isEmpty)
    }

    // MARK: - Граница

    @Test("Ни одного знака после места чтения — ни в пересказе, ни в главе, ни в ответе")
    func noSpoilers() async throws {
        let model = FakeRecapModel()
        let engine = RecapEngine(book: Self.book(), model: model, cache: Self.cache(), answerLanguage: "en", budget: Self.budget)
        let limit = RecapLimit(spineIndex: 2, offset: Self.limitOffset)

        _ = try await engine.recap(upTo: limit, mode: .brief)
        _ = try await engine.recap(upTo: limit, mode: .detailed)
        _ = try await engine.chapterRecap(spine: 2, upTo: limit)
        _ = try await engine.chapterRecap(spine: 1, upTo: limit)
        let zed = NameIndex.Entry(name: "Zed", stem: "Zed", count: 3, firstSpine: 2, firstOffset: Self.limitOffset + 9)
        let carol = NameIndex.Entry(name: "Carol", stem: "Carol", count: 3, firstSpine: 2, firstOffset: 40)
        _ = try await engine.answer("Who is Zed?", upTo: limit, names: [zed, carol])
        _ = try await engine.answer("Why did Carol vanish?", upTo: limit, names: [zed, carol])

        let requests = model.requests
        #expect(requests.count > 5)
        for request in requests {
            #expect(!request.prompt.contains(Self.spoiler), "утечка в \(request.kind): \(request.prompt.suffix(200))")
            #expect(!request.prompt.contains("Zed stole"))
        }
        // А последнее прочитанное — до самой границы — в пересказ попало.
        #expect(requests.contains { $0.kind == .recap && $0.prompt.contains("the parcel was hers.") })

        await #expect(throws: RecapError.chapterNotRead) {
            try await engine.chapterRecap(spine: 3, upTo: limit)
        }
    }

    @Test("Граница посреди главы: конспект текущей главы — только до места чтения")
    func partialChapter() async throws {
        let model = FakeRecapModel()
        let engine = RecapEngine(book: Self.book(), model: model, cache: Self.cache(), answerLanguage: "en", budget: Self.budget)
        let early = RecapLimit(spineIndex: 2, offset: 20)
        _ = try await engine.recap(upTo: early, mode: .brief)
        let chunkPrompts = model.requests.filter { $0.kind == .chunk }.map(\.prompt)
        #expect(chunkPrompts.contains { $0.hasSuffix("Bob met Alice at the") })
        #expect(!chunkPrompts.contains { $0.contains("station") })
    }

    @Test("В начале книги пересказывать нечего")
    func nothingRead() async {
        let engine = RecapEngine(book: Self.book(), model: FakeRecapModel(), cache: Self.cache(), answerLanguage: "en", budget: Self.budget)
        await #expect(throws: RecapError.nothingRead) {
            try await engine.recap(upTo: RecapLimit(spineIndex: 1, offset: 0), mode: .brief)
        }
    }

    // MARK: - Кэш

    @Test("Конспекты кэшируются на диске: второй пересказ — один запрос")
    func cache() async throws {
        let cache = Self.cache()
        let limit = RecapLimit(spineIndex: 2, offset: Self.limitOffset)
        let first = FakeRecapModel()
        let stages = StageLog()
        _ = try await RecapEngine(book: Self.book(), model: first, cache: cache, answerLanguage: "en", budget: Self.budget)
            .recap(upTo: limit, mode: .brief, stage: { stages.append($0) })
        #expect(first.requests.filter { $0.kind == .chunk }.count > 3)
        #expect(stages.all.first == .reading(chapter: 1, of: 2))
        #expect(stages.all.contains(.reading(chapter: 2, of: 2)))
        #expect(stages.all.last == .writing)

        // Новый движок и новый кэш поверх того же файла — как после перезапуска.
        let second = FakeRecapModel()
        let reopened = RecapCache(book: "test", root: cache.fileURL.deletingLastPathComponent())
        #expect(FileManager.default.fileExists(atPath: cache.fileURL.path))
        _ = try await RecapEngine(book: Self.book(), model: second, cache: reopened, answerLanguage: "en", budget: Self.budget)
            .recap(upTo: limit, mode: .detailed)
        #expect(second.requests.map(\.kind) == [.recap])

        // Правка главы — промах только по ней.
        var edited = Self.chapters()
        edited[1] = edited[1].replacingOccurrences(of: "Paragraph 30:", with: "Paragraph thirty:")
        let third = FakeRecapModel()
        _ = try await RecapEngine(book: Self.book(edited), model: third, cache: reopened, answerLanguage: "en", budget: Self.budget)
            .recap(upTo: limit, mode: .brief)
        let chunks = third.requests.filter { $0.kind == .chunk }
        #expect(chunks.count == 1)
        #expect(chunks.first?.prompt.contains("Paragraph thirty") == true)
    }

    @Test("Не влезло в окно — кусок пополам; отказ модели — кусок пропускаем")
    func overflowAndRefusal() async throws {
        let model = FakeRecapModel()
        model.overflowAbove = 350
        model.refuseWord = "Paragraph 5:"
        let engine = RecapEngine(book: Self.book(), model: model, cache: Self.cache(), answerLanguage: "en", budget: Self.budget)
        let summary = try await engine.recap(upTo: RecapLimit(spineIndex: 2, offset: 0), mode: .brief)
        #expect(!summary.isEmpty)
        let chunks = model.requests.filter { $0.kind == .chunk }
        #expect(chunks.contains { $0.prompt.utf16.count <= 350 })
    }

    @Test("Отмена останавливает пересказ, готовые конспекты остаются")
    func cancellation() async throws {
        let cache = Self.cache()
        let engine = RecapEngine(book: Self.book(), model: FakeRecapModel(), cache: cache, answerLanguage: "en", budget: Self.budget)
        let limit = RecapLimit(spineIndex: 2, offset: Self.limitOffset)
        let task = Task { try await engine.recap(upTo: limit, mode: .brief) }
        task.cancel()
        let result = await task.result
        #expect(throws: CancellationError.self) { try result.get() }
    }

    // MARK: - Вопросы

    @Test("Слова вопроса: имена из «Имён» весят больше, служебные слова — мимо")
    func keywords() {
        let names = [NameIndex.Entry(name: "Наташа", stem: "Наташ", count: 10, firstSpine: 0, firstOffset: 0)]
        let keywords = QuestionContext.keywords(in: "Почему Наташу не пустили на бал?", names: names)
        #expect(keywords.first { $0.stem == "наташ" }?.weight == 3)
        #expect(keywords.contains { $0.stem.hasPrefix("пусти") })
        #expect(!keywords.contains { $0.stem == "почему" })
        let english = QuestionContext.keywords(in: "Who is Carol?", names: [])
        #expect(english.map(\.stem) == ["carol"])
        #expect(english.first?.isName == true)
    }

    @Test("Выдержки: первое появление имени, порядок книги, бюджет и ничего дальше места чтения")
    func fragments() {
        let limit = RecapLimit(spineIndex: 2, offset: Self.limitOffset)
        let parts = Self.chapters().enumerated().compactMap { index, text in
            RecapText.readPart(of: text, spineIndex: index, limit: limit).map { (spine: index, text: $0) }
        }
        let keywords = QuestionContext.keywords(in: "Who is Alice?", names: [])
        let fragments = QuestionContext.fragments(for: keywords, in: parts, budget: 700, radius: 120)
        #expect(!fragments.isEmpty)
        #expect(fragments.reduce(0) { $0 + $1.range.length } <= 700)
        #expect(fragments.contains { $0.text.contains("young courier") }, "знакомство с героиней — в выдержках")
        let order = fragments.map { [$0.spineIndex, $0.range.location] }
        #expect(order == order.sorted { $0.lexicographicallyPrecedes($1) })
        #expect(!fragments.contains { $0.text.contains(Self.spoiler) })

        #expect(QuestionContext.fragments(for: QuestionContext.keywords(in: "Who is Zed?", names: []), in: parts, budget: 700).isEmpty)
    }

    @Test("Вопрос: готовые конспекты прочитанного, выдержки и хвост — в промпте, запрет домыслов — в инструкциях")
    func questionPrompt() async throws {
        let model = FakeRecapModel()
        let cache = Self.cache()
        let engine = RecapEngine(book: Self.book(), model: model, cache: cache, answerLanguage: "ru", budget: Self.budget)
        let limit = RecapLimit(spineIndex: 2, offset: Self.limitOffset)
        _ = try await engine.recap(upTo: limit, mode: .brief)
        _ = try await engine.answer("Who is Carol?", upTo: limit)
        let request = try #require(model.requests.last)
        #expect(request.kind == .answer)
        #expect(request.prompt.contains("Question: Who is Carol?"))
        #expect(request.prompt.contains("Notes on chapters already read"))
        #expect(request.prompt.contains("Carol listened silently"))
        #expect(request.prompt.contains("the parcel was hers."))
        #expect(request.instructions.contains("outside knowledge"))
        #expect(request.instructions.contains("has not said this so far"))
        #expect(request.instructions.contains("Write in Russian"))
    }

    // MARK: - Языки

    @Test("Язык ответа: интерфейс, если модель его знает, иначе язык книги")
    func languages() {
        let supported: Set<String> = ["en", "de", "fr"]
        #expect(RecapLanguages.resolve(book: "ru", interface: ["ru"], supported: supported) == .unsupportedBook("ru"))
        #expect(RecapLanguages.resolve(book: "rus", interface: ["en"], supported: supported) == .unsupportedBook("ru"))
        #expect(RecapLanguages.resolve(book: "de", interface: ["en-GB"], supported: supported) == .answer(in: "en"))
        #expect(RecapLanguages.resolve(book: "de", interface: ["ru"], supported: supported) == .answer(in: "de"))
        #expect(RecapLanguages.resolve(book: nil, interface: ["fr_FR"], supported: supported) == .answer(in: "fr"))
        #expect(RecapLanguages.resolve(book: nil, interface: ["ru"], supported: supported) == .answer(in: "en"))
        #expect(RecapLanguages.code("en_US") == "en")
        #expect(RecapBudget.forLanguage("ja").chunk < RecapBudget.forLanguage("en").chunk)
    }

    @Test("Причины недоступности: что прятать, что объяснять")
    func availability() {
        #expect(RecapAvailability.unsupportedSystem.isHidden)
        #expect(RecapAvailability.deviceNotEligible.isHidden)
        #expect(!RecapAvailability.appleIntelligenceNotEnabled.isHidden)
        #expect(!RecapAvailability.modelNotReady.isHidden)
        #expect(!RecapAvailability.unsupportedLanguage("ru").isHidden)
        #expect(!RecapAvailability.appleIntelligenceNotEnabled.message.isEmpty)
    }
}

final class StageLog: @unchecked Sendable {
    private let lock = NSLock()
    private var stages: [RecapStage] = []
    func append(_ stage: RecapStage) { lock.withLock { stages.append(stage) } }
    var all: [RecapStage] { lock.withLock { stages } }
}
