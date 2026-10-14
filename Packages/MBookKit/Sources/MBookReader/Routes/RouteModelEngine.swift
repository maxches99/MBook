import Foundation
import MBookLibrary
import MBookTypeset

/// Ответы модели для маршрутов на диске, файл на книгу:
///
///     Caches/routes/<книга>.json — { "версия|вид|отпечаток выборки": "ответ" }
///
/// Как у конспектов (ADR-043): ключ — отпечаток ровно того текста, что видела модель;
/// правка книги — промах, потерянный кэш — пересчёт.
public actor RouteCache {
    static let version = 1

    public nonisolated let fileURL: URL
    private var entries: [String: String]?
    private var isDirty = false

    public init(book: String, root: URL? = nil) {
        let base = root ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("routes", isDirectory: true)
        fileURL = base.appendingPathComponent("\(book.replacingOccurrences(of: "/", with: "_")).json")
    }

    public static func key(_ kind: String, text: String) -> String {
        "\(version)|\(kind)|\(RecapText.hash(text))"
    }

    public func answer(_ key: String) -> String? { load()[key] }

    public func store(_ answer: String, for key: String) {
        var all = load()
        all[key] = answer
        entries = all
        isDirty = true
    }

    public func flush() {
        guard isDirty, let entries else { return }
        isDirty = false
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(entries).write(to: fileURL, options: .atomic)
        } catch {
            // Кэш расходный.
        }
    }

    private func load() -> [String: String] {
        if let entries { return entries }
        let loaded = (try? Data(contentsOf: fileURL)).flatMap { try? JSONDecoder().decode([String: String].self, from: $0) } ?? [:]
        entries = loaded
        return loaded
    }
}

/// Модель на устройстве для маршрутов (ADR-108): чья это глава и когда она происходит.
/// Модель видит не всю главу, а выборку — начало и кусок из середины: окно у неё
/// маленькое, а точка зрения и время обычно ясны с первых страниц.
public actor RouteModelEngine {
    /// Не больше стольких глав за один разбор: «Война и мир» — 361 глава, это и так
    /// сотни запросов.
    public static let maxUnits = 400

    private let model: any RecapLanguageModel
    private let cache: RouteCache
    private let language: String
    private let budget: RecapBudget

    public init(model: any RecapLanguageModel, cache: RouteCache, language: String) {
        self.model = model
        self.cache = cache
        self.language = language
        budget = .forLanguage(language)
    }

    public typealias Progress = @Sendable (_ done: Int, _ total: Int) -> Void

    /// Выборка главы для модели: начало (две трети бюджета) и кусок из середины.
    public static func sample(of text: String, size: Int) -> String {
        let string = text as NSString
        guard string.length > size else { return text }
        let head = RecapText.prefix(text, utf16: size * 2 / 3)
        let middleStart = string.length / 2
        let middle = RecapText.prefix(string.substring(from: middleStart), utf16: size / 3)
        return head + "\n…\n" + middle
    }

    // MARK: - Чья глава

    /// Владельцы глав: id единицы → имя из «Имён» (как записано там). `generate: false` —
    /// только из кэша, без запросов. Глава без ясной точки зрения — без владельца.
    public func owners(
        of units: [RouteUnit], text: @Sendable (RouteUnit) async -> String, names: [NameIndex.Entry],
        generate: Bool, progress: Progress = { _, _ in }
    ) async throws -> [String: String] {
        let units = Array(units.prefix(Self.maxUnits))
        let resolver = NameResolver(names)
        var result: [String: String] = [:]
        for (number, unit) in units.enumerated() {
            try Task.checkCancellation()
            let sample = Self.sample(of: await text(unit), size: budget.chunk)
            guard !sample.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            let candidates = RelationsEngine.namesPresent(in: sample, among: names, limit: 12)
            let key = RouteCache.key("pov", text: candidates.joined(separator: ",") + "\n" + sample)
            var answer = await cache.answer(key)
            if answer == nil, generate {
                answer = try await ask(RoutePrompts.owner(sample, names: candidates, language: language))
                await cache.store(answer ?? "", for: key)
            }
            if let answer, let name = RoutePrompts.parseOwner(answer), let entry = resolver.entry(for: name),
               RoutePrompts.isPresent(entry, in: sample) {
                result[unit.id] = entry.name
            }
            progress(number + 1, units.count)
            if number % 10 == 9 { await cache.flush() }
        }
        await cache.flush()
        return result
    }

    // MARK: - Когда происходит

    public func chronology(
        of units: [RouteUnit], text: @Sendable (RouteUnit) async -> String, generate: Bool, progress: Progress = { _, _ in }
    ) async throws -> [String: ChronologyMark] {
        let units = Array(units.prefix(Self.maxUnits))
        var result: [String: ChronologyMark] = [:]
        for (number, unit) in units.enumerated() {
            try Task.checkCancellation()
            let sample = Self.sample(of: await text(unit), size: budget.chunk)
            guard !sample.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            let key = RouteCache.key("time", text: sample)
            var answer = await cache.answer(key)
            if answer == nil, generate {
                answer = try await ask(RoutePrompts.time(sample, title: unit.title))
                await cache.store(answer ?? "", for: key)
            }
            if let answer { result[unit.id] = ChronologyMark.parse(answer) }
            progress(number + 1, units.count)
            if number % 10 == 9 { await cache.flush() }
        }
        await cache.flush()
        return result
    }

    /// Запрос с теми же правилами, что у пересказа: отказ фильтра — пустой ответ,
    /// не влезло — выборка вдвое короче.
    private func ask(_ request: RecapRequest) async throws -> String {
        do {
            return try await model.respond(request)
        } catch RecapModelError.refused {
            return ""
        } catch RecapModelError.contextOverflow {
            let shorter = RecapRequest(kind: request.kind, instructions: request.instructions,
                                       prompt: RecapText.prefix(request.prompt, utf16: request.prompt.utf16.count / 2),
                                       maxTokens: request.maxTokens)
            return (try? await model.respond(shorter)) ?? ""
        }
    }
}

