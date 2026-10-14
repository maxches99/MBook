import Foundation
@testable import MBookExport
@testable import MBookLibrary
@testable import MBookReader
import Testing

/// Подделка модели активного чтения: отвечает заготовкой по виду запроса.
final class FakeActiveReadingModel: RecapLanguageModel, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [RecapRequest] = []
    let respond: @Sendable (RecapRequest) -> String

    init(_ respond: @escaping @Sendable (RecapRequest) -> String) {
        self.respond = respond
    }

    var requests: [RecapRequest] { lock.withLock { recorded } }

    func stream(_ request: RecapRequest) -> AsyncThrowingStream<String, any Error> {
        lock.withLock { recorded.append(request) }
        let text = respond(request)
        return AsyncThrowingStream { continuation in
            continuation.yield(text)
            continuation.finish()
        }
    }
}

@Suite("Активное чтение: привязка к тексту и разбор ответов модели")
struct ActiveReadingParsingTests {
    static let chunk = """
    Habits are the compound interest of self-improvement.
    Getting one percent better every day counts for a lot in the long run. In one study, \
    researchers found that people who wrote down a plan were twice as likely to exercise.
    Some critics argue that small changes are too slow to matter.
    """

    @Test func groundsQuoteToParagraph() throws {
        let match = try #require(QuoteGrounding.ground("“people who wrote down a plan were twice as likely”",
                                                       in: Self.chunk, chunkOffset: 100, spine: 3))
        let paragraphStart = (Self.chunk as NSString).range(of: "Getting one percent").location
        #expect(match.anchor.spine == 3)
        #expect(match.anchor.offset == 100 + paragraphStart)
        #expect(match.source.hasPrefix("Getting one percent"))
        #expect(match.source.hasSuffix("likely to exercise."))
    }

    @Test func groundingIgnoresCaseDashesAndSpacing() {
        let text = "Он сказал — «привычки   это сложный процент» самосовершенствования."
        #expect(QuoteGrounding.ground("привычки это сложный процент самосовершенствования", in: text, chunkOffset: 0, spine: 0) != nil)
        #expect(QuoteGrounding.ground("Привычки - это СЛОЖНЫЙ процент", in: text, chunkOffset: 0, spine: 0) != nil)
    }

    @Test func rejectsInventedOrTooShortQuotes() {
        #expect(QuoteGrounding.ground("habits beat motivation every single time", in: Self.chunk, chunkOffset: 0, spine: 0) == nil)
        #expect(QuoteGrounding.ground("the", in: Self.chunk, chunkOffset: 0, spine: 0) == nil)
        #expect(QuoteGrounding.ground("one percent", in: Self.chunk, chunkOffset: 0, spine: 0) == nil)
    }

    @Test func longQuoteMatchesByItsHead() {
        let quote = "Getting one percent better every day counts for a lot in the very long run indeed, said the author"
        #expect(QuoteGrounding.ground(quote, in: Self.chunk, chunkOffset: 0, spine: 0) != nil)
    }

    @Test func parsesQuestionBlocksAndDropsGarbage() {
        let output = """
        Here are your questions:
        1. **QUESTION:** What are habits compared to?
        TYPE: fact
        ANSWER: Compound interest.
        QUOTE: Habits are the compound interest of self-improvement

        QUESTION: Why does writing a plan matter?
        TYPE: connection
        ANSWER: It doubles the chance to exercise.

        QUESTION: How could you apply the one percent idea at work?
        TYPE: application
        ANSWER: Improve one small thing daily.
        QUOTE: Getting one percent better every day counts for a lot
        """
        let drafts = ActiveReadingParser.questions(output)
        // Второй блок без цитаты — мусор.
        #expect(drafts.count == 2)
        #expect(drafts[0].kind == .fact)
        #expect(drafts[0].text == "What are habits compared to?")
        #expect(drafts[1].kind == .application)
    }

    @Test func questionWithoutAnchorIsDiscarded() {
        let drafts: [ActiveReadingParser.DraftQuestion] = [
            .init(kind: .fact, text: "What are habits compared to?", answer: "Compound interest.",
                  quote: "Habits are the compound interest of self-improvement"),
            .init(kind: .connection, text: "Why do critics object?", answer: "Too slow.",
                  quote: "critics say that motivation always wins in the end"),
            .init(kind: nil, text: "What did the study find?", answer: "Plans double exercise.",
                  quote: "twice as likely to exercise"),
        ]
        let questions = ActiveReadingParser.grounded(drafts, wanted: QuizKind.allCases, chunk: Self.chunk, chunkOffset: 0, spine: 1)
        #expect(questions.map(\.text) == ["What are habits compared to?", "What did the study find?"])
        // Вопрос без типа занял свободное место связи; выдуманная цитата — выброшена.
        #expect(questions.map(\.kind) == [.fact, .connection])
        #expect(questions.allSatisfy { $0.anchor.spine == 1 && !$0.source.isEmpty })
    }

    @Test func parsesVerdicts() {
        #expect(ActiveReadingParser.grade("VERDICT: correct\nWHY: You named it.") == .init(verdict: .correct, explanation: "You named it."))
        #expect(ActiveReadingParser.grade("Verdict: Partially correct\nWhy: Missing the study.")?.verdict == .partial)
        #expect(ActiveReadingParser.grade("**VERDICT:** incorrect\nWHY: No.")?.verdict == .wrong)
        #expect(ActiveReadingParser.grade("I think the answer is fine.") == nil)
        #expect(ActiveReadingParser.grade("VERDICT: maybe\nWHY: hm") == nil)
    }

    @Test func trivialAnswersAreWrongWithoutModel() {
        #expect(ActiveReadingParser.trivialVerdict("не знаю")?.verdict == .wrong)
        #expect(ActiveReadingParser.trivialVerdict("I don't know.")?.verdict == .wrong)
        #expect(ActiveReadingParser.trivialVerdict("Compound interest") == nil)
    }

    @Test func parsesMapLinesWithAnchors() {
        let output = """
        ARGUMENT: Small habits compound over time || Habits are the compound interest of self-improvement
        ARGUMENT: Invented claim || this sentence is not in the passage at all
        ARGUMENT: Daily gains add up || Getting one percent better every day counts for a lot
        DATA: 3 | A study shows plans double exercise || twice as likely to exercise
        EXAMPLE: 1 | No quote here
        COUNTER: Small changes are too slow || small changes are too slow to matter
        """
        let items = ActiveReadingParser.mapItems(output, chunk: Self.chunk, chunkOffset: 0, spine: 2)
        #expect(items.map(\.kind) == [.argument, .argument, .data, .counter])
        // Номер довода модели (3) → второй оставленный довод.
        #expect(items[2].parent == 2)
    }

    @Test func parsesThesis() throws {
        let thesis = try #require(ActiveReadingParser.thesis("THESIS: Tiny habits shape who we become.\nBASED: 2"))
        #expect(thesis.text == "Tiny habits shape who we become.")
        #expect(thesis.based == 2)
    }
}

