import Foundation
import MBookSpeech
import MBookTypeset

/// Ответы модели «кто говорит» на диске, файл на книгу:
///
///     Caches/roles/<книга>.json — { "версия|ключ реплики": {имя, пол} }
///
/// Ключ реплики — отпечаток её текста и абзаца перед ней (`DialogueLine.key`):
/// один и тот же в строке вёрстки и в тексте главы для экспорта, правка книги —
/// просто промах. Пустой ответ тоже хранится: второй раз о той же реплике не
/// спрашиваем. Записей не больше `maxEntries`, старые вытесняются. Кэш расходный.
public actor RoleAttributionCache {
    static let version = 1
    public static let defaultMaxEntries = 40_000

    public nonisolated let fileURL: URL
    private let maxEntries: Int
    private var entries: [String: ModelLineAnswer]?
    private var order: [String] = []
    private var isDirty = false

    private struct Stored: Codable {
        var order: [String]
        var entries: [String: ModelLineAnswer]
    }

    public init(book: String, root: URL? = nil, maxEntries: Int = RoleAttributionCache.defaultMaxEntries) {
        let base = root ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("roles", isDirectory: true)
        fileURL = base.appendingPathComponent("\(book.replacingOccurrences(of: "/", with: "_")).json")
        self.maxEntries = max(maxEntries, 1)
    }

    static func key(_ line: String) -> String { "\(version)|\(line)" }

    public func answer(_ line: String) -> ModelLineAnswer? {
        load()[Self.key(line)]
    }

    /// Ответы для реплик главы — без модели.
    public func answers(for script: DialogueScript) -> [String: ModelLineAnswer] {
        let all = load()
        var result: [String: ModelLineAnswer] = [:]
        for line in script.lines {
            if let answer = all[Self.key(line.key)] { result[line.key] = answer }
        }
        return result
    }

    public func store(_ answer: ModelLineAnswer, for line: String) {
        var all = load()
        let key = Self.key(line)
        if all[key] == nil { order.append(key) }
        all[key] = answer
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
            // Кэш расходный: не записался — спросим в следующий раз.
        }
    }

    public var count: Int { load().count }

    public func clear() {
        entries = [:]
        order = []
        isDirty = false
        try? FileManager.default.removeItem(at: fileURL)
    }

    private func load() -> [String: ModelLineAnswer] {
        if let entries { return entries }
        let stored = (try? Data(contentsOf: fileURL)).flatMap { try? JSONDecoder().decode(Stored.self, from: $0) }
        let loaded = stored?.entries ?? [:]
        order = (stored?.order ?? []).filter { loaded[$0] != nil }
        entries = loaded
        return loaded
    }
}

/// Модель на устройстве для реплик, которые не решились ремарками и чередованием.
/// Читает главу кусками (как пересказ и «Связи»): реплики в куске пронумерованы,
/// ответ — строки `N: Имя | пол`. Только та глава, которую сейчас читают вслух, —
/// дальше места чтения модель не заглядывает.
public actor RoleAttributionEngine {
    private let model: any RecapLanguageModel
    private let cache: RoleAttributionCache
    private let language: String
    private let budget: RecapBudget

    public init(model: any RecapLanguageModel, cache: RoleAttributionCache, language: String, budget: RecapBudget? = nil) {
        self.model = model
        self.cache = cache
        self.language = language
        self.budget = budget ?? .forLanguage(language)
    }

    /// Кусок главы для одного запроса: абзацы подряд и реплики в них.
    struct Batch: Equatable {
        /// Номера реплик (`DialogueScript.lines`) по порядку — в запросе они [1], [2]…
        var lines: [Int]
        var text: String
    }

    /// Куски главы, в которых есть нерешённые реплики. Чистая функция — тестируется без модели.
    static func batches(script: DialogueScript, text: String, unresolved: Set<Int>, size: Int) -> [Batch] {
        let string = text as NSString
        var lineByParagraph: [Int: Int] = [:]
        for (index, line) in script.lines.enumerated() { lineByParagraph[line.paragraphIndex] = index }
        var result: [Batch] = []
        var current = Batch(lines: [], text: "")
        func close() {
            if current.lines.contains(where: unresolved.contains) { result.append(current) }
            current = Batch(lines: [], text: "")
        }
        for (index, paragraph) in script.paragraphs.enumerated() {
            var piece = string.substring(with: paragraph)
            if let line = lineByParagraph[index] {
                piece = "[\(current.lines.count + 1)] " + piece
                if !current.text.isEmpty, current.text.utf16.count + piece.utf16.count > size {
                    close()
                    piece = "[1] " + string.substring(with: paragraph)
                }
                current.lines.append(line)
            } else if !current.text.isEmpty, current.text.utf16.count + piece.utf16.count > size {
                close()
            }
            current.text += (current.text.isEmpty ? "" : "\n") + piece
        }
        close()
        return result
    }

    public typealias ProgressHandler = @Sendable (_ done: Int, _ total: Int) -> Void

    /// Спросить модель о нерешённых репликах главы. Ответ — все известные ответы
    /// по репликам главы (из кэша и новые).
    public func resolve(
        script: DialogueScript, text: String, unresolved: Set<Int>, names: [String],
        progress: ProgressHandler = { _, _ in }
    ) async throws -> [String: ModelLineAnswer] {
        let known = await cache.answers(for: script)
        let open = Set(unresolved.filter { script.lines.indices.contains($0) && known[script.lines[$0].key] == nil })
        let batches = Self.batches(script: script, text: text, unresolved: open, size: budget.chunk)
        for (done, batch) in batches.enumerated() {
            try Task.checkCancellation()
            try await ask(batch, script: script, text: text, names: names, size: budget.chunk)
            progress(done + 1, batches.count)
        }
        await cache.flush()
        return await cache.answers(for: script)
    }

    private func ask(_ batch: Batch, script: DialogueScript, text: String, names: [String], size: Int) async throws {
        let present = Self.namesPresent(in: batch.text, among: names)
        let answers: [Int: ModelLineAnswer]
        do {
            let request = RolePrompts.batch(batch.text, count: batch.lines.count, names: present, language: language)
            answers = RoleResponseParser.parse(try await model.respond(request), count: batch.lines.count, grounding: batch.text)
        } catch RecapModelError.refused {
            // Фильтр модели не пропустил кусок — эти реплики останутся «неизвестно чьи».
            answers = [:]
        } catch RecapModelError.contextOverflow where size > 400 {
            // Не влезло — куски вдвое меньше, только для реплик этого куска.
            let mine = Set(batch.lines)
            for sub in Self.batches(script: script, text: text, unresolved: mine, size: size / 2)
            where !mine.isDisjoint(with: sub.lines) {
                try await ask(sub, script: script, text: text, names: names, size: size / 2)
            }
            return
        }
        for (local, line) in batch.lines.enumerated() {
            await cache.store(answers[local + 1] ?? ModelLineAnswer(name: nil, gender: nil), for: script.lines[line].key)
        }
    }

    /// Имена из словаря, которые есть в куске: подсказка модели, кого искать.
    static func namesPresent(in text: String, among names: [String], limit: Int = 12) -> [String] {
        let lower = text.lowercased()
        return Array(names.filter { lower.contains(BookSearch.stem($0).lowercased()) }.prefix(limit))
    }
}

