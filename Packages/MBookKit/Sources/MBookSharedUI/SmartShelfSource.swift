import Foundation
import MBookLibrary
import MBookReader

/// Сведения для умных полок (ADR-082) у модели полки — одна на iPhone, iPad и Mac.
/// Дешёвое (коллекции, найденные обновления) — сразу; дорогое — в фоне и только если
/// его спрашивает какая-то полка: цитаты (из файлов заметок) и темп (из сессий
/// чтения) — не чаще раза в минуту, слова в тексте — из индекса ADR-051.
/// Пришёл ответ — `onChange`, и полка пересчитывается.
@MainActor
public final class SmartShelfSource {
    public private(set) var context = SmartShelfContext()
    /// Зовётся, когда сведения изменились: модель полки пересчитывает отбор.
    public var onChange: (() -> Void)?
    /// Поиск по тексту книг; нет — условие «Слова в тексте» ничего не находит.
    public var textSearch: LibrarySearchCenter?

    private var quotedAt: Date?
    private var readingAt: Date?
    private var task: Task<Void, Never>?
    private static let interval: TimeInterval = 60

    private static func isStale(_ date: Date?) -> Bool {
        date.map { Date().timeIntervalSince($0) > interval } ?? true
    }

    private var difficultyObserver: NSObjectProtocol?

    public init() {
        // Сложность книг для читателя (ADR-087): считается центром в фоне, пришла — полка пересчитывается.
        difficultyObserver = NotificationCenter.default.addObserver(
            forName: BookDifficultyCenter.didChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.difficultyChanged() }
        }
    }

    private func difficultyChanged() {
        let verdicts = BookDifficultyCenter.shared.verdicts
        guard verdicts != context.difficulty else { return }
        context.difficulty = verdicts
        onChange?()
    }

    /// Бумажные книги (ADR-119): у каких электронных книг полки есть бумажный экземпляр —
    /// условие «Бумажная».
    public func setPaper(_ items: [PaperBook]) {
        let copies = Set(items.compactMap(\.ebookHash))
        guard copies != context.paperCopies else { return }
        context.paperCopies = copies
        onChange?()
    }

    /// Книги, у которых нашлось обновление (`UpdateCenter.bookUpdates`).
    public func setUpdated(_ ids: Set<UUID>) {
        guard ids != context.updated else { return }
        context.updated = ids
        onChange?()
    }

    /// После обновления полки: коллекции — сразу, остальное — в фоне. Проход уже идёт —
    /// следующий начнётся после него с последними данными: отмена посреди чтения
    /// заметок при частых обновлениях (индексация) не дала бы ему кончиться никогда.
    public func reload(store: LibraryStore, books: [BookRecord], collections: [BookCollection], shelves: [SmartCollection]) {
        context.collectionNames = SmartShelfContext(collections: collections).collectionNames
        // Сложность книг (ADR-087) нужна и полке (метки), и карточке — считается всегда.
        BookDifficultyCenter.shared.sync(store: store, books: books)
        context.difficulty = BookDifficultyCenter.shared.verdicts
        let request = Request(store: store, books: books, shelves: shelves)
        guard request.isNeeded else { return }
        if task != nil {
            pending = request
            return
        }
        task = Task { [weak self] in
            var next: Request? = request
            while let current = next {
                guard let self else { return }
                await self.load(current)
                next = self.pending
                self.pending = nil
            }
            self?.task = nil
        }
    }

    private struct Request {
        let store: LibraryStore
        let books: [BookRecord]
        let needsQuotes: Bool
        let needsReading: Bool
        let queries: Set<String>

        init(store: LibraryStore, books: [BookRecord], shelves: [SmartCollection]) {
            self.store = store
            self.books = books
            needsQuotes = shelves.contains(where: \.needsQuotes)
            needsReading = shelves.contains(where: \.needsReading)
            queries = Set(shelves.flatMap(\.fullTextQueries))
        }

        var isNeeded: Bool { needsQuotes || needsReading || !queries.isEmpty }
    }

    private var pending: Request?

    private func load(_ request: Request) async {
        var changed = false
        if request.needsQuotes, Self.isStale(quotedAt) {
            let quoted = await SmartShelfContext.quoted(in: request.store, books: request.books)
            quotedAt = Date()
            if quoted != context.quoted { context.quoted = quoted; changed = true }
        }
        if request.needsReading, Self.isStale(readingAt) {
            context.reading = ReadingProfile(sessions: await request.store.readingSessions())
            readingAt = Date()
            changed = true
        }
        for query in request.queries {
            let ids = await textSearch?.bookIDs(matching: query) ?? []
            if context.fullText[query] != ids { context.fullText[query] = ids; changed = true }
        }
        if changed { onChange?() }
    }

    /// «Подходит N книг» в редакторе: недостающее досчитывается, отбор — не на главном потоке.
    public func count(_ shelf: SmartCollection, books: [BookRecord], store: LibraryStore) async -> Int {
        var context = context
        if shelf.needsQuotes, context.quoted == nil {
            let quoted = await SmartShelfContext.quoted(in: store, books: books)
            context.quoted = quoted
            self.context.quoted = quoted
            quotedAt = Date()
        }
        if shelf.needsReading, readingAt == nil {
            let reading = ReadingProfile(sessions: await store.readingSessions())
            context.reading = reading
            self.context.reading = reading
            readingAt = Date()
        }
        if shelf.needsDifficulty { context.difficulty = BookDifficultyCenter.shared.verdicts }
        for query in shelf.fullTextQueries where context.fullText[query] == nil {
            context.fullText[query] = await textSearch?.bookIDs(matching: query) ?? []
        }
        let snapshot = context
        // Бумажные книги (ADR-119) — в счёте тоже: на полке они показываются своим блоком.
        let paper = await store.paperBooks()
        return await Task.detached(priority: .userInitiated) {
            let now = Date()
            return books.reduce(0) { $0 + (shelf.matches($1, now: now, context: snapshot) ? 1 : 0) }
                + shelf.paperBooks(paper, now: now).count
        }.value
    }
}