@Suite("Активное чтение: карта, повторение, главы")
struct ActiveReadingLogicTests {
    func anchor(_ offset: Int, spine: Int = 0) -> TextAnchor { TextAnchor(spine: spine, offset: offset, length: 10) }

    @Test func buildsTreeAndRoundTrips() throws {
        let chunks: [[ArgumentMapBuilder.Item]] = [
            [
                .init(kind: .argument, text: "A1", anchor: anchor(0)),
                .init(kind: .example, text: "E for A1", anchor: anchor(10), parent: 1),
                .init(kind: .argument, text: "A2", anchor: anchor(20)),
                .init(kind: .data, text: "D for A2", anchor: anchor(30), parent: nil),
            ],
            [
                .init(kind: .example, text: "E without parent", anchor: anchor(40), parent: 5),
                .init(kind: .counter, text: "C", anchor: anchor(50)),
                .init(kind: .argument, text: "a1", anchor: anchor(60)),
            ],
        ]
        let map = ArgumentMapBuilder.build(spine: 0, title: "Глава", chunks: chunks, thesis: ("Thesis", 2))
        let root = try #require(map.thesis)
        #expect(root.text == "Thesis")
        #expect(root.anchor == anchor(20))
        #expect(root.children.map(\.text) == ["A1", "A2", "C"])
        #expect(root.children[0].children.map(\.text) == ["E for A1"])
        #expect(root.children[1].children.map(\.text) == ["D for A2", "E without parent"])
        #expect(map.flattened.map(\.depth) == [0, 1, 2, 1, 2, 2, 1])

        let data = try JSONEncoder().encode(map)
        #expect(try JSONDecoder().decode(ArgumentMap.self, from: data) == map)
    }

