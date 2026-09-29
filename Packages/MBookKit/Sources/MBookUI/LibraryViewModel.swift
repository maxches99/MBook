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
    public private(set) var covers: [UUID: UIImage] = [:]
    public private(set) var collections: [BookCollection] = []
    public private(set) var smartCollections: [SmartCollection] = []
    /// Сколько книг ждёт в «Хочу прочитать» — для боковой панели.
    public private(set) var wishlistCount = 0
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

    public init(store: LibraryStore) {
        self.store = store
    }

    /// Полка в выбранном порядке, с отбором и поиском.
    public var visibleBooks: [BookRecord] {
        Shelf.arrange(books, sort: sort, filter: filter, query: query, collections: collections, smart: smartCollections)
    }

    public var series: [String] { Shelf.series(in: books) }

    /// Подпись отбора для заголовка полки.
    public var filterTitle: String {
        switch filter {
        case .all: String(localized: "Библиотека")
        case .reading: String(localized: "Читаю")
        case .finished: String(localized: "Прочитанные")
        case .unread: String(localized: "Не начатые")
        case .collection(let id): collections.first { $0.id == id }?.name ?? String(localized: "Коллекция")
        case .series(let name): name
        case .smart(let id): smartCollections.first { $0.id == id }?.name ?? String(localized: "Умная коллекция")
        case .wishlist: String(localized: "Хочу прочитать")
        }
    }

    public func refresh() async {
        books = await store.books()
        collections = await store.collections()
        smartCollections = await store.smartCollections()
        wishlistCount = Wishlist.pending(await store.wishlist()).count
        // Отбор по удалённой коллекции или исчезнувшей серии — обратно ко всей полке.
        switch filter {
        case .collection(let id) where !collections.contains(where: { $0.id == id }): filter = .all
        case .series(let name) where !series.contains(name): filter = .all
        case .smart(let id) where !smartCollections.contains(where: { $0.id == id }): filter = .all
        default: break
        }
        await loadCovers()
    }

    // MARK: - Импорт

    public func importBooks(at urls: [URL]) async {
        guard importTask == nil else { return }
        let task = Task { await runImport(urls) }
        importTask = task
        await task.value
        importTask = nil
    }

    /// Остановить пачку: уже добавленные книги остаются на полке.
    public func cancelImport() {
        importTask?.cancel()
    }

    private func runImport(_ urls: [URL]) async {
        isBusy = true
        importProgress = urls.count > 1 ? (0, urls.count) : nil
        defer {
            isBusy = false
            importProgress = nil
        }
        var failures: [String] = []
        for (index, url) in urls.enumerated() {
            if Task.isCancelled { break }
            // Книга с заметками (ADR-063): не на полку, а в окно с вопросом.
            if SharePackage.isPackage(url) {
                NotificationCenter.default.post(name: .sharePackageReceived, object: nil, userInfo: ["url": url])
                continue
            }
            do {
                _ = try await store.importBook(from: url)
            } catch {
                failures.append("\(url.lastPathComponent): \(error.localizedDescription)")
            }
            if urls.count > 1 { importProgress = (index + 1, urls.count) }
        }
        await refresh()
        if !failures.isEmpty {
            errorMessage = failures.joined(separator: "\n")
        }
    }

    // MARK: - Книга

    public func delete(_ record: BookRecord) async {
        await store.delete(record)
        PaginationCache().removeAll(book: record.contentHash)
        covers[record.id] = nil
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

    /// Сохранить умную коллекцию (новую или изменённую).
    public func save(_ smart: SmartCollection) async {
        var list = smartCollections.filter { $0.id != smart.id }
        let index = smartCollections.firstIndex { $0.id == smart.id } ?? list.count
        list.insert(smart, at: min(index, list.count))
        try? await store.saveSmartCollections(list)
        await refresh()
    }

    public func deleteSmart(_ id: UUID) async {
        try? await store.saveSmartCollections(smartCollections.filter { $0.id != id })
        if filter == .smart(id) { filter = .all }
        await refresh()
    }

    /// Правка из редактора: метаданные и, если трогали, обложка.
    public func apply(_ edit: BookEdit) async {
        do {
            try await store.update(edit.record)
            if let cover = edit.cover {
                try await store.setCover(bookID: edit.record.id, data: cover)
                covers[edit.record.id] = nil
            }
        } catch {
            errorMessage = error.localizedDescription
        }
        await refresh()
    }

    /// Сведения из FantLab или Open Library легли в книги (ADR-059): обложки перечитать.
    public func metadataChanged(_ ids: [UUID]) async {
        for id in ids { covers[id] = nil }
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

    private func loadCovers() async {
        for record in books where covers[record.id] == nil && record.hasCover {
            guard let data = await store.coverData(for: record), let image = UIImage(data: data) else { continue }
            covers[record.id] = image
        }
    }
}
#endif
