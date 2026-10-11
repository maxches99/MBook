import Foundation

/// Конспекты на диске, файл на книгу:
///
///     Caches/recap/<книга>.json — { "версия|вид|глава|отпечаток текста": "конспект" }
///
/// Ключ — отпечаток ровно того текста, который конспектировали. Отсюда две
/// гарантии: правка книги или парсера — просто промах, и конспект текста
/// дальше места чтения не найдётся, потому что ищем только по отпечаткам
/// прочитанного. Кэш расходный: потерялся — посчитаем заново.
public actor RecapCache {
    /// Версия подсказок: сменились инструкции — старые конспекты не годятся.
    static let version = 1

    public nonisolated let fileURL: URL
    private var entries: [String: String]?

    public init(book: String, root: URL? = nil) {
        let base = root ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("recap", isDirectory: true)
        let safe = book.replacingOccurrences(of: "/", with: "_")
        fileURL = base.appendingPathComponent("\(safe).json")
    }

    public enum Kind: String, Sendable {
        /// Кусок главы.
        case chunk = "c"
        /// Глава или прочитанная часть главы.
        case chapter = "ch"
        /// Несколько глав, сведённых вместе.
        case group = "g"
        /// Короткий пересказ для карточки «Напомнить перед чтением» (ADR-089);
        /// текст ключа — язык ответа и прочитанная часть главы с местом чтения.
        case returnRecap = "r"
    }

    public static func key(_ kind: Kind, spine: Int, text: String) -> String {
        "\(version)|\(kind.rawValue)|\(spine)|\(RecapText.hash(text))"
    }

    public func summary(_ key: String) -> String? {
        load()[key]
    }

    public func store(_ summary: String, for key: String) {
        var all = load()
        all[key] = summary
        entries = all
        save(all)
    }

    /// Книгу уже пересказывали — значит, стоит конспектировать главы по ходу чтения.
    public var isStarted: Bool { !load().isEmpty }

    public var count: Int { load().count }

    public func clear() {
        entries = [:]
        try? FileManager.default.removeItem(at: fileURL)
    }

    private func load() -> [String: String] {
        if let entries { return entries }
        let loaded = (try? Data(contentsOf: fileURL))
            .flatMap { try? JSONDecoder().decode([String: String].self, from: $0) } ?? [:]
        entries = loaded
        return loaded
    }

    private func save(_ all: [String: String]) {
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(all).write(to: fileURL, options: .atomic)
        } catch {
            // Кэш расходный: не записался — посчитаем в следующий раз.
        }
    }
}
