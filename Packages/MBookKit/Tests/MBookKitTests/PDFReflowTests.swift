import CoreGraphics
import CoreText
import Foundation
import MBookDomain
import PDFKit
import Testing
@testable import MBookFormats

/// Синтетический PDF, нарисованный в тесте: две колонки, колонтитул, номера страниц,
/// перенос со знаком дефиса, сноска, картинка, абзац через колонку и страницу.
enum SyntheticPDF {
    struct Slot {
        var page: Int
        var x: CGFloat
        var width: CGFloat
        /// Сверху вниз, в пунктах от верха страницы.
        var top: CGFloat
        var bottom: CGFloat
    }

    static let size = CGSize(width: 400, height: 600)
    static let body: CGFloat = 10
    static let leading: CGFloat = 13
    static let indent: CGFloat = 15

    static func font(_ size: CGFloat, bold: Bool = false) -> CTFont {
        CTFontCreateWithName((bold ? "Helvetica-Bold" : "Helvetica") as CFString, size, nil)
    }

    /// Строка: слова, «сло|во» — перенос в этом месте, «слово^1» — знак сноски мелким кеглем.
    static func attributed(_ tokens: [String]) -> NSAttributedString {
        let result = NSMutableAttributedString()
        let normal: [NSAttributedString.Key: Any] = [kCTFontAttributeName as NSAttributedString.Key: font(body)]
        let small: [NSAttributedString.Key: Any] = [kCTFontAttributeName as NSAttributedString.Key: font(6)]
        for (index, token) in tokens.enumerated() {
            if index > 0 { result.append(NSAttributedString(string: " ", attributes: normal)) }
            if let caret = token.firstIndex(of: "^") {
                result.append(NSAttributedString(string: String(token[..<caret]), attributes: normal))
                result.append(NSAttributedString(string: String(token[token.index(after: caret)...]), attributes: small))
            } else {
                result.append(NSAttributedString(string: token, attributes: normal))
            }
        }
        return result
    }

    static func width(_ tokens: [String]) -> CGFloat {
        CGFloat(CTLineGetTypographicBounds(CTLineCreateWithAttributedString(attributed(tokens)), nil, nil, nil))
    }

    /// Строки абзаца по ширине; «|» в слове — принудительный перенос с дефисом.
    static func wrap(_ text: String, width: CGFloat, firstIndent: CGFloat) -> [[String]] {
        var lines: [[String]] = []
        var current: [String] = []
        var limit = width - firstIndent
        for word in text.split(separator: " ").map(String.init) {
            if let bar = word.firstIndex(of: "|") {
                let head = String(word[..<bar]) + "-"
                let tail = String(word[word.index(after: bar)...])
                current.append(head)
                lines.append(current)
                current = [tail]
                limit = width
                continue
            }
            if !current.isEmpty, Self.width(current + [word]) > limit {
                lines.append(current)
                current = []
                limit = width
            }
            current.append(word)
        }
        if !current.isEmpty { lines.append(current) }
        return lines
    }

    struct Placed {
        var page: Int
        var tokens: [String]
        var x: CGFloat
        var top: CGFloat
        var justify: CGFloat?
    }

    /// Абзацы по слотам подряд: красная строка у каждого абзаца, кроме первого после заголовка.
    static func flow(_ paragraphs: [(text: String, indent: Bool)], into slots: [Slot]) -> [Placed] {
        var placed: [Placed] = []
        var slotIndex = 0
        var y = slots[0].top
        for paragraph in paragraphs {
            let slotWidth = slots[slotIndex].width
            let lines = wrap(paragraph.text, width: slotWidth, firstIndent: paragraph.indent ? indent : 0)
            for (index, line) in lines.enumerated() {
                if y + leading > slots[slotIndex].bottom {
                    slotIndex += 1
                    y = slots[slotIndex].top
                }
                let slot = slots[slotIndex]
                let offset: CGFloat = index == 0 && paragraph.indent ? indent : 0
                let last = index == lines.count - 1
                placed.append(Placed(page: slot.page, tokens: line, x: slot.x + offset, top: y, justify: last ? nil : slot.width - offset))
                y += leading
            }
        }
        return placed
    }

    static func draw(_ context: CGContext, _ string: NSAttributedString, x: CGFloat, top: CGFloat, justify: CGFloat? = nil) {
        var line = CTLineCreateWithAttributedString(string)
        if let justify {
            // Выключка пробелами (kern у пробела), а не по буквам: так набирает большинство PDF.
            let natural = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
            let spaces = (string.string as NSString).components(separatedBy: " ").count - 1
            if spaces > 0, justify > natural {
                let extra = (justify - natural) / CGFloat(spaces)
                let spaced = NSMutableAttributedString(attributedString: string)
                for index in 0..<spaced.length where (spaced.string as NSString).character(at: index) == 0x20 {
                    spaced.addAttribute(kCTKernAttributeName as NSAttributedString.Key, value: extra, range: NSRange(location: index, length: 1))
                }
                line = CTLineCreateWithAttributedString(spaced)
            }
        }
        context.textPosition = CGPoint(x: x, y: size.height - top - body)
        CTLineDraw(line, context)
    }

