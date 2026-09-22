import CoreGraphics
import CoreText
import Foundation
import MBookDomain
import MBookXML
import Testing
@testable import MBookFormatEPUB
@testable import MBookFormatFB2
@testable import MBookTypeset

@Suite("Сноски")
struct FootnoteTests {
    static func body(_ html: String, file: String = "OEBPS/ch1.xhtml") -> DocumentNode {
        let root = XMLReader.parse("<html><body>\(html)</body></html>")
        return XHTMLNodeBuilder.build(root.firstDescendant(named: "body")!, filePath: file)
    }

    static func footnoteIDs(_ node: DocumentNode) -> [String] {
        switch node {
        case .inline(.footnote(let id), let children): return [id] + children.flatMap(footnoteIDs)
        case .block(_, _, let children), .inline(_, let children): return children.flatMap(footnoteIDs)
        default: return []
        }
    }

    @Test("EPUB 3: noteref становится сноской, aside не печатается в потоке")
    func epub3Noteref() {
        let node = Self.body("""
        <p>«Toujours Amies»<sup><a href="#n_1" epub:type="noteref">[1]</a></sup>. Дальше текст.</p>
        <div><aside id="n_1" epub:type="footnote">фр. Подруги Навсегда.</aside></div>
        """)
        #expect(Self.footnoteIDs(node) == ["OEBPS/ch1.xhtml#n_1"])
        #expect(!node.plainText.contains("Подруги Навсегда"))
    }

    @Test("Короткий маркер со ссылкой в файл сносок — сноска, обычная ссылка — нет")
    func markerHeuristic() {
        let node = Self.body("""
        <p>Текст<a href="notes.xhtml#n3">[3]</a> и <a href="ch2.xhtml#top">переход ко второй главе</a>.</p>
        """)
        #expect(Self.footnoteIDs(node) == ["OEBPS/notes.xhtml#n3"])
    }

    @Test("Текст сноски: из aside и из абзаца с пустым якорем")
    func footnoteBodies() {
        let document = XMLReader.parse("""
        <html><body>
        <aside id="a1" epub:type="footnote"><p>Первая сноска.</p></aside>
        <div class="notes"><p><a id="n2"></a>2. Вторая <i>сноска</i>.</p></div>
        </body></html>
        """)
        let first = XHTMLNodeBuilder.footnote(in: document, id: "a1", filePath: "OEBPS/notes.xhtml")
        let second = XHTMLNodeBuilder.footnote(in: document, id: "n2", filePath: "OEBPS/notes.xhtml")
        #expect(first?.plainText.contains("Первая сноска.") == true)
        #expect(second?.plainText.contains("2. Вторая сноска.") == true)
        #expect(XHTMLNodeBuilder.footnote(in: document, id: "нет", filePath: "x") == nil)
    }

    @Test("FB2: сноска отдаётся через протокол документа")
    func fb2Footnote() async throws {
        let document = try FB2Document(data: Data(FB2Tests.sample().utf8))
        let chapter = try await document.content(of: document.spine[0])
        #expect(Self.footnoteIDs(chapter) == ["n1"])
        let note = await document.footnote("n1")
        #expect(note?.plainText.contains("Это сноска") == true)
    }

    static func typeset() -> (TypesetChapter, PageLayout) {
        let node = DocumentNode.block(.section(id: nil), attrs: NodeAttributes(), children: [
            .block(.paragraph, attrs: NodeAttributes(), children: [
                .text("Короткий абзац со сноской"),
                .inline(.footnote(id: "n1"), children: [.text("[1]")]),
                .text(" и продолжением текста."),
            ]),
        ])
        var settings = ReaderSettings()
        settings.hyphenation = false
        let chapter = AttributedBuilder(settings: settings).build(.init(
            node: node, spineIndex: 0, columnWidth: 320, columnHeight: 500
        ))
        let page = Paginator().paginate(chapter, columnSize: CGSize(width: 320, height: 500))[0]
        return (chapter, PageLayout(page: page, chapter: chapter, columnSize: CGSize(width: 320, height: 500)))
    }

    @Test("Маркер сноски помечен, уменьшен и поднят над строкой")
    func markerAttributes() {
        let (chapter, _) = Self.typeset()
        let index = (chapter.attributed.string as NSString).range(of: "[1]").location
        let attributes = chapter.attributed.attributes(at: index, effectiveRange: nil)
        #expect(attributes[footnoteAttributeName] as? String == "n1")
        let offset = attributes[NSAttributedString.Key(kCTBaselineOffsetAttributeName as String)] as? Double
        #expect((offset ?? 0) > 0)
        let font = attributes[NSAttributedString.Key(kCTFontAttributeName as String)] as! CTFont
        #expect(CTFontGetSize(font) < ReaderSettings().fontSize)
    }

    @Test("Попадание пальцем: по маркеру и рядом — да, далеко — нет")
    func hitTesting() throws {
        let (chapter, layout) = Self.typeset()
        let marks = layout.footnotes(in: chapter)
        let mark = try #require(marks.first)
        #expect(marks.count == 1)
        #expect(mark.label == "1")
        #expect(layout.footnote(at: CGPoint(x: mark.rect.midX, y: mark.rect.midY), in: chapter)?.id == "n1")
        #expect(layout.footnote(at: CGPoint(x: mark.rect.maxX + 10, y: mark.rect.midY), in: chapter)?.id == "n1")
        #expect(layout.footnote(at: CGPoint(x: mark.rect.midX, y: mark.rect.midY - 200), in: chapter) == nil)
    }
}