    @Test func emptyMapWhenNothingFound() {
        let map = ArgumentMapBuilder.build(spine: 4, title: "", chunks: [[], []], thesis: nil)
        #expect(map.isEmpty)
        #expect(BookArgumentSummary(maps: [map]).rows.first?.thesis == nil)
    }

    @Test func thesisFallsBackToFirstArgument() {
        let map = ArgumentMapBuilder.build(spine: 0, title: "", chunks: [[.init(kind: .argument, text: "Only", anchor: anchor(5))]],
                                           thesis: nil)
        #expect(map.thesis?.text == "Only")
    }

    static var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    @Test func schedulingAfterFirstAnswer() throws {
        let calendar = Self.calendar
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: now))!
        #expect(ComprehensionReview.schedule(after: .correct, at: now, calendar: calendar) == nil)
        let wrong = try #require(ComprehensionReview.schedule(after: .wrong, at: now, calendar: calendar))
        #expect(wrong.due == tomorrow)
        #expect(!wrong.isDue(on: now, calendar: calendar))
        let partial = try #require(ComprehensionReview.schedule(after: .partial, at: now, calendar: calendar))
        #expect(partial.due == tomorrow)
        // Частично, потом верно — через шесть дней: «через день, потом через неделю».
        let next = ComprehensionReview.reviewed(partial, verdict: .correct, at: tomorrow, calendar: calendar)
        #expect(next.interval == 6)
        // Снова неверно — опять завтра.
        let lapse = ComprehensionReview.reviewed(next, verdict: .wrong, at: tomorrow, calendar: calendar)
        #expect(lapse.due == calendar.date(byAdding: .day, value: 1, to: tomorrow))
        #expect(lapse.repetitions == 0)
    }

    func question(_ text: String, spine: Int = 0, kind: QuizKind = .fact) -> QuizQuestion {
        QuizQuestion(kind: kind, text: text, answer: "a", anchor: anchor(0, spine: spine), source: "s")
    }

    @Test func stateRecordsAnswersAndKeepsHistory() throws {
        let calendar = Self.calendar
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var state = ActiveReadingState(isEnabled: true)
        state.setQuestions([question("Q1"), question("Q2", kind: .connection)], spine: 0, title: "One")
        let q1 = question("Q1").id
        state.recordAnswer(q1, answer: "x", verdict: .wrong, explanation: "no", at: now, calendar: calendar)
        state.recordAnswer(question("Q2").id, answer: "y", verdict: .correct, explanation: "", at: now, calendar: calendar)
        // Новая выдача без Q1: отвеченный Q1 не теряется.
        state.setQuestions([question("Q3")], spine: 0, title: "One")
        #expect(state.chapter(0)?.questions.map(\.question.text) == ["Q3", "Q1", "Q2"])
        #expect(state.record(q1)?.card != nil)

        let later = calendar.date(byAdding: .day, value: 1, to: now)!
        let due = ComprehensionReview.due([(UUID(), state)], on: later, calendar: calendar)
        #expect(due.map(\.record.id) == [q1])
        state.recordAnswer(q1, answer: "x2", verdict: .correct, explanation: "", at: later, calendar: calendar)
        #expect(state.record(q1)?.attempts.last?.isReview == true)
        #expect(state.record(q1)?.firstVerdict == .wrong)

        let decoded = ActiveReadingState.decode(state.encoded())
        #expect(decoded == state)
        #expect(ActiveReadingState.decode(Data("garbage".utf8)) == ActiveReadingState())
    }

    @Test func statsCountFirstAnswers() {
        var state = ActiveReadingState()
        state.setQuestions([question("A"), question("B", kind: .connection), question("C", kind: .application)], spine: 1, title: "T")
        let now = Date()
        state.recordAnswer(question("A").id, answer: "1", verdict: .correct, explanation: "", at: now)
        state.recordAnswer(question("B").id, answer: "2", verdict: .partial, explanation: "", at: now)
        state.recordAnswer(question("C").id, answer: "3", verdict: .wrong, explanation: "", at: now)
        let stats = ComprehensionStats(state: state)
        #expect(stats.answered == 3)
        #expect(stats.score == 0.5)
        #expect(stats.inReview == 2)
        #expect(stats.weakestKind == .application)
    }

    @Test func chapterCompletionNeedsTheEnd() {
        var completion = ChapterCompletion()
        completion.note(spine: 2, fraction: 0.5)
        #expect(!completion.finished(leaving: 2, to: 3, length: 10_000))
        completion.note(spine: 2, fraction: 0.95)
        completion.note(spine: 2, fraction: 0.3)
        #expect(completion.finished(leaving: 2, to: 3, length: 10_000))
        // Прыжок через главы и короткая глава — не «дочитал».
        #expect(!completion.finished(leaving: 2, to: 5, length: 10_000))
        #expect(!completion.finished(leaving: 2, to: 3, length: 300))
        completion.note(spine: 9, fraction: 1)
        #expect(completion.finishedLast(spine: 9, chapterCount: 10, length: 5000))
        #expect(ChapterCompletion.isRead(spine: 4, limitSpine: 5, finished: []))
        #expect(!ChapterCompletion.isRead(spine: 5, limitSpine: 5, finished: []))
        #expect(ChapterCompletion.isRead(spine: 5, limitSpine: 5, finished: [5]))
    }

    @Test func nonfictionByTags() {
        #expect(NonfictionGenre.isLikely(tags: ["Психология", "Саморазвитие"]))
        #expect(NonfictionGenre.isLikely(tags: ["Non-fiction"]))
        #expect(NonfictionGenre.isLikely(tags: ["History"]))
        #expect(!NonfictionGenre.isLikely(tags: ["Historical fiction", "History"]))
        #expect(!NonfictionGenre.isLikely(tags: ["Science fiction"]))
        #expect(!NonfictionGenre.isLikely(tags: ["Фэнтези"]))
        #expect(!NonfictionGenre.isLikely(tags: []))
    }

    @Test func questionPlanSpreadsKindsOverChunks() {
        #expect(ActiveReadingEngine.plan(chunkCount: 1, kinds: QuizKind.allCases).map(\.chunk) == [0])
        #expect(ActiveReadingEngine.plan(chunkCount: 1, kinds: QuizKind.allCases)[0].kinds == QuizKind.allCases)
        #expect(ActiveReadingEngine.plan(chunkCount: 2, kinds: QuizKind.allCases).map(\.kinds) == [[.fact, .application], [.connection]])
        #expect(ActiveReadingEngine.plan(chunkCount: 9, kinds: QuizKind.allCases).map(\.chunk) == [0, 4, 8])
        #expect(ActiveReadingEngine.plan(chunkCount: 0, kinds: QuizKind.allCases).isEmpty)
    }
}

