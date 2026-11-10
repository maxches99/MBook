import Foundation
import MBookDomain

/// Что умным полкам нужно знать сверх записей книг (ADR-082): коллекции, цитаты,
/// найденные обновления, темп чтения, ответы полнотекстового индекса. Собирается
/// моделью полки; дорогое (цитаты, индекс) — только если его спрашивает какая-то полка.
/// Пока не посчитано, условие не выполняется: книга появится, когда придёт ответ.
public struct SmartShelfContext: Sendable {
    /// Книга → имена коллекций, где она лежит.
    public var collectionNames: [UUID: [String]]
    /// Книги с цитатами; nil — ещё не считали.
    public var quoted: Set<UUID>?
    /// Книги, у которых нашлась новая версия или новые главы (`UpdateCenter`).
    public var updated: Set<UUID>
    public var reading: ReadingProfile
    /// Запрос (`key`) → книги, где он нашёлся в тексте.
    public var fullText: [String: Set<UUID>]
    /// Книга на иностранном языке → насколько она трудна читателю (ADR-087). Книг на
    /// родном языке и ещё не посчитанных здесь нет — условие сложности их не берёт.
    public var difficulty: [UUID: ReadingDifficulty] = [:]
    /// Хеши файлов книг, у которых есть бумажный экземпляр (ADR-119, `PaperBook.ebookHash`).
    public var paperCopies: Set<String> = []

    public init(
        collections: [BookCollection] = [], quoted: Set<UUID>? = nil, updated: Set<UUID> = [],
        reading: ReadingProfile = ReadingProfile(), fullText: [String: Set<UUID>] = [:]
    ) {
        var names: [UUID: [String]] = [:]
        for collection in collections {
            for id in collection.bookIDs { names[id, default: []].append(collection.name) }
        }
        collectionNames = names
        self.quoted = quoted
        self.updated = updated
        self.reading = reading
        self.fullText = fullText
    }

    /// Запрос как ключ ответа: без пробелов по краям.
    public static func key(_ query: String) -> String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Книги с цитатами — по файлам заметок, книга за книгой: хранилище между ними
    /// отпускается, полка не ждёт.
    public static func quoted(in store: LibraryStore, books: [BookRecord]) async -> Set<UUID> {
        var result: Set<UUID> = []
        for book in books {
            if Task.isCancelled { break }
            if !(await store.annotations(for: book.id).highlights.isEmpty) { result.insert(book.id) }
        }
        return result
    }
}

/// Сколько осталось читать книгу — по своему темпу (ADR-082, «Короткие»).
/// Оценка грубая: длина книги в записи не хранится, а считается из прочитанного
/// (если читали) или из размера файла.
public struct ReadingProfile: Sendable {
    /// Общий темп, знаков в секунду (`ReadingStats.charactersPerSecond`).
    public var charactersPerSecond: Double?
    /// Секунд на всю книгу по своим сессиям — у книг, где прочитано хотя бы 5 %.
    public var secondsPerBook: [UUID: Double]

    /// Темп, если своего ещё нет: около тысячи знаков в минуту.
    public static let defaultPace = 17.0

    public init(charactersPerSecond: Double? = nil, secondsPerBook: [UUID: Double] = [:]) {
        self.charactersPerSecond = charactersPerSecond
        self.secondsPerBook = secondsPerBook
    }

    public init(sessions: [ReadingSession]) {
        charactersPerSecond = ReadingStats.charactersPerSecond(sessions)
        var perBook: [UUID: Double] = [:]
        for (id, items) in Dictionary(grouping: sessions, by: \.bookID) {
            let seconds = items.reduce(0) { $0 + $1.activeSeconds }
            let covered = items.reduce(0) { $0 + max(0, $1.endProgression - $1.startProgression) }
            if covered >= 0.05, seconds >= 300 { perBook[id] = seconds / min(covered, 1) }
        }
        secondsPerBook = perBook
    }

    /// Часов до конца; nil — оценить не по чему (PDF, комиксы без сессий).
    public func hoursLeft(_ book: BookRecord) -> Double? {
        let left = max(0, 1 - book.progression)
        if book.format.isAudio {
            return book.audioDuration.map { $0 * left / 3600 }
        }
        if let total = secondsPerBook[book.id] { return total * left / 3600 }
        guard let characters = Self.estimatedCharacters(book) else { return nil }
        return characters * left / (charactersPerSecond ?? Self.defaultPace) / 3600
    }

    /// Знаков в книге по размеру файла: сжатые форматы почти один к одному, FB2 и
    /// TXT — кириллица по два байта и разметка. Сканы и комиксы — не текст.
    public static func estimatedCharacters(_ book: BookRecord) -> Double? {
        let factor: Double
        switch book.format {
        case .epub, .mobi: factor = 1.0
        case .docx, .odt: factor = 0.8
        case .txt: factor = 0.6
        case .html, .md: factor = 0.5
        case .fb2: factor = 0.45
        case .doc: factor = 0.4
        case .rtf: factor = 0.2
        case .pdf, .djvu, .cbz, .cbr, .cb7, .cbt, .audio: return nil
        }
        guard book.fileSize > 0 else { return nil }
        return Double(book.fileSize) * factor
    }
}
