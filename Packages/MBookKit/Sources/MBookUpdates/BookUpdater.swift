import CryptoKit
import Foundation
import MBookDomain
import MBookLibrary
import MBookOPDS

/// Новая версия книги по её источнику: фанфик дописали, самиздат поправили.
public struct BookUpdate: Sendable, Hashable, Identifiable {
    public let bookID: UUID
    public let title: String
    /// Скачанный файл во временной папке — ждёт, пока читатель согласится.
    public let file: URL
    /// Сколько глав прибавилось (может быть 0 — поправили текст).
    public let addedChapters: Int
    /// Счётчик глав на странице источника (AO3) — запомнить, когда обновят.
    public var sourceChapters: Int? = nil
    /// Новая версия препринта arXiv (ADR-123): номер с версией — запомнить, когда обновят.
    public var arxiv: ArXivID? = nil
    public var id: UUID { bookID }

    public init(bookID: UUID, title: String, file: URL, addedChapters: Int, sourceChapters: Int? = nil, arxiv: ArXivID? = nil) {
        self.bookID = bookID
        self.title = title
        self.file = file
        self.addedChapters = addedChapters
        self.sourceChapters = sourceChapters
        self.arxiv = arxiv
    }

    public var summary: String { summary(russian: Locale.preferredLanguages.first?.hasPrefix("ru") ?? true) }

    /// Склонение в каталоге строк пришлось бы тащить и в тесты — два языка
    /// проще написать прямо здесь.
    func summary(russian: Bool) -> String {
        if let version = arxiv?.version {
            return russian ? "версия v\(version) на arXiv" : "arXiv version v\(version)"
        }
        if !russian {
            switch addedChapters {
            case 1: return "+1 chapter"
            case let n where n > 1: return "+\(n) chapters"
            case let n where n < 0: return "\(-n) fewer chapters"
            default: return "text changed"
            }
        }
        switch addedChapters {
        case let n where n > 0: return "+\(n) \(Self.chapters(n))"
        case let n where n < 0: return "глав стало меньше на \(-n)"
        default: return "текст изменился"
        }
    }

    static func chapters(_ n: Int) -> String {
        let tail = n % 100
        if (11...14).contains(tail) { return "глав" }
        switch n % 10 {
        case 1: return "глава"
        case 2, 3, 4: return "главы"
        default: return "глав"
        }
    }
}

/// Проверка источника книги. Скачиваем файл целиком: условных запросов
/// самиздатовские сайты обычно не понимают, а книга — это сотни килобайт.
public struct BookUpdater: Sendable {
    private let store: LibraryStore
    private let importer: LinkImporter
    private let ao3: AO3Client

    public init(store: LibraryStore, importer: LinkImporter = LinkImporter(), ao3: AO3Client = AO3Client()) {
        self.store = store
        self.importer = importer
        self.ao3 = ao3
    }

    /// Книги с источником, которые пора проверить: не чаще раза в `interval`.
    public static func due(_ books: [BookRecord], now: Date = Date(), interval: TimeInterval = 6 * 3600) -> [BookRecord] {
        books.filter { book in
            guard book.checksSource else { return false }
            guard let checked = book.sourceCheckedAt else { return true }
            return now.timeIntervalSince(checked) >= interval
        }
    }

    public func check(_ record: BookRecord) async throws -> BookUpdate? {
        guard let source = record.sourceURL, record.checksSource else { return nil }
        defer { Task { await store.markSourceChecked(bookID: record.id) } }
        if let work = AO3.workID(source) { return try await checkAO3(record, work: work) }
        guard case .file(let file, _) = try await importer.resolve(source, prefer: .epub) else { return nil }
        let raw = try Data(contentsOf: file)
        // Книга из архива хранится распакованной — сравниваем то, что внутри
        // (и сам архив — так хранились FB2.ZIP раньше).
        let data = try BookOpener.unpacked(raw, name: file.lastPathComponent).data
        let hash = LibraryStore.contentHash(of: data)
        guard hash != record.contentHash, LibraryStore.contentHash(of: raw) != record.contentHash else {
            try? FileManager.default.removeItem(at: file.deletingLastPathComponent())
            return nil
        }
        let format = try BookFormatDetector.detect(url: file, data: data)
        let (fresh, _) = try await BookOpener.open(data: data, format: format)
        let old = try? await store.open(record)
        return BookUpdate(
            bookID: record.id, title: record.title, file: file,
            addedChapters: fresh.spine.count - (old?.spine.count ?? fresh.spine.count)
        )
    }

    /// AO3: сначала только страница работы — счётчик глав `5/?`. Не изменился —
    /// файл не качаем: сайт пересобирает EPUB, и по хешу новой была бы каждая
    /// проверка. Прибавились главы — скачиваем официальной ссылкой.
    func checkAO3(_ record: BookRecord, work id: String) async throws -> BookUpdate? {
        let work = try await ao3.work(id)
        guard let published = work.chapters?.published else { return nil }
        guard let known = record.sourceChapters else {
            // Книга скачана до того, как счётчик стали запоминать: запомнить сейчас.
            await store.setSourceChapters(bookID: record.id, count: published)
            return nil
        }
        guard published != known else { return nil }
        let file = try await ao3.download(work)
        return BookUpdate(bookID: record.id, title: record.title, file: file,
                          addedChapters: published - known, sourceChapters: published)
    }
}