@Suite("Активное чтение: движок и экспорт")
struct ActiveReadingEngineTests {
    static let text = String(repeating: ActiveReadingParsingTests.chunk + "\n", count: 6)

    func engine(_ model: FakeActiveReadingModel, dir: URL) -> ActiveReadingEngine {
        let book = RecapBook(key: "k", chapterCount: 1, titles: ["Ch"], language: "en", text: { _ in Self.text })
        return ActiveReadingEngine(book: book, model: model, cache: ActiveReadingCache(book: "k", root: dir), language: "en")
    }

    @Test func questionsAreGroundedAndCached() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = FakeActiveReadingModel { _ in
            """
            QUESTION: What are habits compared to?
            TYPE: fact
            ANSWER: Compound interest.
            QUOTE: Habits are the compound interest of self-improvement

            QUESTION: Why plan?
            TYPE: connection
            ANSWER: Doubles exercise.
            QUOTE: made-up words that are nowhere in this chapter text

            QUESTION: How would you use the one percent rule?
            TYPE: application
            ANSWER: Small daily steps.
            QUOTE: one percent better every day counts for a lot
            """
        }
        let engine = engine(model, dir: dir)
        let questions = try await engine.questions(spine: 0)
        #expect(!questions.isEmpty)
        #expect(questions.allSatisfy { !$0.source.isEmpty })
        #expect(!questions.contains { $0.text == "Why plan?" })
        let count = model.requests.count
        _ = try await engine.questions(spine: 0)
        #expect(model.requests.count == count)
        #expect(await engine.cachedQuestions(spine: 0) == questions)
    }

    @Test func mapAndGrade() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = FakeActiveReadingModel { request in
            if request.prompt.hasPrefix("Claims:") { return "THESIS: Habits compound.\nBASED: 1" }
            if request.prompt.hasPrefix("Question:") { return "VERDICT: partial\nWHY: Half right." }
            return "ARGUMENT: Habits compound || Habits are the compound interest of self-improvement"
        }
        let engine = engine(model, dir: dir)
        let map = try await engine.map(spine: 0, title: "Ch")
        #expect(map.thesis?.text == "Habits compound.")
        #expect(map.thesis?.children.count == 1)
        let q = QuizQuestion(kind: .fact, text: "What?", answer: "Interest", anchor: TextAnchor(spine: 0, offset: 0, length: 5), source: "s")
        let grade = try await engine.grade(q, answer: "Some interest")
        #expect(grade?.verdict == .partial)
        #expect(grade?.explanation == "Half right.")
    }

    @Test func obsidianExportHasActiveReadingSection() {
        var state = ActiveReadingState(isEnabled: true)
        let q = QuizQuestion(kind: .fact, text: "What are habits?", answer: "Compound interest", anchor: TextAnchor(spine: 0, offset: 0, length: 5),
                             source: "Habits are the compound interest.")
        state.setQuestions([q], spine: 0, title: "Первая")
        state.recordAnswer(q.id, answer: "Interest", verdict: .partial, explanation: "Почти.", at: Date())
        state.setMap(ArgumentMapBuilder.build(spine: 0, title: "Первая",
                                              chunks: [[.init(kind: .argument, text: "Habits compound", anchor: q.anchor)]],
                                              thesis: ("Main", 1)))
        let record = BookRecord(title: "Atomic", authors: ["J"], format: .epub, fileName: "a.epub", fileSize: 1, contentHash: "h", hasCover: false)
        let document = NotesDocument(record: record, annotations: BookAnnotations(), chapterTitles: [:], activeReading: state)
        #expect(!document.isEmpty)
        let markdown = ObsidianExporter.markdown(document)
        #expect(markdown.contains("> [!question] What are habits?"))
        #expect(markdown.contains("Compound interest"))
        #expect(markdown.contains("- **"))
        #expect(markdown.contains("  - _"))
        let plain = NotesDocument(record: record, annotations: BookAnnotations(), chapterTitles: [:])
        #expect(plain.fingerprint != document.fingerprint)
        #expect(!ObsidianExporter.markdown(plain).contains("[!question]"))
    }
}
