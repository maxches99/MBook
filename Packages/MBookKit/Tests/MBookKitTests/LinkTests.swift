import CoreGraphics
import CoreText
import Foundation
import MBookDomain
import MBookXML
import Testing
@testable import MBookFormatEPUB
@testable import MBookFormatFB2
@testable import MBookTypeset

@Suite("Внутренние ссылки")
struct LinkTests {
    static func links(_ node: DocumentNode) -> [LinkTarget] {
        switch node {
        case .inline(.link(let target), let children): return [target] + children.flatMap(links)
        case .block(_, _, let children), .inline(_, let children): return children.flatMap(links)
        default: return []
        }
    }

    @Test("Цели ссылок EPUB: якорь в своём файле, в чужом и файл целиком")
    func epubTargets() {
        let root = XMLReader.parse("""
        <html><body><p>
        <a href="#top">наверх</a>, <a href="ch2.xhtml#sec">раздел</a>, <a href="../Text/ch3.xhtml">глава</a>,
        <a href="https://example.com/x">сайт</a>
        </p></body></html>
        """)
        let node = XHTMLNodeBuilder.build(root.firstDescendant(named: "body")!, filePath: "OEBPS/ch1.xhtml")
        #expect(Self.links(node) == [
            .internalAnchor("OEBPS/ch1.xhtml#top"),
            .internalAnchor("OEBPS/ch2.xhtml#sec"),
            .internalAnchor("Text/ch3.xhtml"),
            .external(URL(string: "https://example.com/x")!),
        ])
    }

    @Test("Якорь на инлайне попадает в карту якорей главы в нужное место")
    func inlineAnchor() {
        let root = XMLReader.parse("<html><body><p>Начало абзаца, <a id=\"here\"></a>цель ссылки.</p></body></html>")
        let node = XHTMLNodeBuilder.build(root.firstDescendant(named: "body")!, filePath: "ch.xhtml")
        var settings = ReaderSettings()
        settings.hyphenation = false
        let chapter = AttributedBuilder(settings: settings).build(.init(
            node: node, spineIndex: 0, columnWidth: 320, columnHeight: 500
        ))
        let offset = try! #require(chapter.anchors["here"])
        #expect((chapter.attributed.string as NSString).substring(from: offset).hasPrefix("цель ссылки"))
    }

    @Test("EPUB: ссылка разрешается в главу и якорь, файл вне spine — нет")
    func epubResolve() throws {
        let document = try EPUBDocument(data: try EPUBTests.makeEPUB())
        #expect(document.resolveLink("OEBPS/text/ch2.xhtml#mark") == LinkLocation(spineIndex: 1, anchor: "mark"))
        #expect(document.resolveLink("OEBPS/ch1.xhtml") == LinkLocation(spineIndex: 0, anchor: nil))
        #expect(document.resolveLink("OEBPS/nav.xhtml") == nil)
    }

    @Test("FB2: id ищется по всей книге, ссылка на секцию — её начало")
    func fb2Resolve() throws {
        let fb2 = """
        <?xml version="1.0" encoding="utf-8"?>
        <FictionBook xmlns:l="http://www.w3.org/1999/xlink">
        <description><title-info><book-title>Ссылки</book-title></title-info></description>
        <body>
        <section id="s1"><p>См. <a l:href="#appendix-3">приложение</a>.</p></section>
        <section id="s2"><p>Текст.</p><section><p id="appendix-3">Третье приложение.</p></section></section>
        </body></FictionBook>
        """
        let document = try FB2Document(data: Data(fb2.utf8))
        #expect(document.resolveLink("appendix-3") == LinkLocation(spineIndex: 1, anchor: "appendix-3"))
        #expect(document.resolveLink("#s2") == LinkLocation(spineIndex: 1, anchor: nil))
        #expect(document.resolveLink("нет-такого") == nil)
    }

    @Test("Попадание по ссылке, в том числе на второй строке переноса")
    func linkHitTesting() throws {
        let node = DocumentNode.block(.section(id: nil), attrs: NodeAttributes(), children: [
            .block(.paragraph, attrs: NodeAttributes(), children: [
                .text("Перед ссылкой немного текста, "),
                .inline(.link(target: .internalAnchor("ch2.xhtml#x")),
                        children: [.text("длинная ссылка, которая наверняка перенесётся на следующую строку")]),
                .text(" и хвост."),
            ]),
        ])
        var settings = ReaderSettings()
        settings.hyphenation = false
        let chapter = AttributedBuilder(settings: settings).build(.init(
            node: node, spineIndex: 0, columnWidth: 300, columnHeight: 500
        ))
        let page = Paginator().paginate(chapter, columnSize: CGSize(width: 300, height: 500))[0]
        let layout = PageLayout(page: page, chapter: chapter, columnSize: CGSize(width: 300, height: 500))
        let mark = try #require(layout.links(in: chapter).first)
        #expect(mark.target == .internalAnchor("ch2.xhtml#x"))
        #expect(mark.rects.count >= 2)
        let second = mark.rects[1]
        #expect(layout.link(at: CGPoint(x: second.midX, y: second.midY), in: chapter)?.target == mark.target)
        #expect(layout.link(at: CGPoint(x: 1, y: 1), in: chapter) == nil)
    }
}

@Suite("Списки")
struct ListTests {
    @Test("Пункт списка: висячий маркер и выключка влево, даже если в <li> абзац с красной строкой")
    func hangingMarker() {
        var paragraph = ComputedStyle()
        paragraph.firstLineIndent = 1.2
        let node = DocumentNode.block(.list(ordered: false), attrs: NodeAttributes(), children: [
            .block(.listItem, attrs: NodeAttributes(), children: [
                .block(.paragraph, attrs: NodeAttributes(style: paragraph), children: [.text("Пункт списка")]),
            ]),
        ])
        var settings = ReaderSettings()
        settings.hyphenation = false
        let chapter = AttributedBuilder(settings: settings).build(.init(
            node: node, spineIndex: 0, columnWidth: 300, columnHeight: 500
        ))
        #expect(chapter.attributed.string.hasPrefix("• Пункт списка"))
        let style = chapter.attributed.attribute(
            NSAttributedString.Key(kCTParagraphStyleAttributeName as String), at: 0, effectiveRange: nil
        ) as! CTParagraphStyle
        var first: CGFloat = 0, head: CGFloat = 0
        var alignment = CTTextAlignment.natural
        CTParagraphStyleGetValueForSpecifier(style, .firstLineHeadIndent, MemoryLayout<CGFloat>.size, &first)
        CTParagraphStyleGetValueForSpecifier(style, .headIndent, MemoryLayout<CGFloat>.size, &head)
        CTParagraphStyleGetValueForSpecifier(style, .alignment, MemoryLayout<CTTextAlignment>.size, &alignment)
        #expect(first < head)
        #expect(alignment == .left)
    }
}
