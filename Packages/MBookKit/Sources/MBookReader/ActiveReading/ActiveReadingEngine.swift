import Foundation
import MBookLibrary

/// Сгенерированные вопросы и карты на диске, файл на книгу:
///
///     Caches/active-reading/<книга>.json — { "версия|вид|язык|глава|отпечаток": JSON }
///
/// Ключ — отпечаток текста главы: правка книги или парсера — просто промах.
/// Кэш расходный; то, что читатель уже видел, лежит в файле книги.
public actor ActiveReadingCache {
    static let version = 1

    public nonisolated let fileURL: URL
    private var entries: [String: String]?

    public init(book: String, root: URL? = nil) {
        let base = root ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("active-reading", isDirectory: true)
        fileURL = base.appendingPathComponent(book.replacingOccurrences(of: "/", with: "_") + ".json")
    }

    public enum Kind: String, Sendable {
        case questions = "q"
        case map = "m"
    }

    static func key(_ kind: Kind, language: String, spine: Int, text: String) -> String {
        "\(version)|\(kind.rawValue)|\(language)|\(spine)|\(RecapText.hash(text))"
    }

    func value<T: Decodable>(_ type: T.Type, for key: String) -> T? {
        guard let json = load()[key] else { return nil }
        return try? JSONDecoder().decode(type, from: Data(json.utf8))
    }

    func store<T: Encodable>(_ value: T, for key: String) {
        guard let data = try? JSONEncoder().encode(value), let json = String(data: data, encoding: .utf8) else { return }
        var all = load()
        all[key] = json
        entries = all
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(all).write(to: fileURL, options: .atomic)
        } catch {
            // Кэш расходный: не записался — посчитаем в следующий раз.
        }
    }

    public func clear() {
        entries = [:]
        try? FileManager.default.removeItem(at: fileURL)
    }

    private func load() -> [String: String] {
        if let entries { return entries }
        let loaded = (try? Data(contentsOf: fileURL)).flatMap { try? JSONDecoder().decode([String: String].self, from: $0) } ?? [:]
        entries = loaded
        return loaded
    }
}