/// Инструкции — по-английски, как у пересказа; ответ — строки, их проще разбирать.
enum RolePrompts {
    static func batch(_ text: String, count: Int, names: [String], language: String) -> RecapRequest {
        let known = names.isEmpty ? "" : "\nCharacters likely present: " + names.joined(separator: ", ") + "."
        return RecapRequest(
            kind: .roles,
            instructions: """
            You label who speaks each line of dialogue in a passage of a novel written in \(RecapLanguages.englishName(language)). \
            Dialogue paragraphs are numbered [1] to [\(count)]. For every number output exactly one line: \
            `N: Name | gender`, where Name is the speaker as written in the passage and gender is male, female or unknown. \
            If the passage does not make the speaker clear, output `N: ? | unknown`. \
            Use only people from the passage; do not guess from memory of the book. Output nothing else.\(known)
            """,
            prompt: "Passage:\n\(text)",
            maxTokens: min(40 + count * 14, 700)
        )
    }
}

enum RoleResponseParser {
    private static let line = try! NSRegularExpression(pattern: #"^\s*[-*•]?\s*\[?(\d{1,3})\]?\s*[:.)\-–—]\s*(.*)$"#)

    /// `N: Имя | пол` → ответы по номерам 1…count. Имя, которого нет в куске, отбрасывается:
    /// модель не должна приносить людей «из головы».
    static func parse(_ response: String, count: Int, grounding text: String) -> [Int: ModelLineAnswer] {
        let lowerText = text.lowercased()
        var result: [Int: ModelLineAnswer] = [:]
        for raw in response.split(whereSeparator: \.isNewline) {
            let string = String(raw)
            let ns = string as NSString
            guard let match = line.firstMatch(in: string, range: NSRange(location: 0, length: ns.length)),
                  let number = Int(ns.substring(with: match.range(at: 1))), (1...max(count, 1)).contains(number),
                  result[number] == nil
            else { continue }
            let parts = ns.substring(with: match.range(at: 2)).split(separator: "|", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: "`*\"'"))) }
            var name: String? = parts.first.flatMap { $0.isEmpty ? nil : $0 }
            if let candidate = name {
                let lower = candidate.lowercased()
                let grounded = candidate.split(separator: " ").contains { word in
                    let stem = BookSearch.stem(String(word)).lowercased()
                    return stem.count >= 3 && lowerText.contains(stem)
                }
                if ["?", "unknown", "narrator", "none", "n/a"].contains(lower) || !grounded { name = nil }
            }
            let gender = parts.count > 1 ? Self.gender(parts[1]) : nil
            result[number] = ModelLineAnswer(name: name, gender: gender)
        }
        return result
    }

    static func gender(_ word: String) -> VoiceGender? {
        switch word.lowercased().trimmingCharacters(in: .punctuationCharacters.union(.whitespaces)) {
        case "male", "man", "m", "masculine", "мужской", "м": .male
        case "female", "woman", "f", "feminine", "женский", "ж": .female
        default: nil
        }
    }
}
