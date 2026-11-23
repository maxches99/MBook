import CoreGraphics
import CoreText
import Foundation
import MBookDomain
import Testing
@testable import MBookFormatEPUB
@testable import MBookTypeset
import MBookXML

/// Оформление из CSS и разметки книги: инлайновый `style`, подчёркивание, индексы,
/// регистр, единицы и селекторы с предками.
@Suite("EPUB: оформление книги")
struct EPUBStyleTests {
    static func build(_ body: String, css: String = "") -> DocumentNode {
        let root = XMLReader.parse("<html><body>\(body)</body></html>")
        return XHTMLNodeBuilder.build(root.firstDescendant(named: "body")!, filePath: "OEBPS/c.xhtml", styles: StyleSheet(css: css))
    }

    /// Виды инлайнов, внутри которых стоит текст `text`.
    static func inlineKinds(around text: String, in node: DocumentNode) -> [InlineKind]? {
        switch node {
        case .text(let string): return string.contains(text) ? [] : nil
        case .inline(let kind, let children):
            for child in children { if let kinds = inlineKinds(around: text, in: child) { return [kind] + kinds } }
            return nil
        case .block(_, _, let children):
            for child in children { if let kinds = inlineKinds(around: text, in: child) { return kinds } }
            return nil
        default: return nil
        }
    }

    /// Стиль блока с `id`.
    static func style(of id: String, in node: DocumentNode) -> ComputedStyle? {
        guard case .block(_, let attrs, let children) = node else { return nil }
        if attrs.id == id { return attrs.style }
        return children.lazy.compactMap { style(of: id, in: $0) }.first
    }

    @Test("Инлайновый style у span: курсив, жирный, подчёркивание, зачёркивание, индексы, регистр")
    func inlineStyle() {
        let node = Self.build("""
        <p><span style="font-style: italic">курсив</span> <span style="font-weight: 700">жирный</span>
        <span style="text-decoration: underline">подчёркнутое</span> <span style="text-decoration: line-through">зачёркнутое</span>
        H<span style="vertical-align: sub">2</span>O, x<span style="vertical-align: super; font-size: 0.7em">n</span>
        <span style="text-transform: uppercase">громко</span></p>
        """)
        #expect(Self.inlineKinds(around: "курсив", in: node) == [.emphasis])
        #expect(Self.inlineKinds(around: "жирный", in: node) == [.strong])
        #expect(Self.inlineKinds(around: "подчёркнутое", in: node) == [.underline])
        #expect(Self.inlineKinds(around: "зачёркнутое", in: node) == [.strikethrough])
        #expect(Self.inlineKinds(around: "2", in: node) == [.subscriptText])
        #expect(Self.inlineKinds(around: "n", in: node) == [.superscriptText])
        #expect(node.plainText.contains("ГРОМКО"))
    }

    @Test("Теги u и ins, классы с text-decoration и vertical-align")
    func decorationTags() {
        let node = Self.build("""
        <p><u>тег-u</u> <ins>вставка</ins> <span class="und">класс</span> сноска<span class="sup">1</span></p>
        <p class="whole" id="w">весь абзац</p>
        """, css: ".und { text-decoration: underline } .sup { vertical-align: super } .whole { text-decoration: underline }")
        #expect(Self.inlineKinds(around: "тег-u", in: node) == [.underline])
        #expect(Self.inlineKinds(around: "вставка", in: node) == [.underline])
        #expect(Self.inlineKinds(around: "класс", in: node) == [.underline])
        #expect(Self.inlineKinds(around: "1", in: node) == [.superscriptText])
        #expect(Self.style(of: "w", in: node)?.underline == true)
    }

    @Test("Регистр: у блока и наследуется, capitalize, длина текста не меняется")
    func textTransform() {
        let node = Self.build("""
        <h2 class="up" id="h">глава <em>первая</em></h2><p class="cap">война и мир — кто-то ещё</p>
        """, css: ".up { text-transform: uppercase } .cap { text-transform: capitalize }")
        #expect(node.plainText.contains("ГЛАВА ПЕРВАЯ"))
        #expect(node.plainText.contains("Война И Мир — Кто-То Ещё"))
        var start = true
        #expect(TextTransform.uppercase.apply("straße", atWordStart: &start) == "STRAßE")
    }

    @Test("Единицы и !important: rem, pt, important не ломает значение")
    func units() {
        let node = Self.build("""
        <p id="rem" class="rem">а</p><p id="pt" class="pt">б</p><p id="imp" class="imp">в</p>
        <p id="inline" style="text-align: right !important; margin-left: 1.5rem">г</p>
        """, css: ".rem { margin-left: 2rem } .pt { text-indent: 24pt; margin-left: 12pt } .imp { text-align: center !important }")
        #expect(Self.style(of: "rem", in: node)?.marginLeading == 2)
        #expect(Self.style(of: "pt", in: node)?.firstLineIndent == 2)
        #expect(Self.style(of: "pt", in: node)?.marginLeading == 1)
        #expect(Self.style(of: "imp", in: node)?.alignment == .center)
        #expect(Self.style(of: "inline", in: node)?.alignment == .trailing)
        #expect(Self.style(of: "inline", in: node)?.marginLeading == 1.5)
    }