/// Вопросы и карта аргументов главы — моделью на устройстве, по кускам главы.
/// Глава уходит в модель целиком только тогда, когда показывать результат можно
/// будет после её конца: вопросы показываются, когда глава дочитана, карта —
/// только по дочитанным главам (ADR-110).
public actor ActiveReadingEngine {
    public let book: RecapBook
    private let model: any RecapLanguageModel
    private let cache: ActiveReadingCache
    /// Язык вопросов и объяснений.
    public let language: String
    private let budget: RecapBudget
    /// Сколько кусков длинной главы читаем для карты: равномерная выборка.
    private let maxMapChunks: Int

    public init(book: RecapBook, model: any RecapLanguageModel, cache: ActiveReadingCache, language: String,
                budget: RecapBudget? = nil, maxMapChunks: Int = 6) {
        self.book = book
        self.model = model
        self.cache = cache
        self.language = language
        self.budget = budget ?? .forLanguage(book.language)
        self.maxMapChunks = max(maxMapChunks, 1)
    }

    /// Длина главы в UTF-16 — для «глава дочитана».
    public func length(of spine: Int) async -> Int {
        await book.text(spine).utf16.count
    }

    // MARK: - Вопросы

    /// Есть ли вопросы главы в кэше — без запросов к модели.
    public func cachedQuestions(spine: Int) async -> [QuizQuestion]? {
        let text = await book.text(spine)
        return await cache.value([QuizQuestion].self, for: ActiveReadingCache.key(.questions, language: language, spine: spine, text: text))
    }

    /// Три вопроса по главе: факт, связь, применение. Пустой массив — глава
    /// короткая или модель ничего пригодного не дала (это тоже кэшируется).
    public func questions(spine: Int) async throws -> [QuizQuestion] {
        let text = await book.text(spine)
        let key = ActiveReadingCache.key(.questions, language: language, spine: spine, text: text)
        if let cached = await cache.value([QuizQuestion].self, for: key) { return cached }
        guard text.utf16.count >= ChapterCompletion.minimumLength else { return [] }
        let chunks = RecapText.chunks(of: text, spineIndex: spine, size: budget.chunk)
        var result: [QuizQuestion] = []
        for plan in Self.plan(chunkCount: chunks.count, kinds: QuizKind.allCases) {
            try Task.checkCancellation()
            let chunk = chunks[plan.chunk]
            let output: String
            do {
                output = try await respond(ActiveReadingPrompts.questions(chunk.text, kinds: plan.kinds, language: language))
            } catch RecapModelError.refused {
                continue
            }
            let drafts = ActiveReadingParser.questions(output)
            result += ActiveReadingParser.grounded(drafts, wanted: plan.kinds, chunk: chunk.text,
                                                   chunkOffset: chunk.range.location, spine: spine)
        }
        result.sort { ($0.anchor.offset, $0.kind.rawValue) < ($1.anchor.offset, $1.kind.rawValue) }
        await cache.store(result, for: key)
        return result
    }

    /// Какие типы вопросов из какого куска: куски берутся равномерно по главе,
    /// типы раскладываются по ним по порядку. Глава в один кусок — все три из него.
    static func plan(chunkCount: Int, kinds: [QuizKind]) -> [(chunk: Int, kinds: [QuizKind])] {
        guard chunkCount > 0, !kinds.isEmpty else { return [] }
        let picks = min(chunkCount, kinds.count)
        let indices = (0..<picks).map { picks == 1 ? 0 : ($0 * (chunkCount - 1)) / (picks - 1) }
        var plan = indices.map { (chunk: $0, kinds: [QuizKind]()) }
        for (number, kind) in kinds.enumerated() { plan[number % picks].kinds.append(kind) }
        return plan
    }

    // MARK: - Оценка

    /// Оценка ответа. nil — модель ответила не по формату: оценит себя читатель.
    public func grade(_ question: QuizQuestion, answer: String) async throws -> ActiveReadingParser.Grade? {
        try await ActiveReadingGrader.grade(question, answer: answer, language: language, model: model)
    }

    // MARK: - Карта аргументов

    public func cachedMap(spine: Int) async -> ArgumentMap? {
        let text = await book.text(spine)
        return await cache.value(ArgumentMap.self, for: ActiveReadingCache.key(.map, language: language, spine: spine, text: text))
    }

    public func map(spine: Int, title: String) async throws -> ArgumentMap {
        let text = await book.text(spine)
        let key = ActiveReadingCache.key(.map, language: language, spine: spine, text: text)
        if let cached = await cache.value(ArgumentMap.self, for: key) { return cached }
        let chunks = Self.sample(RecapText.chunks(of: text, spineIndex: spine, size: budget.chunk), max: maxMapChunks)
        var found: [[ArgumentMapBuilder.Item]] = []
        for chunk in chunks {
            try Task.checkCancellation()
            do {
                let output = try await respond(ActiveReadingPrompts.map(chunk.text, language: language))
                found.append(ActiveReadingParser.mapItems(output, chunk: chunk.text, chunkOffset: chunk.range.location, spine: spine))
            } catch RecapModelError.refused {
                continue
            }
        }
        let arguments = found.flatMap { $0 }.filter { $0.kind == .argument }.map(\.text)
        var thesis: (text: String, based: Int?)?
        if !arguments.isEmpty {
            let claims = Array(arguments.prefix(12))
            do {
                thesis = ActiveReadingParser.thesis(try await respond(ActiveReadingPrompts.thesis(arguments: claims, title: title, language: language)))
            } catch RecapModelError.refused {
                thesis = nil
            }
        }
        let map = ArgumentMapBuilder.build(spine: spine, title: title, chunks: found, thesis: thesis)
        await cache.store(map, for: key)
        return map
    }

    /// Равномерная выборка кусков длинной главы — определяется только текстом.
    static func sample(_ chunks: [RecapText.Chunk], max count: Int) -> [RecapText.Chunk] {
        guard chunks.count > count else { return chunks }
        return (0..<count).map { chunks[$0 * chunks.count / count] }
    }

    private func respond(_ request: RecapRequest) async throws -> String {
        try await model.respond(request)
    }
}

/// Оценка ответа — и в книге, и при повторении вне книги, где движка нет: всё
/// нужное лежит в самом вопросе (ответ по тексту и абзац-источник).
public enum ActiveReadingGrader {
    public static func grade(_ question: QuizQuestion, answer: String, language: String,
                             model: any RecapLanguageModel) async throws -> ActiveReadingParser.Grade? {
        if let trivial = ActiveReadingParser.trivialVerdict(answer) { return trivial }
        let request = ActiveReadingPrompts.grade(question: question.text, reference: question.answer, source: question.source,
                                                 answer: answer, language: language)
        return ActiveReadingParser.grade(try await model.respond(request))
    }
}
