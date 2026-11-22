import Foundation
import MBookDomain
@testable import MBookFormatEPUB
import MBookXML
import Testing

@Suite("CSS книги")
struct StyleSheetTests {
    static let css = """
    @charset "utf-8";
    /* комментарий { не правило } */
    p { text-indent: 1.5em; text-align: justify }
    .p1 { text-indent: 0; margin: 0 0 0.5em 0 }
    .epigraph { font-style: italic; margin: 1em 1em 2em 30% }
    div.title4 { font-size: 1.4em; font-weight: bold; text-align: center; page-break-after: avoid }
    .italic, .calibre3 { font-style: italic }
    .hidden { display: none }
    @media amzn-kf8 { .p1 { text-indent: 5em } }
    body > p, a:hover, #id, p .nested { font-weight: bold }
    """

    static func element(_ html: String) -> MarkupElement {
        XMLReader.parse(html).elements[0]
    }

    @Test("Простые селекторы, специфичность и сокращённый margin")
    func resolve() {
        let sheet = StyleSheet(css: Self.css)
        let paragraph = sheet.resolve(Self.element("<p class=\"p1\">x</p>")).style
        // .p1 специфичнее p: отступ первой строки обнулён, выключка от p осталась.
        #expect(paragraph?.firstLineIndent == 0)
        #expect(paragraph?.alignment == .justified)
        #expect(paragraph?.spaceAfter == 0.5)

        let epigraph = sheet.resolve(Self.element("<div class=\"epigraph\">x</div>")).style
        #expect(epigraph?.italic == true)
        #expect(epigraph?.marginLeading == 6)  // 30% ширины колонки, но не больше 6 em

        let title = sheet.resolve(Self.element("<div class=\"title4\">x</div>")).style
        #expect(title?.weight == .bold)
        #expect(title?.fontScale == 1.4)
        #expect(title?.keepWithNext == true)
        // Тот же класс на другом теге не подходит к `div.title4`.
        #expect(sheet.resolve(Self.element("<p class=\"title4\">x</p>")).style?.weight != .bold)
    }

    @Test("@media, комментарии и псевдоклассы пропускаются; селекторы с предками — только с предками")
    func skipped() {
        let sheet = StyleSheet(css: Self.css)
        #expect(sheet.resolve(Self.element("<p class=\"p1\">x</p>")).style?.firstLineIndent == 0)
        #expect(sheet.resolve(Self.element("<a>x</a>")).style == nil)
        #expect(sheet.resolve(Self.element("<p>x</p>")).style?.weight != .bold)
        #expect(sheet.resolve(Self.element("<p>x</p>"), ancestors: [Self.element("<body/>")]).style?.weight == .bold)
        #expect(sheet.resolve(Self.element("<span id=\"id\">x</span>")).style?.weight == .bold)
    }

    @Test("Классы в разметке: курсив у span, скрытое не попадает в текст, эпиграф наследуется")
    func builder() {
        let html = """
        <html><body>
        <div class="epigraph"><p class="p1">Эпиграф</p></div>
        <p>Обычный <span class="calibre3">курсив</span> текст.</p>
        <p class="hidden" id="secret">Не показывать</p>
        </body></html>
        """
        let body = XMLReader.parse(html).firstDescendant(named: "body")!
        let node = XHTMLNodeBuilder.build(body, filePath: "OEBPS/ch.xhtml", styles: StyleSheet(css: Self.css))
        let text = node.plainText
        #expect(!text.contains("Не показывать"))

        func find(_ node: DocumentNode, _ predicate: (DocumentNode) -> Bool) -> Bool {
            if predicate(node) { return true }
            switch node {
            case .block(_, _, let children), .inline(_, let children): return children.contains { find($0, predicate) }
            default: return false
            }
        }
        #expect(find(node) { if case .inline(.emphasis, let children) = $0 { children.contains { $0.plainText == "курсив" } } else { false } })
        #expect(find(node) { if case .block(.section, let attrs, _) = $0 { attrs.style.italic } else { false } })
        // Скрытый абзац оставляет якорь — на него может вести оглавление.
        #expect(find(node) { if case .inline(.anchor(let id), _) = $0 { id == "secret" } else { false } })
    }
}