    static func plain(_ text: String, size: CGFloat, bold: Bool = false) -> NSAttributedString {
        NSAttributedString(string: text, attributes: [kCTFontAttributeName as NSAttributedString.Key: font(size, bold: bold)])
    }

    static let paragraphA = "Первый абзац начинается здесь и тянется через всю левую колонку страницы, переходя затем в правую колонку без всякого отступа, как и положено сплошному тексту книги; здесь стоит сноска^1 и сразу после неё слово, которое разорвано пере|носом, чтобы проверить склейку слов на границе строк."
    static let paragraphB = "Второй абзац начинается с красной строки в правой колонке и продолжается на следующей странице, потому что текста в нём больше, чем помещается в остаток колонки, и читатель не должен заметить этого разрыва между страницами книги вовсе."
    static let paragraphC = "Третий абзац короткий и заканчивает левую колонку второй страницы."
    static let paragraphD = "Четвёртый абзац стоит под картинкой в правой колонке и тянется на несколько строк, чтобы страница выглядела как настоящая двухколонная."
    static let paragraphE = "Во второй главе текст идёт одной широкой колонкой, а заголовок набран крупным жирным шрифтом."

    /// Ожидаемый текст абзаца: переносы склеены, знак сноски — цифрой.
    static func expected(_ text: String) -> String {
        text.replacingOccurrences(of: "|", with: "").replacingOccurrences(of: "^", with: "")
    }

    static func make() -> Data {
        let data = NSMutableData()
        var box = CGRect(origin: .zero, size: size)
        let consumer = CGDataConsumer(data: data as CFMutableData)!
        let context = CGContext(consumer: consumer, mediaBox: &box, nil)!
        let left: CGFloat = 30
        let right: CGFloat = 215
        let column: CGFloat = 155
        // Две колонки на первых двух страницах.
        let slots = [
            Slot(page: 0, x: left, width: column, top: 90, bottom: 207),
            Slot(page: 0, x: right, width: column, top: 90, bottom: 207),
            Slot(page: 1, x: left, width: column, top: 50, bottom: 260),
        ]
        let placed = flow([(paragraphA, false), (paragraphB, true), (paragraphC, true)], into: slots)
        let pageTwoRight = flow([(paragraphD, false)], into: [Slot(page: 1, x: right, width: column, top: 170, bottom: 260)])
        let pageThree = flow([(paragraphE, false)], into: [Slot(page: 2, x: left, width: 340, top: 90, bottom: 400)])
        for page in 0..<3 {
            context.beginPDFPage(nil)
            // Колонтитул и номер страницы.
            draw(context, plain("Колонтитул книги", size: 8), x: 150, top: 15)
            draw(context, plain("\(page + 1)", size: 9), x: 195, top: 575)
            if page == 0 { draw(context, plain("Глава первая", size: 16, bold: true), x: 140, top: 50) }
            if page == 2 { draw(context, plain("Глава вторая", size: 16, bold: true), x: 140, top: 50) }
            for line in (placed + pageTwoRight + pageThree) where line.page == page {
                draw(context, attributed(line.tokens), x: line.x, top: line.top, justify: line.justify)
            }
            if page == 0 {
                // Сноска: знак мелким кеглем, текст — восьмым.
                let note = NSMutableAttributedString(attributedString: plain("1", size: 6))
                note.append(plain(" Это текст сноски внизу страницы.", size: 8))
                draw(context, note, x: left, top: 520)
            }
            if page == 1 {
                // Картинка над четвёртым абзацем.
                let image = CGContext(data: nil, width: 30, height: 20, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
                image.setFillColor(CGColor(red: 0.8, green: 0.1, blue: 0.1, alpha: 1))
                image.fill(CGRect(x: 0, y: 0, width: 30, height: 20))
                context.draw(image.makeImage()!, in: CGRect(x: right, y: size.height - 160, width: 150, height: 100))
            }
            context.endPDFPage()
        }
        context.closePDF()
        return data as Data
    }
}

@Suite("PDF вашей вёрсткой")
struct PDFReflowTests {
    static func build() throws -> ReflowBook {
        try PDFReflowDocument.build(data: SyntheticPDF.make(), scanPage: { _, _ in nil })
    }

    static func paragraphs(_ book: ReflowBook) -> [String] {
        book.chapters.flatMap(\.blocks).compactMap { block in
            if case .paragraph = block { return block.text } else { return nil }
        }
    }

