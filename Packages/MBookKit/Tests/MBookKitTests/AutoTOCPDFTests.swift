import CoreGraphics
import CoreText
import Foundation
import Testing
@testable import MBookFormats
@testable import MBookOCR

/// Книга PDF, нарисованная в тесте (CoreText): титул, страница «Содержание», главы с
/// заголовком крупным жирным со спуском, номера страниц внизу, вклейка без номеров.
enum AutoTOCPDF {
    struct Spec {
        var chapters: Int
        var pagesPerChapter: Int
        /// После какой главы вклейка из двух страниц без номеров.
        var insertAfter: Int?
        var contents = true
    }

    static let size = CGSize(width: 420, height: 620)

    static func font(_ size: CGFloat, bold: Bool = false) -> CTFont {
        CTFontCreateWithName((bold ? "Helvetica-Bold" : "Helvetica") as CFString, size, nil)
    }

    /// Печатный номер первой страницы каждой главы и страница файла.
    static func layout(_ spec: Spec) -> [(printed: Int, file: Int)] {
        var result: [(Int, Int)] = []
        var file = 3  // 0 — обложка, 1 — титул, 2 — содержание, печатная 1 — страница 3
        var printed = 1
        for chapter in 0..<spec.chapters {
            result.append((printed, file))
            file += spec.pagesPerChapter
            printed += spec.pagesPerChapter
            if chapter == spec.insertAfter { file += 2 }
        }
        return result
    }

    static func data(_ spec: Spec) -> Data {
        let output = NSMutableData()
        var box = CGRect(origin: .zero, size: size)
        let consumer = CGDataConsumer(data: output)!
        let context = CGContext(consumer: consumer, mediaBox: &box, nil)!
        func draw(_ text: String, x: CGFloat, top: CGFloat, size: CGFloat, bold: Bool = false) {
            let attributed = NSAttributedString(string: text, attributes: [kCTFontAttributeName as NSAttributedString.Key: font(size, bold: bold)])
            let line = CTLineCreateWithAttributedString(attributed)
            context.textPosition = CGPoint(x: x, y: Self.size.height - top - size)
            CTLineDraw(line, context)
        }
        let words = ["вечер", "дорога", "окно", "свет", "ветер", "дом", "река", "город", "поле", "небо", "слово", "письмо"]
        func prose(from top: CGFloat, seed: Int) {
            var y = top
            var row = 0
            while y < 560 {
                draw((0..<9).map { words[(seed * 7 + row * 3 + $0) % words.count] }.joined(separator: " "), x: 40, top: y, size: 10)
                y += 13
                row += 1
            }
        }
        let starts = layout(spec)
        let titles = (0..<spec.chapters).map { "Название главы \($0 + 1)" }
        let lastFile = starts.last!.file + spec.pagesPerChapter
        var printedOf: [Int: Int] = [:]
        for start in starts {
            for offset in 0..<spec.pagesPerChapter { printedOf[start.file + offset] = start.printed + offset }
        }
        for page in 0..<lastFile {
            context.beginPDFPage(nil)
            if page == 1 {
                draw("ВОЙНА И МИР", x: 130, top: 250, size: 20, bold: true)
            } else if page == 2, spec.contents {
                draw("Содержание", x: 160, top: 60, size: 14, bold: true)
                for (index, start) in starts.enumerated() {
                    draw("Глава \(index + 1). \(titles[index]) ........ \(start.printed)", x: 40, top: 100 + CGFloat(index % 28) * 16, size: 10)
                }
            } else if let chapter = starts.firstIndex(where: { $0.file == page }) {
                draw("Глава \(chapter + 1)", x: 170, top: 150, size: 18, bold: true)
                draw(titles[chapter], x: 130, top: 178, size: 14, bold: true)
                prose(from: 220, seed: page)
            } else if let printed = printedOf[page] {
                prose(from: 50, seed: page)
                draw(String(printed), x: 205, top: 585, size: 9)
            } else if page > 2 {
                draw("Иллюстрация", x: 170, top: 300, size: 12)
            }
            context.endPDFPage()
        }
        context.closePDF()
        return output as Data
    }
}

@Suite("Оглавление по тексту: PDF через PDFKit")
struct AutoTOCPDFTests {
    @Test func syntheticBook() throws {
        let spec = AutoTOCPDF.Spec(chapters: 6, pagesPerChapter: 5, insertAfter: 2)
        let data = AutoTOCPDF.data(spec)
        let collected = try #require(AutoTOCPages.collect(format: .pdf, data: data, hash: "autotoc-test-\(UUID().uuidString)"))
        #expect(collected.missing.count <= 1)  // обложка пустая
        let toc = AutoTOCPages.build(collected, recognized: 0)
        let layout = AutoTOCPDF.layout(spec)
        #expect(toc.source == .contents)
        #expect(toc.contentsPages == [2])
        #expect(toc.entries.map(\.page) == layout.map(\.file))
        #expect(toc.entries.allSatisfy { $0.verified })
        #expect(toc.entries.first?.title == "Глава 1. Название главы 1")
        // Печатная страница после вклейки — по своему смещению.
        #expect(toc.map.page(for: .arabic(layout[4].printed + 1)) == layout[4].file + 1)
        if let path = ProcessInfo.processInfo.environment["MBOOK_AUTOTOC_SAMPLE"] {
            // Образец побольше для замера в mbook-dump --autotoc.
            try AutoTOCPDF.data(.init(chapters: 28, pagesPerChapter: 14, insertAfter: 14)).write(to: URL(fileURLWithPath: path))
        }
    }

    @Test func headingsWithoutContentsPage() throws {
        let spec = AutoTOCPDF.Spec(chapters: 5, pagesPerChapter: 4, insertAfter: nil, contents: false)
        let collected = try #require(AutoTOCPages.collect(format: .pdf, data: AutoTOCPDF.data(spec), hash: "autotoc-test-\(UUID().uuidString)"))
        let toc = AutoTOCPages.build(collected, recognized: 0)
        #expect(toc.source == .headings)
        #expect(toc.entries.map(\.page) == AutoTOCPDF.layout(spec).map(\.file))
        #expect(toc.entries.map(\.title).first == "Глава 1. Название главы 1")
    }
}
