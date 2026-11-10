#if canImport(UIKit)
import Foundation
import MBookDomain
import MBookLibrary
import MBookSharedUI
import MBookTypeset
import Observation
import UIKit

@MainActor
@Observable
public final class LibraryViewModel {
    public private(set) var books: [BookRecord] = []
    /// Обложки полки: читаются, когда ячейка попала на экран, лежат в кэше с потолком (ADR-068).
    @ObservationIgnored public let covers = CoverCache()
    /// Растёт, когда обложки изменились: ячейки перечитывают их.
    public private(set) var coverRevision = 0
    public private(set) var collections: [BookCollection] = []
    public private(set) var smartCollections: [SmartCollection] = []
    /// Сколько книг ждёт в «Хочу прочитать» — для боковой панели.
    public private(set) var wishlistCount = 0
    /// Бумажные книги (ADR-119): число в боковой панели и блок «На бумаге» в умной полке.
    public private(set) var paperBooks: [PaperBook] = []
    public var paperCount: Int { paperBooks.count }
    public private(set) var isBusy = false
    public var errorMessage: String?

    /// Импорт пачкой: сколько сделано и сколько всего — для полосы с кнопкой «Отменить».
    public private(set) var importProgress: (done: Int, total: Int)?
    private var importTask: Task<Void, Never>?

    public var sort: Shelf.Sort = Shelf.Sort(rawValue: UserDefaults.standard.string(forKey: "library.sort") ?? "") ?? .recent {
        didSet { UserDefaults.standard.set(sort.rawValue, forKey: "library.sort") }
    }
    public var filter: Shelf.Filter = .all
    public var query = ""

    public let store: LibraryStore

    /// Сведения для умных полок: цитаты, обновления, темп, слова в тексте (ADR-082).
    @ObservationIgnored public let smartSource = SmartShelfSource()

    public init(store: LibraryStore) {
        self.store = store
        smartSource.onChange = { [weak self] in self?.dataRevision += 1 }
    }

    /// Полка в выбранном порядке, с отбором и поиском. Считается один раз на изменение данных,
    /// а не на каждое обращение к `body` (ADR-068).
    public var visibleBooks: [BookRecord] {
        arrangement.books(books, revision: dataRevision, sort: sort, filter: filter, query: query,
                          collections: collections, smart: smartCollections,
                          focus: FocusFilterState.shared.filter, context: smartSource.context)
    }

    /// Ячейки полки: серии стопками (ADR-115).
    public var visibleItems: [ShelfItem] {
        arrangement.items(books, revision: dataRevision, sort: sort, filter: filter, query: query,
                          collections: collections, smart: smartCollections,
                          focus: FocusFilterState.shared.filter, context: smartSource.context, stacking: stacking)
    }

    /// Какие серии собирать в стопку — на устройстве, как порядок полки.
    public var stacking: SeriesStacking = SeriesStacking.current {
        didSet { SeriesStacking.current = stacking }
    }

    /// Стопка серии со всей полки — для экрана серии.
    public func seriesStack(named name: String) -> SeriesStack? { Shelf.stack(named: name, in: books) }

    @ObservationIgnored private var arrangement = Shelf.Arrangement()
    /// Растёт при каждом обновлении книг и коллекций: по нему `visibleBooks` понимает, что пора считать заново.
    private var dataRevision = 0
    /// Растёт, когда на полке появилась, исчезла или сменила файл книга: индекс поиска по тексту догоняет.
    public private(set) var contentRevision = 0
    @ObservationIgnored private var contentKeys: [String] = []

    public var series: [String] { Shelf.series(in: books) }

