import CoreText
import Foundation
import MBookDomain
@testable import MBookFormatEPUB
import MBookXML
@testable import MBookTypeset
import Testing

@Suite("Таблицы")
struct TableTests {
    static func table(_ rows: [[String]], header: Bool = true) -> DocumentNode {
        let children = rows.enumerated().map { index, cells in
            DocumentNode.block(.tableRow, attrs: NodeAttributes(), children: cells.map {
                .block(.tableCell(header: header && index == 0), attrs: NodeAttributes(), children: [.text($0)])
            })
        }
        return .block(.section(id: nil), attrs: NodeAttributes(), children: [
            .block(.paragraph, attrs: NodeAttributes(), children: [.text("До таблицы.")]),
            .block(.table, attrs: NodeAttributes(), children: children),
            .block(.paragraph, attrs: NodeAttributes(), children: [.text("После таблицы.")]),
        ])
    }

    static func build(_ node: DocumentNode, width: Double = 358) -> TypesetChapter {
        AttributedBuilder(settings: ReaderSettings()).build(.init(
            node: node, spineIndex: 0, columnWidth: width, columnHeight: 700, bookLanguage: "ru"
        ))
    }

    @Test("Узкая таблица — строки с табуляцией, колонки встают по одним позициям")
    func grid() {
        let chapter = Self.build(Self.table([["Год", "Тираж", "Цена"], ["1913", "3000", "1 р."], ["1924", "12 000", "80 к."]]))
        let text = chapter.attributed.string
        #expect(text.contains("Год\tТираж\tЦена"))
        #expect(text.contains("1924\t12 000\t80 к."))
        // Вторая колонка во всех строках начинается с одной и той же x.
        let framesetter = CTFramesetterCreateWithAttributedString(chapter.attributed)
        let frame = CTFramesetterCreateFrame(framesetter, CFRange(), CGPath(rect: CGRect(x: 0, y: 0, width: 358, height: 700), transform: nil), nil)
        let lines = (CTFrameGetLines(frame) as? [CTLine]) ?? []
        let string = chapter.attributed.string as NSString
        let xs = lines.compactMap { line -> CGFloat? in
            let range = CTLineGetStringRange(line)
            let tab = string.range(of: "\t", range: NSRange(location: range.location, length: range.length))
            guard tab.location != NSNotFound else { return nil }
            return CTLineGetOffsetForStringIndex(line, tab.location + 1, nil)
        }
        #expect(xs.count == 3)
        #expect(Set(xs.map { Int($0.rounded()) }).count == 1, "вторая колонка съехала: \(xs)")
    }

    @Test("Широкая таблица — карточки «Заголовок: значение»")
    func cards() {
        let long = "очень длинное описание, которое никак не поместится в одну строку узкой колонки телефона"
        let chapter = Self.build(Self.table([["Имя", "Описание"], ["Аэростат", long], ["Башня", long]]))
        let text = chapter.attributed.string.replacingOccurrences(of: "\u{00AD}", with: "")
        #expect(!text.contains("\t"))
        #expect(text.contains("Аэростат\n"))
        #expect(text.contains("Описание: очень длинное"))
        #expect(!text.contains("Имя\n"), "строка заголовков не печатается отдельно — она в подписях")
    }

    @Test("XHTML: thead, th, tbody — заголовки и строки в порядке документа")
    func parsing() {
        let html = """
        <html><body><table><thead><tr><th>Год</th><th>Тираж</th></tr></thead>
        <tbody><tr><td>1913</td><td><em>3000</em></td></tr></tbody><tr><td>1924</td><td>12 000</td></tr></table></body></html>
        """
        let body = XMLReader.parse(html).firstDescendant(named: "body")!
        let node = XHTMLNodeBuilder.build(body, filePath: "t.xhtml")
        guard case .block(_, _, let children) = node, case .block(.table, _, let rows)? = children.first else {
            Issue.record("нет таблицы: \(node)")
            return
        }
        #expect(rows.count == 3)
        if case .block(.tableRow, _, let cells) = rows[0], case .block(.tableCell(let header), _, _) = cells[0] {
            #expect(header)
        }
        if case .block(.tableRow, _, let cells) = rows[1], case .block(.tableCell(let header), _, _) = cells[0] {
            #expect(!header)
        }
        #expect(node.plainText.contains("3000"))
    }

    @Test("Табуляция в коде не трогается: позиции задаются только строкам таблицы")
    func codeTabs() {
        let node = DocumentNode.block(.codeBlock, attrs: NodeAttributes(), children: [.text("a\tb")])
        let chapter = Self.build(.block(.section(id: nil), attrs: NodeAttributes(), children: [node]))
        let line = CTLineCreateWithAttributedString(chapter.attributed.attributedSubstring(from: NSRange(location: 0, length: 3)))
        let afterTab = CTLineGetOffsetForStringIndex(line, 2, nil)
        let letter = CTLineGetOffsetForStringIndex(line, 1, nil)
        // Системный шаг табуляции — 28 pt: «b» заметно правее «a».
        #expect(afterTab - letter > 10, "табуляция в коде схлопнулась: \(afterTab - letter)")
    }
}

@Suite("Фиксированная вёрстка")
struct FixedLayoutTests {
    @Test("viewport: ширина и высота в любом порядке и написании")
    func viewport() {
        #expect(FixedLayout.viewport("width=600, height=800") == CGSize(width: 600, height: 800))
        #expect(FixedLayout.viewport("height=1024;width=768px") == CGSize(width: 768, height: 1024))
        #expect(FixedLayout.viewport("width=device-width, initial-scale=1") == nil)
    }

    @Test("Книга-макет: признак, размер, развороты, путь страницы")
    func document() throws {
        let url = CorpusTests.directory.appendingPathComponent("epub-fixed-layout.epub")
        let book = try EPUBDocument(data: Data(contentsOf: url))
        #expect(book.layout == .fixed(pageSize: CGSize(width: 600, height: 800), spread: true))
        #expect(book.href(of: book.spine[1]) == "OEBPS/p2.xhtml")
        #expect(book.pageSize(of: book.spine[2]) == CGSize(width: 600, height: 800))
        #expect(book.file(at: "OEBPS/images/pic.png") != nil)

        let apple = try EPUBDocument(data: Data(contentsOf: CorpusTests.directory.appendingPathComponent("epub-fixed-apple.epub")))
        #expect(apple.layout.isFixed)
        let plain = try EPUBDocument(data: Data(contentsOf: CorpusTests.directory.appendingPathComponent("epub-basic.epub")))
        #expect(plain.layout == .reflowable)
    }
}

@Suite("Свойства EPUB 3")
struct EPUBPropertyTests {
    @Test("Серия из belongs-to-collection с номером через refines")
    func series() throws {
        let opf = """
        <package xmlns="http://www.idpf.org/2007/opf" version="3.0"><metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
        <dc:title>Мессия Дюны</dc:title><meta property="belongs-to-collection" id="c01">Дюна</meta>
        <meta refines="#c01" property="collection-type">series</meta><meta refines="#c01" property="group-position">2</meta>
        </metadata></package>
        """
        let metadata = XMLReader.parse(opf).firstDescendant(named: "metadata")
        let parsed = EPUBMetadata.parse(metadata, isDRMProtected: false)
        #expect(parsed.series == "Дюна")
        #expect(parsed.seriesIndex == 2)
    }
}
