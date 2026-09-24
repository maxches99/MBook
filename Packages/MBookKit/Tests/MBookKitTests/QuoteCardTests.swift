import Foundation
import ImageIO
import Testing
@testable import MBookSharedUI

@Suite("Карточка цитаты")
@MainActor
struct QuoteCardTests {
    @Test("PNG нужного размера для квадрата и сторис", arguments: QuoteCard.Shape.allCases)
    func render(shape: QuoteCard.Shape) throws {
        let card = QuoteCard(
            text: "Рукописи не горят. Никогда и ничего не просите! Никогда и ничего, и в особенности у тех, кто сильнее вас.",
            title: "Мастер и Маргарита", author: "Михаил Булгаков", fontFamily: "Georgia",
            style: shape == .square ? .sepia : .night, shape: shape
        )
        let data = try #require(card.png())
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(image.width == Int(shape.size.width * 3))
        #expect(image.height == Int(shape.size.height * 3))
        if let dir = ProcessInfo.processInfo.environment["MBOOK_PREVIEW_DIR"] {
            try data.write(to: URL(fileURLWithPath: dir).appendingPathComponent("card-\(shape.rawValue).png"))
        }
    }
}
