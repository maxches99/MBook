import Foundation
import MBookExport
import MBookLibrary
import Observation

/// Словарик: слова одной книги или всей библиотеки. Слова живут в аннотациях
/// книг; правка отсюда — прочитать, поменять, записать и сказать открытой
/// читалке, что аннотации изменились (она сольёт их со своими, как пришедшие
/// синхронизацией, — удалённое не вернётся, повторение не потеряется).
@MainActor
@Observable
public final class VocabularyController {
    public struct Entry: Identifiable, Hashable, Sendable {
        public var word: VocabularyWord
        public let book: BookRecord
        public var id: UUID { word.id }
    }

    public private(set) var entries: [Entry] = []
    public private(set) var isLoaded = false
    public let store: LibraryStore
    /// nil — вся библиотека.
    public let bookID: UUID?

    public init(store: LibraryStore, bookID: UUID? = nil) {
        self.store = store
        self.bookID = bookID
    }

    public func load() async {
        let books: [BookRecord]
        if let bookID {
            books = await store.book(id: bookID).map { [$0] } ?? []
        } else {
            books = await store.books()
        }
        var result: [Entry] = []
        for book in books {
            for word in await store.annotations(for: book.id).words { result.append(Entry(word: word, book: book)) }
        }
        entries = result.sorted { ($0.word.createdAt, $0.id.uuidString) > ($1.word.createdAt, $1.id.uuidString) }
        isLoaded = true
    }

    /// Поиск по слову, переводу, предложению и названию книги.
    public func filtered(_ query: String) -> [Entry] {
        let query = query.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return entries }
        return entries.filter { entry in
            [entry.word.term, entry.word.translation ?? "", entry.word.context, entry.book.title]
                .contains { $0.localizedCaseInsensitiveContains(query) }
        }
    }

    /// Карточки на сегодня.
    public func dueToday(on date: Date = Date()) -> [Entry] {
        let byID = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) })
        return VocabularyReview.due(entries.map(\.word), on: date).compactMap { byID[$0.id] }
    }

    public func delete(_ ids: Set<UUID>) async {
        for (bookID, list) in Dictionary(grouping: entries.filter { ids.contains($0.id) }, by: \.book.id) {
            await update(bookID) { $0.removeWords(Set(list.map(\.id))) }
        }
        entries.removeAll { ids.contains($0.id) }
    }

    public func setTranslation(_ text: String?, for entry: Entry) async {
        await update(entry.book.id) { $0.setTranslation(text, for: entry.id) }
        await reload(entry)
    }

    public func review(_ entry: Entry, _ grade: ReviewGrade, at date: Date = Date()) async {
        await update(entry.book.id) { annotations in
            guard let index = annotations.words.firstIndex(where: { $0.id == entry.id }) else { return }
            annotations.words[index].review(grade, at: date)
        }
        await reload(entry)
    }

    /// Файл для Anki — во «Поделиться».
    public func ankiFile(for list: [Entry]? = nil) -> URL? {
        let list = (list ?? entries).sorted { ($0.book.title, $0.word.spineIndex, $0.word.characterOffset) < ($1.book.title, $1.word.spineIndex, $1.word.characterOffset) }
        guard !list.isEmpty else { return nil }
        return try? AnkiExporter.file(list.map { AnkiExporter.Entry(word: $0.word, bookTitle: $0.book.title) })
    }

    public func entry(_ id: UUID) -> Entry? { entries.first { $0.id == id } }

    private func reload(_ entry: Entry) async {
        guard let fresh = await store.annotations(for: entry.book.id).words.first(where: { $0.id == entry.id }),
              let index = entries.firstIndex(where: { $0.id == entry.id }) else { return }
        entries[index].word = fresh
    }

    private func update(_ bookID: UUID, _ change: (inout BookAnnotations) -> Void) async {
        var annotations = await store.annotations(for: bookID)
        change(&annotations)
        try? await store.save(annotations, for: bookID)
        NotificationCenter.default.post(name: .syncDidUpdateBook, object: nil, userInfo: ["bookID": bookID])
    }
}
