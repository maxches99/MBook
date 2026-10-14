import Foundation
import MBookDomain
import MBookTypeset

/// Книга для пересказа: тексты глав и их названия. Текст — тот же, что у поиска:
/// без переносов, в единицах `ReadingLocator`.
public struct RecapBook: Sendable {
    /// Ключ книги для кэша конспектов (отпечаток файла).
    public let key: String
    public let chapterCount: Int
    public let titles: [String]
    /// Код языка книги: «en», «de»…
    public let language: String
    public let text: @Sendable (Int) async -> String

    public init(key: String, chapterCount: Int, titles: [String], language: String, text: @escaping @Sendable (Int) async -> String) {
        self.key = key
        self.chapterCount = chapterCount
        self.titles = titles
        self.language = language
        self.text = text
    }

    func title(_ spine: Int) -> String {
        titles.indices.contains(spine) ? titles[spine] : ""
    }
}

public enum RecapMode: String, Sendable, CaseIterable, Identifiable {
    case brief, detailed
    public var id: String { rawValue }
}

/// Где сейчас работа — для строки «Читаю главу 5 из 12».
public enum RecapStage: Sendable, Equatable {
    case reading(chapter: Int, of: Int)
    case writing
}

public enum RecapError: Error, Equatable, Sendable {
    /// До места чтения нет текста — пересказывать нечего.
    case nothingRead
    /// Глава ещё не прочитана.
    case chapterNotRead
}