    /// Бумажные книги под открытой умной полкой — блок под обложками (ADR-119).
    public var smartPaper: [PaperBook] {
        guard case .smart(let id) = filter, let smart = smartCollections.first(where: { $0.id == id }) else { return [] }
        let found = smart.paperBooks(paperBooks)
        let query = query.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return found }
        return found.filter { ([$0.title, $0.series ?? ""] + $0.authors).contains { $0.localizedStandardContains(query) } }
    }

    /// Подпись отбора для заголовка полки.
    public var filterTitle: String {
        switch filter {
        case .all: String(localized: "Библиотека")
        case .reading: String(localized: "Читаю")
        case .finished: String(localized: "Прочитанные")
        case .unread: String(localized: "Не начатые")
        case .collection(let id): collections.first { $0.id == id }?.name ?? String(localized: "Коллекция")
        case .series(let name): name
        case .smart(let id): smartCollections.first { $0.id == id }?.name ?? String(localized: "Умная полка")
        case .wishlist: String(localized: "Хочу прочитать")
        case .familyShelf: String(localized: "Общая полка")
        case .paper: String(localized: "На бумаге")
        }
    }

    public func refresh() async {
        books = await store.books()
        collections = await store.collections()
        smartCollections = await store.smartCollections()
        dataRevision += 1
        let keys = books.map { "\($0.id)\($0.contentHash)" }
        if keys != contentKeys {
            contentKeys = keys
            contentRevision += 1
        }
        wishlistCount = Wishlist.pending(await store.wishlist()).count
        paperBooks = await store.paperBooks()
        smartSource.setPaper(paperBooks)
        smartSource.reload(store: store, books: books, collections: collections, shelves: smartCollections)
        // Отбор по удалённой коллекции или исчезнувшей серии — обратно ко всей полке.
        switch filter {
        case .collection(let id) where !collections.contains(where: { $0.id == id }): filter = .all
        case .series(let name) where !series.contains(name): filter = .all
        case .smart(let id) where !smartCollections.contains(where: { $0.id == id }): filter = .all
        default: break
        }
    }

    /// Обложка книги для `body`: только из кэша, без чтения с диска.
    public func coverImage(_ id: UUID) -> UIImage? {
        covers.cached(id).map { UIImage(cgImage: $0) }
    }

    /// Обложка книги: из кэша или с диска, вне главного потока.
    public func loadCover(_ record: BookRecord) async -> UIImage? {
        await covers.image(for: record, store: store).map { UIImage(cgImage: $0) }
    }

    private func coversChanged(_ ids: [UUID]) {
        for id in ids { covers.remove(id) }
        coverRevision += 1
    }

    // MARK: - Импорт

    /// `series` — дозагрузка в серию с её экрана (ADR-115): все файлы встают в неё.
    public func importBooks(at urls: [URL], intoSeries series: String? = nil) async {
        guard importTask == nil else { return }
        let task = Task { await runImport(urls, series: series) }
        importTask = task
        await task.value
        importTask = nil
    }

    /// Остановить пачку: уже добавленные книги остаются на полке.
    public func cancelImport() {
        importTask?.cancel()
    }

    private func runImport(_ urls: [URL], series: String?) async {
        isBusy = true
        importProgress = urls.count > 1 ? (0, urls.count) : nil
        defer {
            isBusy = false
            importProgress = nil
        }
        var failures: [String] = []
        var added: [UUID] = []
        // Словари StarDict и DSL — не на полку, а в словари (ADR-086); итог — алертом.
        let urls = await DictionaryCenter.shared.receive(urls)
        for (index, url) in urls.enumerated() {
            if Task.isCancelled { break }
            // Свои файлы MBook — не на полку, а своему обработчику: книга с заметками —
            // в окно с вопросом (ADR-063), правила источников — в предпросмотр (ADR-075), профиль — в слияние (ADR-074).
            if MBookFileType.receive(url) { continue }
            do {
                switch try await store.importBook(from: url) {
                case .imported(let record), .duplicate(let record): added.append(record.id)
                }
            } catch {
                failures.append("\(url.lastPathComponent): \(error.localizedDescription)")
            }
            if urls.count > 1 { importProgress = (index + 1, urls.count) }
        }
        // Пачка комиксов без ComicInfo — серия по именам файлов; дозагрузка — в свою серию (ADR-115).
        if let series {
            await store.addToSeries(added, name: series)
        } else if added.count > 1 {
            await store.guessSeries(for: added)
        }
        await refresh()
        if !failures.isEmpty {
            errorMessage = failures.joined(separator: "\n")
        }
    }

    // MARK: - Книга

    /// Выпуски серии, выбранные на её экране, — прочитанными (ADR-115). Оценка и отзыв не трогаются.
    public func markFinished(_ records: [BookRecord]) async {
        for record in records where !record.isFinished {
            await store.setFinished(bookID: record.id, rating: record.rating, review: record.review)
        }
        await refresh()
    }

    public func delete(_ records: [BookRecord]) async {
        for record in records {
            await store.delete(record)
            PaginationCache().removeAll(book: record.contentHash)
        }
        coversChanged(records.map(\.id))
        await refresh()
    }

    public func delete(_ record: BookRecord) async {
        await store.delete(record)
        PaginationCache().removeAll(book: record.contentHash)
        coversChanged([record.id])
        await refresh()
    }

    public func update(_ record: BookRecord) async {
        do {
            try await store.update(record)
        } catch {
            errorMessage = error.localizedDescription
        }
        await refresh()
    }

    public func pair(_ record: BookRecord, with other: UUID?) async {
        await store.pair(bookID: record.id, with: other)
        await refresh()
    }

    /// Аудиоверсия текстовой книги (nil — снять связь).
    public func linkAudiobook(text: UUID, audio: UUID?) async {
        await store.linkAudiobook(bookID: text, audiobookID: audio)
        await refresh()
    }

    // MARK: - Умные полки (ADR-082)

    /// Сохранить умную полку (новую или изменённую).
    public func save(_ smart: SmartCollection) async {
        try? await store.saveSmartCollection(smart)
        await refresh()
    }

    public func deleteSmart(_ id: UUID) async {
        try? await store.deleteSmartCollection(id)
        if filter == .smart(id) { filter = .all }
        await refresh()
    }

    /// Открытая умная полка, если выбрана.
    public var currentSmart: SmartCollection? {
        guard case .smart(let id) = filter else { return nil }
        return smartCollections.first { $0.id == id }
    }

    /// Порядок в меню полки: у умной полки со своим порядком меняется её порядок.
    public var shelfSort: Shelf.Sort {
        get { currentSmart?.sort ?? sort }
        set {
            if var smart = currentSmart, smart.sort != nil {
                smart.sort = newValue
                Task { await save(smart) }
            } else {
                sort = newValue
            }
        }
    }

    /// Пересчитать сведения умных полок, не перечитывая полку: индекс поиска дорос.
    public func reloadSmart() {
        guard smartCollections.contains(where: { !$0.fullTextQueries.isEmpty }) else { return }
        smartSource.reload(store: store, books: books, collections: collections, shelves: smartCollections)
    }

    /// «Подходит N книг» в редакторе умной полки.
    public func previewCount(_ smart: SmartCollection) async -> Int {
        await smartSource.count(smart, books: books, store: store)
    }

    /// Правка из редактора: метаданные и, если трогали, обложка.
    public func apply(_ edit: BookEdit) async {
        do {
            try await store.update(edit.record)
            if let cover = edit.cover {
                try await store.setCover(bookID: edit.record.id, data: cover)
                coversChanged([edit.record.id])
            }
        } catch {
            errorMessage = error.localizedDescription
        }
        await refresh()
    }

    /// Сведения из FantLab или Open Library легли в книги (ADR-059): обложки перечитать.
    public func metadataChanged(_ ids: [UUID]) async {
        coversChanged(ids)
        await refresh()
    }

    public func fileURL(for record: BookRecord) async -> URL {
        await store.fileURL(for: record)
    }

    public func document(for record: BookRecord) async -> (any BookDocument)? {
        let interval = Trace.signposter.beginInterval("Открытие документа", id: Trace.signposter.makeSignpostID())
        defer { Trace.signposter.endInterval("Открытие документа", interval) }
        do {
            return try await store.open(record)
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }

    // MARK: - Коллекции

    public func collections(containing record: BookRecord) -> Set<UUID> {
        Set(collections.filter { $0.bookIDs.contains(record.id) }.map(\.id))
    }

    public func createCollection(named name: String, with record: BookRecord? = nil) async {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        do {
            try await store.createCollection(named: name, with: record.map { [$0.id] } ?? [])
        } catch {
            errorMessage = error.localizedDescription
        }
        await refresh()
    }

    public func renameCollection(_ collection: BookCollection, to name: String) async {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        try? await store.renameCollection(collection.id, to: name)
        await refresh()
    }

    public func deleteCollection(_ collection: BookCollection) async {
        try? await store.deleteCollection(collection.id)
        await refresh()
    }

    public func setBook(_ record: BookRecord, in collection: BookCollection, member: Bool) async {
        try? await store.setBook(record.id, in: collection.id, member: member)
        await refresh()
    }
}
#endif
