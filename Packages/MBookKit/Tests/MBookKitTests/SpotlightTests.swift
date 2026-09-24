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
}