/// Иерархический пересказ: кусок главы → конспект, конспекты главы → конспект
/// главы, конспекты глав → пересказ. Всё — только из текста до места чтения;
/// конспекты кэшируются на диске, и второй пересказ той же книги — один запрос.
public actor RecapEngine {
    public let book: RecapBook
    private let model: any RecapLanguageModel
    private let cache: RecapCache
    private let answerLanguage: String
    private var budget: RecapBudget

    public init(book: RecapBook, model: any RecapLanguageModel, cache: RecapCache, answerLanguage: String, budget: RecapBudget? = nil) {
        self.book = book
        self.model = model
        self.cache = cache
        self.answerLanguage = answerLanguage
        self.budget = budget ?? .forLanguage(book.language)
    }

    public typealias StageHandler = @Sendable (RecapStage) -> Void
    public typealias PartialHandler = @Sendable (String) -> Void

    // MARK: - Что было раньше

    public func recap(
        upTo limit: RecapLimit, mode: RecapMode,
        stage: @escaping StageHandler = { _ in }, partial: @escaping PartialHandler = { _ in }
    ) async throws -> String {
        let parts = try await readParts(upTo: limit)
        guard let last = parts.last else { throw RecapError.nothingRead }
        var notes: [String] = []
        for (number, part) in parts.enumerated() {
            stage(.reading(chapter: number + 1, of: parts.count))
            let summary = try await chapterSummary(spine: part.spine, text: part.text)
            if !summary.isEmpty { notes.append(Self.labelled(book.title(part.spine), summary)) }
        }
        stage(.writing)
        return try await withOverflowRetry {
            let tail = RecapText.tail(last.text, length: self.budget.tail)
            let material = try await self.fit(notes, into: self.budget.input - tail.utf16.count)
            let request = RecapPrompts.recap(notes: material, tail: tail, mode: mode, language: self.answerLanguage)
            return try await self.generate(request, partial: partial)
        }
    }

    /// «Напомни о главе N» — только о прочитанной главе и только до места чтения.
    public func chapterRecap(
        spine: Int, upTo limit: RecapLimit,
        stage: @escaping StageHandler = { _ in }, partial: @escaping PartialHandler = { _ in }
    ) async throws -> String {
        let text = await book.text(spine)
        guard let part = RecapText.readPart(of: text, spineIndex: spine, limit: limit),
              !part.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw RecapError.chapterNotRead }
        stage(.reading(chapter: 1, of: 1))
        let isPartial = spine == limit.spineIndex && part.utf16.count < text.utf16.count
        return try await withOverflowRetry {
            let material: [String]
            if part.utf16.count <= self.budget.input {
                // Короткая глава — модели лучше видеть сам текст, а не конспекты.
                material = [part]
            } else {
                let chunks = RecapText.chunks(of: part, spineIndex: spine, size: self.budget.chunk)
                var notes: [String] = []
                for chunk in chunks {
                    try Task.checkCancellation()
                    let note = try await self.chunkSummary(chunk)
                    if !note.isEmpty { notes.append(note) }
                }
                material = try await self.fit(notes, into: self.budget.input)
            }
            stage(.writing)
            let request = RecapPrompts.chapter(title: self.book.title(spine), material: material, isPartial: isPartial,
                                               language: self.answerLanguage)
            return try await self.generate(request, partial: partial)
        }
    }

    /// Конспект главы заранее — пока читатель читает следующую. Только глав,
    /// целиком оставшихся позади места чтения.
    public func prepareChapter(_ spine: Int, upTo limit: RecapLimit) async throws {
        guard spine < limit.spineIndex else { return }
        let text = await book.text(spine)
        // По маршруту глава может быть прочитана не вся — конспект целой главы не готовим.
        if let route = limit.route, !route.contains(spine: spine, start: 0, end: text.utf16.count) { return }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        _ = try await chapterSummary(spine: spine, text: text)
    }

    // MARK: - Вопросы

    /// Ответ по тексту до места чтения: выдержки со словами вопроса, готовые
    /// конспекты прочитанных глав и последние строки перед местом чтения.
    public func answer(
        _ question: String, upTo limit: RecapLimit, names: [NameIndex.Entry] = [],
        stage: @escaping StageHandler = { _ in }, partial: @escaping PartialHandler = { _ in }
    ) async throws -> String {
        stage(.reading(chapter: 1, of: 1))
        let parts = try await readParts(upTo: limit)
        guard !parts.isEmpty else { throw RecapError.nothingRead }
        let request = try await questionRequest(question, parts: parts, limit: limit, names: names)
        stage(.writing)
        do {
            return try await generate(request, partial: partial)
        } catch RecapModelError.contextOverflow {
            let saved = budget
            budget = budget.halved
            defer { budget = saved }
            let smaller = try await questionRequest(question, parts: parts, limit: limit, names: names)
            return try await generate(smaller, partial: partial)
        }
    }

    /// Промпт для вопроса — отдельно, чтобы тесты видели, что в него попадает.
    func questionRequest(
        _ question: String, parts: [(spine: Int, text: String)], limit: RecapLimit, names: [NameIndex.Entry]
    ) async throws -> RecapRequest {
        // Имена, впервые встреченные дальше места чтения, не нужны: до места чтения их нет.
        let known = names.filter { ($0.firstSpine, $0.firstOffset) < (limit.spineIndex, limit.offset) }
        let keywords = QuestionContext.keywords(in: question, names: known)
        let tail = parts.last.map { RecapText.tail($0.text, length: budget.tail) } ?? ""
        let fragments = QuestionContext.fragments(for: keywords, in: parts, budget: budget.fragments)
            .map { Self.labelled(book.title($0.spineIndex), $0.text) }

        // Конспекты — только готовые (без новых запросов) и только прочитанного:
        // ключ считается от прочитанного текста, чужой конспект не найдётся.
        var notes: [String] = []
        var used = 0
        for (index, part) in parts.enumerated().reversed() {
            guard let summary = await cache.summary(RecapCache.key(.chapter, spine: part.spine, text: part.text)),
                  !summary.isEmpty else { continue }
            let lower = summary.lowercased()
            let relevant = keywords.contains { lower.contains($0.stem) } || index >= parts.count - 2
            guard relevant, used + summary.utf16.count <= budget.summaries else { continue }
            used += summary.utf16.count
            notes.insert(Self.labelled(book.title(part.spine), summary), at: 0)
        }
        return RecapPrompts.answer(question: question, notes: notes, fragments: fragments, tail: tail, language: answerLanguage)
    }

    // MARK: - Прочитанное

    /// Номера прочитанных глав с текстом — для «Напомни о главе…».
    public func readChapters(upTo limit: RecapLimit) async -> [Int] {
        (try? await readParts(upTo: limit).map(\.spine)) ?? []
    }

    /// Главы до места чтения, текущая — обрезанная по нему. Пустые (обложка,
    /// картинки) пропускаем.
    func readParts(upTo limit: RecapLimit) async throws -> [(spine: Int, text: String)] {
        guard book.chapterCount > 0 else { return [] }
        var result: [(spine: Int, text: String)] = []
        for spine in limit.chaptersInReadingOrder(count: book.chapterCount) {
            try Task.checkCancellation()
            let text = await book.text(spine)
            guard let part = RecapText.readPart(of: text, spineIndex: spine, limit: limit),
                  !part.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            result.append((spine, part))
        }
        return result
    }

    // MARK: - Конспекты

    func chapterSummary(spine: Int, text: String) async throws -> String {
        let key = RecapCache.key(.chapter, spine: spine, text: text)
        if let cached = await cache.summary(key) { return cached }
        var notes: [String] = []
        for chunk in RecapText.chunks(of: text, spineIndex: spine, size: budget.chunk) {
            try Task.checkCancellation()
            let note = try await chunkSummary(chunk)
            if !note.isEmpty { notes.append(note) }
        }
        let summary: String
        switch notes.count {
        case 0: summary = ""
        case 1: summary = notes[0]
        default: summary = try await reduce(notes, spine: spine, sentences: 5)
        }
        await cache.store(summary, for: key)
        return summary
    }

    func chunkSummary(_ chunk: RecapText.Chunk) async throws -> String {
        let key = RecapCache.key(.chunk, spine: chunk.spineIndex, text: chunk.text)
        if let cached = await cache.summary(key) { return cached }
        let summary: String
        do {
            summary = try await model.respond(RecapPrompts.chunk(chunk.text, language: book.language)).trimmed
        } catch RecapModelError.refused {
            // Фильтр модели не пропустил кусок — без него, но дальше.
            summary = ""
        } catch RecapModelError.contextOverflow where chunk.range.length > 200 {
            // Не влезло — пополам, и конспекты половинок подряд.
            var halves: [String] = []
            for half in RecapText.chunks(of: chunk.text, spineIndex: chunk.spineIndex, size: chunk.range.length / 2 + 1) {
                let shifted = RecapText.Chunk(spineIndex: half.spineIndex,
                                              range: NSRange(location: chunk.range.location + half.range.location, length: half.range.length),
                                              text: half.text)
                halves.append(try await chunkSummary(shifted))
            }
            summary = halves.filter { !$0.isEmpty }.joined(separator: " ")
        }
        await cache.store(summary, for: key)
        return summary
    }

    /// Свести конспекты в один: если все не влезают в запрос — по группам, и
    /// так, пока не останется один.
    func reduce(_ notes: [String], spine: Int, sentences: Int) async throws -> String {
        var level = notes
        while level.count > 1 {
            try Task.checkCancellation()
            let groups = Self.groups(level, limit: budget.input)
            var next: [String] = []
            for group in groups {
                if group.count == 1 {
                    next.append(group[0])
                    continue
                }
                let joined = group.joined(separator: "\n\n")
                let key = RecapCache.key(.group, spine: spine, text: joined)
                if let cached = await cache.summary(key) {
                    next.append(cached)
                    continue
                }
                let merged = try await model.respond(RecapPrompts.merge(group, sentences: sentences, language: book.language)).trimmed
                await cache.store(merged, for: key)
                next.append(merged)
            }
            // Страховка от зацикливания: если сократить не вышло, склеиваем.
            if next.count >= level.count { return next.joined(separator: " ") }
            level = next
        }
        return level.first ?? ""
    }

    /// Конспекты глав для итогового запроса: если не влезают — сводим соседние
    /// главы вместе, пока не влезут.
    func fit(_ notes: [String], into limit: Int) async throws -> [String] {
        var level = notes
        while Self.length(level) > limit, level.count > 1 {
            try Task.checkCancellation()
            let groups = Self.groups(level, limit: max(limit / 2, 200))
            var next: [String] = []
            for group in groups {
                if group.count == 1 {
                    next.append(group[0])
                    continue
                }
                let joined = group.joined(separator: "\n\n")
                let key = RecapCache.key(.group, spine: -1, text: joined)
                if let cached = await cache.summary(key) {
                    next.append(cached)
                } else {
                    let merged = try await model.respond(RecapPrompts.merge(group, sentences: 6, language: book.language)).trimmed
                    await cache.store(merged, for: key)
                    next.append(merged)
                }
            }
            if next.count >= level.count { break }
            level = next
        }
        // Последний рубеж: одна запись длиннее запроса — обрезаем её начало.
        if Self.length(level) > limit, let only = level.last, level.count == 1 {
            level = [RecapText.tail(only, length: limit)]
        }
        return level
    }

    /// Соседние записи — в группы не длиннее `limit`, в каждой хотя бы две,
    /// иначе сведение ничего не сократит.
    static func groups(_ notes: [String], limit: Int) -> [[String]] {
        var groups: [[String]] = []
        var current: [String] = []
        var length = 0
        for note in notes {
            let size = note.utf16.count + 2
            if !current.isEmpty, length + size > limit, current.count >= 2 {
                groups.append(current)
                current = []
                length = 0
            }
            current.append(note)
            length += size
        }
        if !current.isEmpty {
            // Одинокий хвост приклеиваем к предыдущей группе.
            if current.count == 1, !groups.isEmpty { groups[groups.count - 1].append(contentsOf: current) } else { groups.append(current) }
        }
        return groups
    }

    static func length(_ notes: [String]) -> Int {
        notes.reduce(0) { $0 + $1.utf16.count + 2 }
    }

    static func labelled(_ title: String, _ text: String) -> String {
        title.isEmpty ? text : "[\(title)]\n\(text)"
    }

    // MARK: - Запросы

    private func generate(_ request: RecapRequest, partial: PartialHandler) async throws -> String {
        var last = ""
        for try await text in model.stream(request) {
            try Task.checkCancellation()
            last = text
            partial(text)
        }
        // Отмена обрывает поток молча — не выдаём обрывок за ответ.
        try Task.checkCancellation()
        return last.trimmed
    }

    /// Итоговый запрос не влез — ещё раз с половинным бюджетом.
    private func withOverflowRetry(_ body: () async throws -> String) async throws -> String {
        do {
            return try await body()
        } catch RecapModelError.contextOverflow {
            let saved = budget
            budget = budget.halved
            defer { budget = saved }
            return try await body()
        }
    }
}

