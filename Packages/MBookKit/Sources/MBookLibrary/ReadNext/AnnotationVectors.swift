import CryptoKit
import Foundation
import NaturalLanguage

/// Аннотации векторами — для сходства «похожа на …» в «Что почитать» (ADR-121).
/// Только модели, которые уже есть на устройстве: `NLContextualEmbedding` (если её ресурсы
/// скачаны системой — сами не просим), иначе `NLEmbedding.sentenceEmbedding` языка, иначе
/// ничего — подбор обходится автором, циклом и жанрами. Векторы лежат в кэше по книге и
/// хешу аннотации: правка аннотации — новый вектор, смена модели — тоже.
public actor AnnotationVectors {
    public static let shared = AnnotationVectors()

    struct Entry: Codable {
        var hash: String
        var model: String
        /// Float32 подряд.
        var vector: Data
    }

    private let url: URL
    private var entries: [String: Entry]?
    /// Язык → модель; nil внутри — модели для языка нет (не искать снова).
    private var models: [String: Embedder?] = [:]
    /// Аннотации короче — не о чём судить; длиннее — режутся: хватает начала.
    static let minimumLength = 60
    static let maximumLength = 700

    public init(directory: URL? = nil) {
        let base = directory ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MBook", isDirectory: true)
        url = base.appendingPathComponent("annotation-vectors.json")
    }

    /// Векторы из кэша для этих книг — одной модели (самой частой: векторы разных моделей
    /// несравнимы), центрированные по среднему и нормированные: у векторов предложений общий
    /// сдвиг, и без центрирования любые два текста «похожи».
    public func vectors(for books: [BookRecord]) -> [UUID: [Float]] {
        let entries = loaded()
        var found: [(UUID, Entry)] = []
        for book in books {
            guard let text = Self.text(book), let entry = entries[book.id.uuidString], entry.hash == Self.hash(text) else { continue }
            found.append((book.id, entry))
        }
        var counts: [String: Int] = [:]
        for (_, entry) in found { counts[entry.model, default: 0] += 1 }
        guard let model = counts.max(by: { ($0.value, $1.key) < ($1.value, $0.key) })?.key else { return [:] }
        let raw = found.filter { $0.1.model == model }.map { ($0.0, Self.floats($0.1.vector)) }
        return Self.centered(raw)
    }

    /// Посчитать недостающие векторы — не больше `limit` за раз, по порядку книг (сначала
    /// понравившиеся и лучшие кандидаты). Возвращает, сколько посчитано.
    @discardableResult
    public func compute(for books: [BookRecord], limit: Int) async -> Int {
        var entries = loaded()
        var done = 0
        for book in books {
            if done >= limit || Task.isCancelled { break }
            guard let text = Self.text(book) else { continue }
            let hash = Self.hash(text)
            if entries[book.id.uuidString]?.hash == hash { continue }
            let language = book.language.map(ReadNext.baseLanguage).flatMap { $0.isEmpty ? nil : $0 }
                ?? NLLanguageRecognizer.dominantLanguage(for: text)?.rawValue ?? "und"
            guard let embedder = embedder(for: language), let vector = embedder.vector(text, language: language) else { continue }
            entries[book.id.uuidString] = Entry(hash: hash, model: embedder.identifier, vector: Self.data(vector))
            done += 1
            await Task.yield()
        }
        if done > 0 {
            self.entries = entries
            save()
        }
        return done
    }

    // MARK: - Модель

    private func embedder(for language: String) -> Embedder? {
        if let cached = models[language] { return cached }
        let made = Embedder.make(language: language)
        models[language] = made
        return made
    }

    /// Модель для языка: контекстная (по письменности, многоязычная), иначе векторы предложений.
    final class Embedder {
        let identifier: String
        private let contextual: NLContextualEmbedding?
        private let sentence: NLEmbedding?

        private init(identifier: String, contextual: NLContextualEmbedding?, sentence: NLEmbedding?) {
            self.identifier = identifier
            self.contextual = contextual
            self.sentence = sentence
        }

        static func make(language code: String) -> Embedder? {
            let language = NLLanguage(rawValue: code)
            if let model = NLContextualEmbedding(language: language), model.hasAvailableAssets, (try? model.load()) != nil {
                return Embedder(identifier: "ctx-\(model.modelIdentifier)-\(model.revision)", contextual: model, sentence: nil)
            }
            if let model = NLEmbedding.sentenceEmbedding(for: language) {
                return Embedder(identifier: "sent-\(code)-\(model.revision)", contextual: nil, sentence: model)
            }
            return nil
        }

        /// Вектор текста: у контекстной модели — среднее векторов слов.
        func vector(_ text: String, language: String) -> [Float]? {
            if let sentence {
                return sentence.vector(for: text).map { $0.map(Float.init) }
            }
            guard let contextual,
                  let result = try? contextual.embeddingResult(for: text, language: NLLanguage(rawValue: language)) else { return nil }
            var sum = [Double](repeating: 0, count: contextual.dimension)
            var count = 0
            result.enumerateTokenVectors(in: text.startIndex..<text.endIndex) { vector, _ in
                guard vector.count == sum.count else { return true }
                for index in sum.indices { sum[index] += vector[index] }
                count += 1
                return true
            }
            guard count > 0 else { return nil }
            return sum.map { Float($0 / Double(count)) }
        }
    }

    // MARK: - Текст и числа

    static func text(_ book: BookRecord) -> String? {
        guard let annotation = book.annotation?.trimmingCharacters(in: .whitespacesAndNewlines),
              annotation.count >= minimumLength else { return nil }
        return String(annotation.prefix(maximumLength))
    }

    static func hash(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    static func data(_ vector: [Float]) -> Data {
        vector.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    static func floats(_ data: Data) -> [Float] {
        data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
    }

    /// Минус среднее (если векторов хотя бы три), затем длина 1.
    static func centered(_ raw: [(UUID, [Float])]) -> [UUID: [Float]] {
        guard let dimension = raw.first?.1.count, dimension > 0 else { return [:] }
        var mean = [Float](repeating: 0, count: dimension)
        let usable = raw.filter { $0.1.count == dimension }
        if usable.count >= 3 {
            for (_, vector) in usable { for index in mean.indices { mean[index] += vector[index] } }
            for index in mean.indices { mean[index] /= Float(usable.count) }
        }
        var result: [UUID: [Float]] = [:]
        for (id, vector) in usable {
            var value = zip(vector, mean).map { $0 - $1 }
            let length = sqrt(value.reduce(0) { $0 + $1 * $1 })
            guard length > 0 else { continue }
            value = value.map { $0 / length }
            result[id] = value
        }
        return result
    }

    // MARK: - Диск

    private func loaded() -> [String: Entry] {
        if let entries { return entries }
        let read = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode([String: Entry].self, from: $0) } ?? [:]
        entries = read
        return read
    }

    private func save() {
        guard let entries else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(entries).write(to: url, options: .atomic)
    }
}