/// Инструкции — по-английски, как у пересказа; ответ — одна строка с меткой.
enum RoutePrompts {
    static func owner(_ sample: String, names: [String], language: String) -> RecapRequest {
        let known = names.isEmpty ? "" : "Characters in this passage: " + names.joined(separator: ", ") + ".\n\n"
        return RecapRequest(
            kind: .route,
            instructions: """
            You read the opening of a chapter of a novel and say whose chapter it is: the character whose point of view \
            the chapter follows (whose thoughts and perceptions we share), or, if there is no such character, the main \
            character of the scene. \(RecapPrompts.rules) Answer with exactly one line: `POV: Name`, with the name exactly as \
            written in the passage, or `POV: none` if no single character is central. A first-person narrator without a \
            name in the passage is `POV: none`.
            """,
            prompt: known + "Passage:\n" + sample,
            maxTokens: 24
        )
    }

    static func time(_ sample: String, title: String) -> RecapRequest {
        RecapRequest(
            kind: .route,
            instructions: """
            You estimate when the events of a chapter of a novel take place compared with the main storyline. \
            \(RecapPrompts.rules) Answer with exactly one line: `TIME: <year>` if the passage states the year; \
            `TIME: MAIN` if it continues the main storyline; `TIME: BEFORE <number> <days|weeks|months|years>` for a \
            flashback, with how long before the main storyline; `TIME: AFTER <number> <days|weeks|months|years>` for a \
            flash-forward; `TIME: UNKNOWN` if the passage does not tell.
            """,
            prompt: (title.isEmpty ? "" : "Chapter title: \(title)\n\n") + "Passage:\n" + sample,
            maxTokens: 24
        )
    }

    /// `POV: Арья` → «Арья»; `POV: none` и болтовня — nil.
    static func parseOwner(_ response: String) -> String? {
        for raw in response.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: "-*•>`")))
            guard line.lowercased().hasPrefix("pov:") else { continue }
            let name = line.dropFirst(4).trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: ".\"«»`")))
            let lower = name.lowercased()
            guard !name.isEmpty, !["none", "unknown", "narrator", "n/a", "нет"].contains(lower) else { return nil }
            return name
        }
        return nil
    }

    /// Имя есть в самой выборке: модель не приносит героя «из памяти о книге».
    static func isPresent(_ entry: NameIndex.Entry, in sample: String) -> Bool {
        sample.lowercased().contains(entry.stem.lowercased())
    }
}