// MARK: - Подсказки модели

/// Инструкции — по-английски: так модель слушается надёжнее; язык ответа
/// задаётся явно. Название книги и автора модели не сообщаем: иначе она может
/// вспомнить книгу сама — вместе с концовкой.
enum RecapPrompts {
    static let rules = """
    Use only the text you are given. Never use outside knowledge about this book, its author, sequels or adaptations, \
    even if you recognize it. Never guess, predict or hint at what happens later.
    """

    static func chunk(_ text: String, language: String) -> RecapRequest {
        RecapRequest(
            kind: .chunk,
            instructions: """
            You write brief notes on a passage from a novel for a reader who has just read it. \(rules) \
            Mention who is involved and what happens, in order. At most 3 sentences. \
            Write in \(RecapLanguages.englishName(language)).
            """,
            prompt: "Passage:\n\(text)",
            maxTokens: 220
        )
    }

    static func merge(_ notes: [String], sentences: Int, language: String) -> RecapRequest {
        RecapRequest(
            kind: .merge,
            instructions: """
            You combine consecutive notes on parts of a novel into one summary. \(rules) \
            Keep the names and the order of events, drop minor details. At most \(sentences) sentences. \
            Write in \(RecapLanguages.englishName(language)).
            """,
            prompt: "Notes, in order:\n\n" + notes.joined(separator: "\n\n"),
            maxTokens: 320
        )
    }