    @Test("Селекторы: потомок, ребёнок, id, атрибут, :not; соседи не применяются; специфичность")
    func selectors() {
        let css = """
        div.poem p { text-align: center }
        blockquote > p { text-align: right }
        #special { font-style: italic }
        p[lang="en"] { font-weight: bold }
        p:not(.plain) { text-indent: 3em }
        h1 + p { text-transform: uppercase }
        p:first-child { text-decoration: underline }
        p::before, .ok { font-weight: bold }
        .cls { text-align: left } #win { text-align: center }
        .toc a { display: none }
        """
        let node = Self.build("""
        <div class="poem"><div><p id="deep">стих</p></div></div>
        <blockquote><div><p id="grand">внук</p></div><p id="child">ребёнок</p></blockquote>
        <p id="special" class="plain">особый</p><p id="en" lang="en" class="plain">english</p>
        <h1>Заголовок</h1><p id="after">после заголовка</p>
        <p id="ok" class="ok plain">ок</p><p id="win" class="cls plain">победа id</p>
        <div class="toc"><p class="plain">Оглавление: <a href="#x">скрытая ссылка</a></p></div>
        """, css: css)
        #expect(Self.style(of: "deep", in: node)?.alignment == .center)
        #expect(Self.style(of: "grand", in: node)?.alignment != .trailing)
        #expect(Self.style(of: "child", in: node)?.alignment == .trailing)
        #expect(Self.style(of: "special", in: node)?.italic == true)
        #expect(Self.style(of: "special", in: node)?.firstLineIndent != 3)
        #expect(Self.style(of: "en", in: node)?.weight == .bold)
        #expect(Self.style(of: "after", in: node)?.firstLineIndent == 3)
        #expect(!node.plainText.contains("ПОСЛЕ"))
        #expect(Self.style(of: "after", in: node)?.underline == false)
        #expect(Self.style(of: "ok", in: node)?.weight == .bold)
        #expect(Self.style(of: "win", in: node)?.alignment == .center)
        #expect(!node.plainText.contains("скрытая ссылка"))
    }

    @Test("Сноска из файла примечаний получает стили по своим предкам")
    func footnoteAncestors() {
        let document = XMLReader.parse("""
        <html><body><section class="notes"><aside id="n1"><p>Текст сноски</p></aside></section></body></html>
        """)
        let node = XHTMLNodeBuilder.footnote(in: document, id: "n1", filePath: "OEBPS/n.xhtml",
                                             styles: StyleSheet(css: ".notes p { font-style: italic }"))
        guard case .block(_, _, let children)? = node, case .block(_, let attrs, _)? = children.first else {
            Issue.record("сноска не разобралась")
            return
        }
        #expect(attrs.style.italic)
    }

    @Test("Вёрстка: подчёркивание и зачёркивание — атрибутом для отрисовки")
    func typesetDecoration() {
        let node = DocumentNode.block(.paragraph, attrs: NodeAttributes(), children: [
            .text("обычный "), .inline(.underline, children: [.text("линия")]), .text(" и "),
            .inline(.strikethrough, children: [.text("черта")]),
        ])
        // Без переносов: мягкие дефисы внутри слов мешают найти их в строке.
        var settings = ReaderSettings()
        settings.hyphenation = false
        let chapter = AttributedBuilder(settings: settings).build(.init(
            node: node, spineIndex: 0, columnWidth: 300, columnHeight: 500
        ))
        let string = chapter.attributed.string as NSString
        func decoration(of word: String) -> Int? {
            let range = string.range(of: word)
            guard range.location != NSNotFound else {
                Issue.record("«\(word)» нет в строке главы")
                return -1
            }
            return chapter.attributed.attribute(decorationAttributeName, at: range.location, effectiveRange: nil) as? Int
        }
        #expect(decoration(of: "линия") == TextDecoration.underline.rawValue)
        #expect(decoration(of: "черта") == TextDecoration.strikethrough.rawValue)
        #expect(decoration(of: "обычный") == nil)
    }

    @Test("Кегль фрагмента: span с font-size — инлайн с кеглем; у индексов и буквицы — нет")
    func inlineFontSize() {
        let node = Self.build("""
        <p>обычный <span style="font-size: 0.8em">мелкий</span> <span class="big">крупный</span>
        x<span style="vertical-align: super; font-size: 0.7em">2</span> <span style="font-size: 1em">равный</span>
        сноска<sup class="tiny">3</sup></p>
        """, css: ".big { font-size: 1.5em } .tiny { font-size: 0.6em }")
        #expect(Self.inlineKinds(around: "мелкий", in: node) == [.fontScale(0.8)])
        #expect(Self.inlineKinds(around: "крупный", in: node) == [.fontScale(1.5)])
        #expect(Self.inlineKinds(around: "2", in: node) == [.superscriptText])
        #expect(Self.inlineKinds(around: "равный", in: node) == [])
        #expect(Self.inlineKinds(around: "3", in: node) == [.superscriptText])
    }

    @Test("Вёрстка: кегль фрагмента — с оформлением книги, без него — размер читателя")
    func typesetFontScale() {
        let node = DocumentNode.block(.paragraph, attrs: NodeAttributes(), children: [
            .text("обычный "), .inline(.fontScale(0.8), children: [.text("мелкий")]),
        ])
        func sizes(respect: Bool) -> (plain: CGFloat, small: CGFloat)? {
            var settings = ReaderSettings()
            settings.hyphenation = false
            settings.respectBookStyles = respect
            let chapter = AttributedBuilder(settings: settings).build(.init(node: node, spineIndex: 0, columnWidth: 300, columnHeight: 500))
            let string = chapter.attributed.string as NSString
            func size(_ word: String) -> CGFloat? {
                let range = string.range(of: word)
                guard range.location != NSNotFound,
                      let font = chapter.attributed.attribute(.font, at: range.location, effectiveRange: nil) else { return nil }
                return CTFontGetSize(font as! CTFont)
            }
            guard let plain = size("обычный"), let small = size("мелкий") else { return nil }
            return (plain, small)
        }
        let styled = sizes(respect: true)
        #expect(styled.map { abs($0.small / $0.plain - 0.8) < 0.01 } == true)
        let plain = sizes(respect: false)
        #expect(plain.map { $0.small == $0.plain } == true)
    }
}
