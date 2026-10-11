import Foundation
import MBookLibrary
import MBookOCR
import MBookSearch
import MBookTypeset
import Observation

/// Поиск по всей библиотеке — «где я читал про…» (ADR-051). Держит индекс в
/// согласии с полкой: в фоне, по книге за раз, недавно открытые — первыми.
/// Один на приложение: окна iPad и Mac делят и индекс, и его прогресс.
@MainActor
@Observable
public final class LibrarySearchCenter {
    public struct Progress: Equatable, Sendable {
        public let done: Int
        public let total: Int
        public let title: String
    }

    /// Что нашлось: книги по числу мест и цитаты с заметками.
    public struct Results: Sendable {
        public let query: LibraryQuery
        public let books: [LibraryTextResult]
        public let notes: [NoteMatch]
        /// Записи дневника чтения (ADR-094).
        public var diary: [DiaryMatch] = []
        public var isEmpty: Bool { books.isEmpty && notes.isEmpty && diary.isEmpty }
    }

    /// Идёт индексация: какая книга и сколько осталось. nil — индекс в порядке.
    public private(set) var progress: Progress?
    public private(set) var statistics = LibraryTextIndex.Statistics()
    /// Растёт, когда в индекс добавилась книга: открытая выдача перезапрашивается.
    public private(set) var revision = 0

    public let store: LibraryStore
    private let index: LibraryTextIndex
    private var work: Task<Void, Never>?
    private var pending: Task<Void, Never>?
    private var isSuspended = false

    public init(store: LibraryStore, index: LibraryTextIndex = LibraryTextIndex()) {
        self.store = store
        self.index = index
    }

    // MARK: - Индексация

    /// Полка изменилась (импорт, удаление, новая версия файла, книга из
    /// синхронизации) — сверить индекс. С задержкой: пачка импорта — одна сверка.
    public func libraryChanged() {
        schedule(after: .seconds(2))
    }

    /// Приложение ушло в фон — индексация встаёт; начатая книга продолжится
    /// с той главы, где остановились.
    public func suspend() {
        isSuspended = true
        pending?.cancel()
        work?.cancel()
    }

    public func resume() {
        isSuspended = false
        schedule(after: .seconds(1))
    }

    /// Стереть индекс и построить заново.
    public func rebuild() {
        work?.cancel()
        let previous = work
        let index = index
        work = Task {
            await previous?.value
            await index.reset()
            statistics = await index.statistics()
            revision += 1
            work = nil
            schedule(after: .zero)
        }
    }

    private func schedule(after delay: Duration) {
        guard !isSuspended else { return }
        pending?.cancel()
        pending = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            self?.sync()
        }
    }

    /// Сверка с полкой: удалённые книги — из индекса, новые и изменившиеся —
    /// в индекс. Идущая сверка отменяется: список книг мог поменяться.
    private func sync() {
        let previous = work
        previous?.cancel()
        let store = store
        let index = index
        work = Task.detached(priority: .utility) { [weak self] in
            await previous?.value
            guard !Task.isCancelled else { return }
            let records = await store.books()
            let states = await index.states()
            let shelf = Set(records.map(\.id))
            for id in states.keys where !shelf.contains(id) {
                try? await index.remove(bookID: id)
            }
            // `books()` — недавно открытые первыми: в них скорее и станут искать.
            // У сканов в ключе — число распознанных страниц (ADR-062): прибавилось — книга переиндексируется.
            let ocr = OCRPageStore.shared
            let todo = records.filter {
                LibraryIndexer.needsWork($0, state: states[$0.id], ocrStamp: LibraryIndexer.ocrStamp(for: $0, in: ocr))
            }
            let indexer = LibraryIndexer(index: index, ocr: ocr)
            for (number, record) in todo.enumerated() {
                if Task.isCancelled { break }
                await self?.report(Progress(done: number, total: todo.count, title: record.title))
                let url = await store.fileURL(for: record)
                // Книга не открылась — пропускаем: попробуем при следующей сверке.
                if case .indexed = try? await indexer.index(record, fileURL: url) {
                    await self?.bookIndexed(statistics: await index.statistics())
                }
            }
            await self?.finish(statistics: await index.statistics(), changed: !todo.isEmpty || states.count != shelf.count)
        }
    }

    private func report(_ progress: Progress) {
        self.progress = progress
    }

    private func bookIndexed(statistics: LibraryTextIndex.Statistics) {
        self.statistics = statistics
        revision += 1
    }

    private func finish(statistics: LibraryTextIndex.Statistics, changed: Bool) {
        progress = nil
        self.statistics = statistics
        if changed { revision += 1 }
    }

    // MARK: - Поиск

    public func search(_ text: String) async -> Results {
        let query = LibraryQuery(text)
        guard !query.isEmpty else { return Results(query: query, books: [], notes: []) }
        let books = await index.search(query)
        let records = await store.books()
        let notes = await NoteSearch.search(query, store: store, books: records)
        let diary = NoteSearch.diaryMatches(query, in: await store.dayNotes())
        return Results(query: query, books: books, notes: notes, diary: diary)
    }

    /// Книги, где нашёлся запрос, — для условия умной полки «Слова в тексте» (ADR-082).
    /// Только индекс: книги, которые ещё не проиндексированы, не попадут.
    public func bookIDs(matching text: String) async -> Set<UUID> {
        let query = LibraryQuery(text)
        guard !query.isEmpty else { return [] }
        return await index.bookIDs(query)
    }

    /// Все места в книге — «Показать все».
    public func hits(bookID: UUID, query: LibraryQuery) async -> [LibraryTextHit] {
        await index.hits(bookID: bookID, query: query)
    }

    public func refreshStatistics() async {
        statistics = await index.statistics()
    }
}