    static func recap(notes: [String], tail: String, mode: RecapMode, language: String) -> RecapRequest {
        let shape = switch mode {
        case .brief: "Write one paragraph of 4–6 sentences."
        case .detailed: "Write 3–5 short paragraphs following the order of events, naming the main characters and what they want."
        }
        return RecapRequest(
            kind: .recap,
            instructions: """
            A reader is returning to a novel after a break. Remind them what has happened so far, up to the place where \
            they stopped. \(rules) \(shape) Finish with where the story stands at the reader's place: use the last lines \
            for that, but do not copy them. Plain prose, no headings, no lists, no quotes. Write in \(RecapLanguages.englishName(language)).
            """,
            prompt: "Notes on what the reader has read, in order:\n\n" + notes.joined(separator: "\n\n")
                + "\n\nThe last lines before the reader's place:\n" + tail,
            maxTokens: mode == .brief ? 350 : 800
        )
    }

    static func chapter(title: String, material: [String], isPartial: Bool, language: String) -> RecapRequest {
        let what = title.isEmpty ? "a chapter" : "the chapter “\(title)”"
        let scope = isPartial ? " The reader is in the middle of this chapter: retell only the part given." : ""
        return RecapRequest(
            kind: .chapter,
            instructions: """
            Retell \(what) of a novel for a reader who has already read it and wants a reminder.\(scope) \(rules) \
            4–8 sentences in the order of events, plain prose. Write in \(RecapLanguages.englishName(language)).
            """,
            prompt: "Chapter text or notes on it:\n\n" + material.joined(separator: "\n\n"),
            maxTokens: 500
        )
    }

    static func answer(question: String, notes: [String], fragments: [String], tail: String, language: String) -> RecapRequest {
        var prompt = "Question: \(question)\n"
        if !notes.isEmpty { prompt += "\nNotes on chapters already read:\n\n" + notes.joined(separator: "\n\n") + "\n" }
        if !fragments.isEmpty { prompt += "\nExcerpts from the part already read, in book order:\n\n" + fragments.joined(separator: "\n\n") + "\n" }
        if !tail.isEmpty { prompt += "\nThe last lines before the reader's place:\n" + tail }
        return RecapRequest(
            kind: .answer,
            instructions: """
            You answer a reader's question about a novel they are reading. Everything you are given comes from the part \
            they have already read. \(rules) Answer only with what the text states. If it does not answer the question, \
            say plainly that the book has not said this so far — do not make anything up, and do not answer yes or no \
            unless the text says so directly. Answer in 2–5 sentences. \
            Write in \(RecapLanguages.englishName(language)).
            """,
            prompt: prompt,
            maxTokens: 400
        )
    }
}
