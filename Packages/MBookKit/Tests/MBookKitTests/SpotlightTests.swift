import CoreSpotlight
import Foundation
import Testing
@testable import MBookLibrary
@testable import MBookSharedUI

@Suite("Spotlight")
struct SpotlightTests {
    @Test("Идентификаторы книги и цитаты разбираются обратно")
    func identifiers() {
        let book = UUID()
        let quote = UUID()
        #expect(SpotlightIndexer.target(from: SpotlightIndexer.identifier(book: book)) == .init(bookID: book, highlightID: nil))
        #expect(SpotlightIndexer.target(from: SpotlightIndexer.identifier(book: book, highlight: quote)) == .init(bookID: book, highlightID: quote))
        #expect(SpotlightIndexer.target(from: "quote:мусор") == nil)
        #expect(SpotlightIndexer.target(from: "") == nil)
    }

    @Test("Элементы: книга с автором и серией, цитата с текстом и заметкой")
    func items() {
        var record = ShelfTests.book("Мастер и Маргарита", "Михаил Булгаков", added: 1, series: "Собрание", index: 3)
        record.annotation = "Роман о дьяволе в Москве."
        let book = SpotlightIndexer.bookItem(record, cover: nil)
        #expect(book.attributeSet.title == "Мастер и Маргарита")
        #expect(book.attributeSet.contentDescription?.contains("Собрание") == true)
        #expect(book.domainIdentifier == SpotlightIndexer.booksDomain)

        let highlight = Highlight(spineIndex: 0, startOffset: 0, endOffset: 5, text: "Рукописи не горят", note: "главное")
        let quote = SpotlightIndexer.quoteItem(highlight, record: record)
        #expect(quote.attributeSet.textContent == "Рукописи не горят")
        #expect(quote.attributeSet.contentDescription?.contains("главное") == true)
        #expect(SpotlightIndexer.target(from: quote.uniqueIdentifier)?.highlightID == highlight.id)
    }

    @Test("План индекса: без прошлого — с нуля, потом только изменившееся и исчезнувшее")
    func plan() {
        let record = ShelfTests.book("Мастер и Маргарита", "Михаил Булгаков", added: 1)
        func item(_ id: String, _ signature: String) -> SpotlightPlan.Item {
            SpotlightPlan.Item(id: id, signature: signature, record: record, highlight: nil)
        }
        let items = [item("a", "1"), item("b", "1"), item("c", "1")]

        let first = SpotlightPlan.diff(items, saved: nil)
        #expect(first.isFull && first.changed.count == 3 && !first.isEmpty)

        let saved = SpotlightPlan.state(of: items)
        #expect(SpotlightPlan.diff(items, saved: saved).isEmpty)

        // b изменилась, c исчезла, d появилась.
        let next = [item("a", "1"), item("b", "2"), item("d", "1")]
        let diff = SpotlightPlan.diff(next, saved: saved)
        #expect(!diff.isFull)
        #expect(diff.changed.map(\.id) == ["b", "d"])
        #expect(diff.removed == ["c"])

        // Состояние переживает перезапуск: файл читается обратно тем же.
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("spotlight-\(UUID().uuidString)/state.json")
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        SpotlightPlan.saveState(saved, to: file)
        #expect(SpotlightPlan.loadState(from: file) == saved)
        #expect(SpotlightPlan.loadState(from: file.appendingPathExtension("нет")) == nil)
    }

    @Test("Подпись книги стабильна, пока в индекс уходит то же, и меняется с открытием книги")
    func signatures() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("spotlight-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LibraryStore(root: root)
        let url = root.appendingPathComponent("sample.txt")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try "Первая книга. Её текст.".write(to: url, atomically: true, encoding: .utf8)
        guard case .imported(let record) = try await store.importBook(from: url) else { Issue.record("не импортировалась"); return }

        let before = await SpotlightPlan.items(in: store)
        #expect(before.count == 1)
        #expect(await SpotlightPlan.items(in: store).first?.signature == before.first?.signature)

        await store.markOpened(bookID: record.id)
        let after = await SpotlightPlan.items(in: store)
        #expect(after.first?.signature != before.first?.signature)
    }
}
