import Foundation
import MBookDomain
import MBookTypeset
import Testing
@testable import MBookLibrary
@testable import MBookReader

@Suite("Дубликаты")
struct DuplicatesTests {
    @Test("Группы: название без приписок и знаков, фамилия автора")
    func groups() {
        let books = [
            ShelfTests.book("Дюна", "Фрэнк Герберт", added: 1),
            ShelfTests.book("«Дюна» (fb2)", "Ф. Герберт", added: 2),
            ShelfTests.book("Дюна", "Другой Автор", added: 3),
            ShelfTests.book("Мессия Дюны", "Фрэнк Герберт", added: 4),
        ]
        let groups = Duplicates.groups(books)
        #expect(groups.count == 1)
        #expect(Set(groups[0].map { $0.addedAt.timeIntervalSince1970 }) == [1, 2])
    }

    @Test("Слияние: цитата находится по тексту, место и коллекции переезжают, вторая книга удаляется")
    func merge() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("dup-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = LibraryStore(root: root.appendingPathComponent("lib"))
        let old = root.appendingPathComponent("old.fb2")
        let new = root.appendingPathComponent("new.fb2")
        try UpdateTests.fb2(chapters: 2).write(to: old)
        try UpdateTests.fb2(chapters: 3).write(to: new)
        guard case .imported(let removed) = try await store.importBook(from: old),
              case .imported(let kept) = try await store.importBook(from: new) else {
            Issue.record("не импортировались")
            return
        }
        #expect(Duplicates.groups(await store.books()).first?.count == 2)

        // В старой редакции — цитата во второй главе и место чтения.
        let document = try await store.open(removed)
        let chapterText = await BookSearchService(document: document, settings: ReaderSettings()).chapterText(at: 1)
        let start = (chapterText as NSString).range(of: "Текст главы 2").location
        try #require(start != NSNotFound)
        try await store.save(BookAnnotations(highlights: [
            Highlight(spineIndex: 1, startOffset: start, endOffset: start + 13, text: "Текст главы 2", color: .pink),
        ]), for: removed.id)
        await store.updateProgress(bookID: removed.id, locator: ReadingLocator(spineIndex: 1, characterOffset: start, progression: 0.5))
        let shelf = try await store.createCollection(named: "Фанфики", with: [removed.id])

        let result = try await BookMerger(store: store).merge(keep: kept.id, remove: removed.id)
        #expect(result.movedHighlights == 1)
        #expect(result.lostHighlights == 0)
        #expect(await store.book(id: removed.id) == nil)
        let quote = try #require(await store.annotations(for: kept.id).highlights.first)
        #expect(quote.color == .pink)
        let keptText = await BookSearchService(document: try await store.open(kept), settings: ReaderSettings()).chapterText(at: quote.spineIndex)
        #expect((keptText as NSString).substring(with: NSRange(location: quote.startOffset, length: 13)) == "Текст главы 2")
        #expect(await store.book(id: kept.id)?.locator != nil)
        #expect(await store.collections().first { $0.id == shelf.id }?.bookIDs == [kept.id])
    }
}