    @Test func extractorSeesColumnsFontsAndImage() throws {
        let document = try #require(PDFDocument(data: SyntheticPDF.make()))
        let first = try #require(PDFTextExtractor.page(document.page(at: 0)!, index: 0))
        #expect(first.lines.contains { $0.text.contains("Глава первая") && $0.isBold && $0.size == 16 })
        #expect(first.lines.contains { $0.runs.contains { $0.text == "1" && $0.size == 6 } })
        let second = try #require(PDFTextExtractor.page(document.page(at: 1)!, index: 1))
        #expect(second.images.count == 1)
        let image = try #require(second.images.first)
        #expect(abs(image.minX - 215) < 1 && abs(image.minY - 60) < 1 && abs(image.width - 150) < 1)
    }

    @Test func chaptersFromHeadings() throws {
        let book = try Self.build()
        #expect(book.chapters.map(\.title) == ["Глава первая", "Глава вторая"])
        #expect(book.pageCount == 3)
    }

    @Test func runningHeadersAndPageNumbersRemoved() throws {
        let text = try Self.build().plainText
        #expect(!text.contains("Колонтитул"))
        for paragraph in Self.paragraphs(try Self.build()) {
            #expect(!["1", "2", "3"].contains(paragraph.trimmingCharacters(in: .whitespaces)))
        }
    }

    @Test func readingOrderColumnsHyphensAndPageBreaks() throws {
        let paragraphs = Self.paragraphs(try Self.build())
        #expect(paragraphs == [
            SyntheticPDF.expected(SyntheticPDF.paragraphA),
            SyntheticPDF.expected(SyntheticPDF.paragraphB),
            SyntheticPDF.expected(SyntheticPDF.paragraphC),
            SyntheticPDF.expected(SyntheticPDF.paragraphD),
            SyntheticPDF.expected(SyntheticPDF.paragraphE),
        ])
    }

    @Test func footnoteBecomesProjectFootnote() throws {
        let book = try Self.build()
        #expect(book.notes.count == 1)
        let (id, spans) = try #require(book.notes.first)
        #expect(spans.map(\.text).joined() == "Это текст сноски внизу страницы.")
        let reference = book.chapters.flatMap(\.blocks).compactMap { block -> ReflowBook.Span? in
            guard case let .paragraph(spans) = block else { return nil }
            return spans.first { $0.note != nil }
        }
        #expect(reference.map(\.note) == [id])
        #expect(reference.first?.text == "1")
    }

    @Test func imageInReadingOrderAndPageAnchors() throws {
        let book = try Self.build()
        let blocks = book.chapters[0].blocks
        let imageIndex = try #require(blocks.firstIndex { if case .image = $0 { true } else { false } })
        #expect(blocks[imageIndex - 1].text == SyntheticPDF.expected(SyntheticPDF.paragraphC))
        #expect(blocks[imageIndex + 1].text == SyntheticPDF.expected(SyntheticPDF.paragraphD))
        // Якорь второй страницы — внутри второго абзаца, перед продолжением.
        var anchors: [String] = []
        for block in book.chapters.flatMap(\.blocks) { anchors += ReflowAssembler.anchors(of: block, leadingOnly: false) }
        #expect(anchors == ["pdf-page-0", "pdf-page-1", "pdf-page-2"])
    }

    @Test func documentRendersChaptersFootnotesAndRegions() async throws {
        let data = SyntheticPDF.make()
        let book = try PDFReflowDocument.build(data: data, scanPage: { _, _ in nil })
        let document = PDFReflowDocument(book: book, data: data, metadata: BookMetadata(title: "PDF"))
        #expect(document.spine.count == 2)
        #expect(document.toc.map(\.title) == ["Глава первая", "Глава вторая"])
        let chapter = try await document.content(of: document.spine[0])
        #expect(chapter.plainText.contains("сноска1 и сразу"))
        #expect(document.footnotes.count == 1)
        guard case let .block(_, _, children) = chapter,
              let figure = children.first(where: { if case .block(.figure, _, _) = $0 { true } else { false } }),
              case let .block(_, _, parts) = figure,
              let image = parts.compactMap({ if case let .image(ref, _, _) = $0 { ref } else { nil } }).first else {
            Issue.record("нет картинки")
            return
        }
        let png = try await document.resource(image)
        #expect(png.count > 100)
    }

    @Test func blankScanPageBecomesImage() {
        let pages = [
            ReflowPage(index: 0, size: CGSize(width: 400, height: 600), lines: []),
        ]
        let book = ReflowAssembler.assemble(pages)
        guard case let .image(page, _, _, width, height, anchors)? = book.chapters.first?.blocks.first else {
            Issue.record("нет картинки страницы")
            return
        }
        #expect(page == 0 && width == 400 && height == 600 && anchors == ["pdf-page-0"])
    }

    @Test func pageNumberPatterns() {
        for number in ["12", "— 12 —", "- 7 -", "xiv", "Стр. 5", "12 / 300"] { #expect(ReflowAssembler.isPageNumber(number)) }
        for text in ["Глава 12", "12 стульев", "1941 год"] { #expect(!ReflowAssembler.isPageNumber(text)) }
    }
}
