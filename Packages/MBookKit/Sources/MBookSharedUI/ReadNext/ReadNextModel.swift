import Foundation
import MBookLibrary
import MBookReader
import Observation

/// Лист «Что почитать» (ADR-121): запрос, выдача, «Ещё варианты», «Не сейчас» и «Не
/// интересно» с отменой. Подбор считается в фоне раз на запрос; страницы берутся из
/// готового порядка. Векторы аннотаций досчитываются после показа и идут в дело со
/// следующего подбора — карточки на экране не перескакивают.
@MainActor
@Observable
public final class ReadNextModel {
    public let store: LibraryStore
    @ObservationIgnored public let covers: CoverCache

    /// Запрос; выбор помнится на устройстве.
    public private(set) var request: ReadNextRequest
    public private(set) var picks: [ReadNextPick] = []
    public private(set) var empty: ReadNext.Empty?
    /// Сколько книг подходит под запрос и сколько спрятано.
    public private(set) var matching = 0
    public private(set) var hidden = 0
    public private(set) var isLoading = false
    /// Последнее «Не сейчас» или «Не интересно» — для «Отменить».
    public private(set) var undo: Undo?

    public struct Undo: Identifiable {
        public let id = UUID()
        let pick: ReadNextPick
        let index: Int
        /// Книга, вставшая на место убранной.
        let replacement: UUID?
        public let mark: ReadNextMark

        public var message: String {
            mark.isPermanent ? String(localized: "«\(pick.book.title)» больше не предлагать")
                : String(localized: "«\(pick.book.title)» — не сейчас, вернётся через месяц")
        }
    }

    @ObservationIgnored private var books: [BookRecord] = []
    @ObservationIgnored private var context: ReadNextContext?
    @ObservationIgnored private var ranking: ReadNext.Ranking?
    /// Уже показанные страницы и убранные за этот раз.
    @ObservationIgnored private var shown: Set<UUID> = []
    @ObservationIgnored private var dismissed: Set<UUID> = []
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var vectorsTask: Task<Void, Never>?

    public init(store: LibraryStore, covers: CoverCache = CoverCache(costLimit: 8 << 20, countLimit: 60, maxPixel: 300)) {
        self.store = store
        self.covers = covers
        request = ReadNextRequest.load()
    }

    /// Есть ли что показать сверх уже показанного.
    public var hasMore: Bool {
        matching > shown.union(dismissed).union(picks.map(\.id)).count
    }

    /// Полка, темп, главы начатых, сложность, векторы — заново; затем подбор.
    public func load() async {
        isLoading = true
        let books = await store.books()
        let vectors = await AnnotationVectors.shared.vectors(for: books)
        let context = await store.readNextContext(
            readerLanguage: InterlinearSettings.readerLanguage, difficulty: BookDifficultyCenter.shared.verdicts, vectors: vectors
        )
        self.books = books
        self.context = context
        await rank()
        computeVectors()
    }

    /// Поменять запрос: подбор заново, с первой страницы.
    public func update(_ change: (inout ReadNextRequest) -> Void) {
        var next = request
        change(&next)
        guard next != request else { return }
        request = next
        next.save()
        Task { await rank() }
    }

    private func rank() async {
        guard let context else { return }
        generation += 1
        let token = generation
        isLoading = true
        let books = books, request = request
        let ranking = await Task.detached(priority: .userInitiated) {
            ReadNext.rank(books, request: request, context: context)
        }.value
        // Пока считали, запрос сменился — этот подбор уже не нужен.
        guard token == generation else { return }
        self.ranking = ranking
        shown = []
        dismissed = []
        undo = nil
        showPage()
        isLoading = false
    }

    private func showPage() {
        guard let ranking else { return }
        let result = ranking.page(excluding: shown.union(dismissed))
        picks = result.picks
        empty = result.empty
        matching = result.matching
        hidden = result.hidden + dismissed.count
    }

    /// «Ещё варианты»; всё показано — сначала.
    public func more() {
        if hasMore {
            shown.formUnion(picks.map(\.id))
        } else {
            shown = []
        }
        undo = nil
        showPage()
    }

    // MARK: - Не сейчас, не интересно

    public func notNow(_ pick: ReadNextPick) async {
        await dismiss(pick, mark: .notNow(from: Date()))
    }

    public func notInterested(_ pick: ReadNextPick) async {
        await dismiss(pick, mark: .notInterested)
    }

    /// Пометка в запись книги (синхронизируется), карточка уходит, на её место — следующая.
    private func dismiss(_ pick: ReadNextPick, mark: ReadNextMark) async {
        guard let index = picks.firstIndex(where: { $0.id == pick.id }) else { return }
        await store.setReadNextMark(bookID: pick.id, mark)
        dismissed.insert(pick.id)
        picks.remove(at: index)
        var replacement: UUID?
        if let ranking {
            let taken = shown.union(dismissed).union(picks.map(\.id))
            if let next = ranking.page(excluding: taken, limit: 1).picks.first {
                picks.insert(next, at: index)
                replacement = next.id
            }
        }
        hidden += 1
        if picks.isEmpty { empty = .exhausted }
        undo = Undo(pick: pick, index: index, replacement: replacement, mark: mark)
    }

    public func undoDismiss() async {
        guard let undo else { return }
        self.undo = nil
        await store.setReadNextMark(bookID: undo.pick.id, nil)
        dismissed.remove(undo.pick.id)
        if let replacement = undo.replacement { picks.removeAll { $0.id == replacement } }
        picks.insert(undo.pick, at: min(undo.index, picks.count))
        hidden = max(hidden - 1, 0)
        empty = nil
    }

    /// Убрать плашку «Отменить», если она всё ещё эта.
    public func clearUndo(_ id: UUID) {
        if undo?.id == id { undo = nil }
    }

    // MARK: - Скрытые

    public func hiddenBooks() async -> [BookRecord] {
        await store.hiddenFromReadNext()
    }

    /// Вернуть в подбор: пометка снимается (и на других устройствах), подбор — заново.
    public func restore(_ book: BookRecord) async {
        await store.setReadNextMark(bookID: book.id, nil)
        books = await store.books()
        await rank()
    }

    // MARK: - Открыть

    /// Брошенная книга — с напоминанием, о чём было (ADR-089).
    public func prepareOpening(_ pick: ReadNextPick) {
        if pick.remindsBeforeReading { ReadNextRouter.shared.remindBeforeReading(pick.id) }
    }

    // MARK: - Векторы аннотаций

    /// Понравившиеся и лучшие кандидаты — понемногу за раз, в фоне, моделью устройства.
    private func computeVectors() {
        guard let ranking else { return }
        vectorsTask?.cancel()
        let liked = books.filter { $0.isFinished && ($0.rating ?? 0) >= 4 }
            .sorted { ($0.finishedAt ?? .distantPast) > ($1.finishedAt ?? .distantPast) }
        let top = ranking.top(ReadNext.embeddingPool)
        vectorsTask = Task.detached(priority: .utility) {
            await AnnotationVectors.shared.compute(for: liked + top, limit: 120)
        }
    }
}
