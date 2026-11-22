import CoreGraphics
import CoreText
import Foundation
import MBookDomain
@testable import MBookFormatEPUB
import MBookXML
@testable import MBookTypeset
import Testing

/// Формулы MathML (ADR-073): разбор, линейная запись, метрики вёрстки, место в строке
/// главы, отрисовка цветом темы и живучесть на мусоре.
@Suite("Формулы MathML")
struct MathTests {
    static func parse(_ body: String) -> DocumentNode {
        let root = XMLReader.parse("<html><body>\(body)</body></html>")
        return XHTMLNodeBuilder.build(root.firstDescendant(named: "body")!, filePath: "ch.xhtml")
    }

    static func formulas(in node: DocumentNode) -> [MathFormula] {
        switch node {
        case .math(let formula): [formula]
        case .block(_, _, let children), .inline(_, let children): children.flatMap(formulas)
        case .text, .image, .rule: []
        }
    }

    static func formula(_ markup: String, display: Bool = false) -> MathFormula {
        let attribute = display ? " display=\"block\"" : ""
        let node = parse("<p><math\(attribute)>\(markup)</math></p>")
        return formulas(in: node).first!
    }

    static func box(_ markup: String, display: Bool = false, size: CGFloat = 19) -> MathBox {
        MathLayout(fonts: FontProvider(), size: size).layout(formula(markup, display: display))
    }

    static func chapter(_ body: String, width: Double = 358, height: Double = 700, textOnly: Bool = false,
                        settings: ReaderSettings = ReaderSettings()) -> TypesetChapter {
        AttributedBuilder(settings: settings).build(.init(
            node: parse(body), spineIndex: 0, columnWidth: width, columnHeight: height,
            bookLanguage: "ru", textOnly: textOnly
        ))
    }

    // MARK: - Разбор

    @Test("Разбор: формула в строке, выключная с префиксом m:, TeX из аннотации и alttext")
    func parsing() {
        let node = Self.parse("""
        <p>Пусть <math><mi>x</mi><mo>+</mo><msup><mi>y</mi><mn>2</mn></msup></math> — сумма.</p>
        <m:math xmlns:m="http://www.w3.org/1998/Math/MathML" display="block"><m:semantics>
          <m:mfrac><m:mi>a</m:mi><m:mi>b</m:mi></m:mfrac>
          <m:annotation encoding="application/x-tex">\\frac{a}{b}</m:annotation>
        </m:semantics></m:math>
        <p><math alttext="a_i"><msub><mi>a</mi><mi>i</mi></msub></math></p>
        """)
        let found = Self.formulas(in: node)
        #expect(found.count == 3)
        #expect(found[0].display == false)
        #expect(found[0].source == nil)
        #expect(found[0].root.children.map(\.name) == ["mi", "mo", "msup"])
        #expect(found[0].text == "x+y^2")

        #expect(found[1].display == true)
        #expect(found[1].source == "\\frac{a}{b}")
        #expect(found[1].text == "\\frac{a}{b}")
        // Аннотация в дерево не попадает, semantics сводится к презентационной разметке.
        #expect(found[1].root.children.map(\.name) == ["mfrac"])
        #expect(found[1].root.children[0].children.map(\.text) == ["a", "b"])

        #expect(found[2].text == "a_i")
    }

    @Test("Выключная формула — отдельный абзац, текст до и после не слипается")
    func displayIsParagraph() {
        let chapter = Self.chapter("<p>До <math display=\"block\"><mi>x</mi><mo>=</mo><mn>1</mn></math> после.</p>")
        #expect(chapter.plainString == "До \nx = 1\nпосле.\n")
        #expect(chapter.formulaRanges.count == 1)
        let placement = chapter.formula(at: chapter.formulaRanges[0].location)
        #expect(placement?.display == true)
        let style = chapter.attributed.attribute(
            NSAttributedString.Key(kCTParagraphStyleAttributeName as String), at: chapter.formulaRanges[0].location, effectiveRange: nil
        )
        var alignment = CTTextAlignment.natural
        CTParagraphStyleGetValueForSpecifier(style as! CTParagraphStyle, .alignment, MemoryLayout<CTTextAlignment>.size, &alignment)
        #expect(alignment == .center)
    }

    @Test("Линейная запись без TeX: дроби, корни, скобки, таблица")
    func linearText() {
        #expect(Self.formula("<mfrac><mrow><mi>a</mi><mo>+</mo><mi>b</mi></mrow><mn>2</mn></mfrac>").text == "(a+b)/2")
        #expect(Self.formula("<msqrt><mi>x</mi><mo>+</mo><mn>1</mn></msqrt>").text == "√(x+1)")
        #expect(Self.formula("<mroot><mi>x</mi><mn>3</mn></mroot>").text == "∛x")
        #expect(Self.formula("<mi>a</mi><mo>=</mo><mi>b</mi>").text == "a = b")
        #expect(Self.formula("<munderover><mo>∑</mo><mrow><mi>i</mi><mo>=</mo><mn>1</mn></mrow><mi>n</mi></munderover>").text == "∑_(i = 1)^n")
        #expect(Self.formula("<mfenced><mi>x</mi><mi>y</mi></mfenced>").text == "(x, y)")
        #expect(Self.formula("<mtable><mtr><mtd><mn>1</mn></mtd><mtd><mn>0</mn></mtd></mtr><mtr><mtd><mn>0</mn></mtd><mtd><mn>1</mn></mtd></mtr></mtable>").text
            == "[1, 0; 0, 1]")
    }

    // MARK: - Метрики

    @Test("Дробь выше и ниже строки, в выключной формуле — крупнее")
    func fractionMetrics() {
        let letter = Self.box("<mi>x</mi>")
        let inline = Self.box("<mfrac><mi>a</mi><mi>b</mi></mfrac>")
        let display = Self.box("<mfrac><mi>a</mi><mi>b</mi></mfrac>", display: true)
        #expect(inline.ascent > letter.ascent * 1.2)
        #expect(inline.descent > letter.descent + 19 * 0.2)
        #expect(display.ascent > inline.ascent)
        #expect(display.descent > inline.descent)
        // Черта дроби есть; у биномиального коэффициента (linethickness=0) — нет.
        let rules = Self.box("<mfrac><mi>a</mi><mi>b</mi></mfrac>").items.filter { if case .rule = $0 { true } else { false } }
        let binomial = Self.box("<mfrac linethickness=\"0\"><mi>n</mi><mi>k</mi></mfrac>").items.filter { if case .rule = $0 { true } else { false } }
        #expect(rules.count == 1)
        #expect(binomial.isEmpty)
    }

    @Test("Индексы: верхний поднят, нижний опущен, оба вместе не сталкиваются")
    func scriptMetrics() {
        let base = Self.box("<mi>x</mi>")
        let sup = Self.box("<msup><mi>x</mi><mn>2</mn></msup>")
        let sub = Self.box("<msub><mi>x</mi><mi>i</mi></msub>")
        let both = Self.box("<msubsup><mi>x</mi><mi>i</mi><mn>2</mn></msubsup>")
        #expect(sup.ascent > base.ascent + 19 * 0.2)
        #expect(sup.width > base.width)
        #expect(sub.descent > base.descent + 19 * 0.1)
        #expect(sub.ascent < sup.ascent)
        #expect(both.ascent >= sup.ascent - 0.01)
        #expect(both.descent >= sub.descent - 0.01)
    }

    @Test("Пределы суммы: в выключной формуле над и под знаком, в строке — индексами справа")
    func limits() {
        let markup = "<munderover><mo>∑</mo><mrow><mi>i</mi><mo>=</mo><mn>1</mn></mrow><mi>n</mi></munderover>"
        let display = Self.box(markup, display: true)
        let inline = Self.box(markup)
        #expect(display.ascent > inline.ascent)
        #expect(display.descent > inline.descent)
        // В строке пределы справа — формула шире, чем знак суммы с подписью под ним.
        let sum = Self.box("<mo>∑</mo>")
        #expect(inline.width > sum.width)
    }

    @Test("Растягиваемые скобки — по высоте содержимого, корень — над подкоренным")
    func stretchyAndRadical() {
        let plain = Self.box("<mo>(</mo><mi>x</mi><mo>)</mo>")
        let tall = Self.box("<mo>(</mo><mfrac><mfrac><mi>a</mi><mi>b</mi></mfrac><mi>c</mi></mfrac><mo>)</mo>", display: true)
        let content = Self.box("<mfrac><mfrac><mi>a</mi><mi>b</mi></mfrac><mi>c</mi></mfrac>", display: true)
        #expect(plain.ascent < tall.ascent)
        #expect(tall.ascent >= content.ascent - 0.5)
        #expect(tall.descent >= content.descent - 0.5)
        let strokes = tall.items.filter { if case .stroke = $0 { true } else { false } }
        #expect(strokes.count == 2)

        let radicand = Self.box("<mi>x</mi>")
        let root = Self.box("<msqrt><mi>x</mi></msqrt>")
        #expect(root.ascent > radicand.ascent)
        #expect(root.width > radicand.width)
    }

    @Test("Матрица в скобках: две строки — выше одной, середина на оси")
    func matrix() {
        let one = Self.box("<mtable><mtr><mtd><mn>1</mn></mtd></mtr></mtable>", display: true)
        let two = Self.box("<mfenced open=\"[\" close=\"]\"><mtable><mtr><mtd><mn>1</mn></mtd><mtd><mn>0</mn></mtd></mtr><mtr><mtd><mn>0</mn></mtd><mtd><mn>1</mn></mtd></mtr></mtable></mfenced>", display: true)
        #expect(two.ascent + two.descent > (one.ascent + one.descent) * 1.6)
        #expect(two.width > one.width * 2)
    }

    @Test("Математические алфавиты: курсив, ажурные, буквоподобные символы")
    func alphabets() {
        #expect(MathAlphabet.map("x", variant: "italic") == "\u{1D465}")
        #expect(MathAlphabet.map("h", variant: "italic") == "\u{210E}")
        #expect(MathAlphabet.map("R", variant: "double-struck") == "ℝ")
        #expect(MathAlphabet.map("α", variant: "bold") == "\u{1D6C2}")
        #expect(MathAlphabet.map("ж", variant: "italic") == "ж")
    }

    // MARK: - Строка главы

    @Test("Текст формулы — в тексте главы: поиск, копирование и смещения как у обычного текста")
    func plainTextAndOffsets() {
        let chapter = Self.chapter("<p>Сумма <math><semantics><mfrac><mi>a</mi><mi>b</mi></mfrac>"
            + "<annotation encoding=\"application/x-tex\">\\frac{a}{b}</annotation></semantics></math> и конец.</p>")
        #expect(chapter.plainString == "Сумма \\frac{a}{b} и конец.\n")
        #expect(!chapter.plainString.contains("\u{FFFC}"))
        #expect(!chapter.plainString.contains("\u{2060}"))
        // Текстовая сборка (поиск, библиотечный индекс) даёт ту же строку в единицах читателя.
        var plain = ReaderSettings()
        plain.hyphenation = false
        let textOnly = Self.chapter("<p>Сумма <math><semantics><mfrac><mi>a</mi><mi>b</mi></mfrac>"
            + "<annotation encoding=\"application/x-tex\">\\frac{a}{b}</annotation></semantics></math> и конец.</p>",
            textOnly: true, settings: plain)
        #expect(textOnly.attributed.string == chapter.plainString)

        // Найденное в тексте формулы ведёт в формулу; смещения туда и обратно сходятся.
        let found = (chapter.plainString as NSString).range(of: "frac")
        let index = chapter.index(forPlainOffset: found.location)
        #expect(chapter.formulaRange(containing: index) != nil)
        #expect(chapter.plainOffset(for: index) == found.location)
        #expect(chapter.formulaPlainRanges == [NSRange(location: 6, length: "\\frac{a}{b}".utf16.count)])
    }

    @Test("Формула не разрывается переносом строки и стоит на базовой линии строки")
    func atomicAndBaseline() {
        let words = Array(repeating: "слово", count: 12).joined(separator: " ")
        let chapter = Self.chapter("<p>\(words) <math><mfrac><mi>a</mi><mi>b</mi></mfrac><mo>+</mo><msup><mi>x</mi><mn>2</mn></msup></math> \(words)</p>",
                                   width: 200)
        let range = try! #require(chapter.formulaRanges.first)
        let framesetter = CTFramesetterCreateWithAttributedString(chapter.attributed)
        let frame = CTFramesetterCreateFrame(framesetter, CFRange(), CGPath(rect: CGRect(x: 0, y: 0, width: 200, height: 2000), transform: nil), nil)
        let lines = (CTFrameGetLines(frame) as? [CTLine]) ?? []
        let holders = lines.filter { NSIntersectionRange(range, NSRange(location: CTLineGetStringRange($0).location, length: CTLineGetStringRange($0).length)).length > 0 }
        #expect(holders.count == 1)
        let line = try! #require(holders.first)
        let lineRange = CTLineGetStringRange(line)
        #expect(lineRange.location <= range.location && lineRange.location + lineRange.length >= NSMaxRange(range))
        // Дробь выше строки: строка с ней выше обычной строки текста.
        var ascent: CGFloat = 0
        CTLineGetTypographicBounds(line, &ascent, nil, nil)
        var plainAscent: CGFloat = 0
        CTLineGetTypographicBounds(lines[0], &plainAscent, nil, nil)
        let placement = try! #require(chapter.formula(at: range.location))
        #expect(ascent >= placement.ascent - 0.5)
        #expect(placement.ascent > plainAscent * 0.9)
    }

    @Test("Типографская вёрстка: строка с формулой — по плану Кнута — Пласса, без разрыва внутри TeX")
    func typographicLinesWithFormulas() {
        // Статьи arXiv (ADR-123): формула в строке через слово, TeX с пробелами. Заполнитель
        // не сжимается вместе с буквами, а пробелы скрытого текста — не место разрыва; иначе
        // CoreText рвёт строку раньше плана и последнее слово растягивается по буквам.
        let formulas = [
            #"<math alttext="n_{\mathrm{in}} = 2n + 1"><msub><mi>n</mi><mi>in</mi></msub><mo>=</mo><mn>2</mn><mi>n</mi><mo>+</mo><mn>1</mn></math>"#,
            #"<math alttext="\{E_{0}, E_{i}, \dots, E_{n-1}\}"><mo>{</mo><msub><mi>E</mi><mn>0</mn></msub><mo>,</mo><msub><mi>E</mi><mi>i</mi></msub><mo>,</mo><mi>…</mi><mo>,</mo><msub><mi>E</mi><mrow><mi>n</mi><mo>−</mo><mn>1</mn></mrow></msub><mo>}</mo></math>"#,
            #"<math alttext="G(x) := \text{Softmax}(x \cdot W_{g})"><mi>G</mi><mo>(</mo><mi>x</mi><mo>)</mo><mo>:=</mo><mtext>Softmax</mtext><mo>(</mo><mi>x</mi><mo>⋅</mo><msub><mi>W</mi><mi>g</mi></msub><mo>)</mo></math>"#,
        ]
        let words = ["выход", "слоя", "экспертов", "задан", "суммой", "где", "веса", "даёт", "сеть", "маршрутизации", "и", "каждый"]
        let paragraphs = (0..<24).map { index in
            var parts: [String] = []
            for word in 0..<(30 + index % 7) {
                parts.append(words[(word * 5 + index) % words.count])
                if word % 4 == 3 { parts.append(formulas[(word + index) % formulas.count]) }
            }
            return "<p>" + parts.joined(separator: " ") + ".</p>"
        }.joined()
        var settings = ReaderSettings()
        settings.typesetting = .typographic
        settings.hyphenation = true
        var mismatches = 0
        for width in stride(from: 300.0, through: 360, by: 4) {
            let chapter = Self.chapter(paragraphs, width: width, height: 600, settings: settings)
            let column = CGSize(width: width, height: 600)
            let frame = chapter.frameString(width: column.width).string as NSString
            for range in chapter.formulaRanges {
                let inside = frame.substring(with: range)
                #expect(!inside.contains("\u{2028}"), "разрыв внутри формулы при ширине \(width)")
            }
            let pages = Paginator().paginate(chapter, columnSize: column)
            mismatches += TypographyMetrics.measure(chapter: chapter, pages: pages, columnSize: column).mismatches
        }
        #expect(mismatches == 0)
    }

    @Test("Широкая выключная формула ужимается до ширины колонки")
    func shrinkToColumn() {
        let terms = (1...30).map { "<msup><mi>x</mi><mn>\($0)</mn></msup>" }.joined(separator: "<mo>+</mo>")
        let chapter = Self.chapter("<p><math display=\"block\">\(terms)</math></p>", width: 300)
        let placement = try! #require(chapter.formula(at: chapter.formulaRanges[0].location))
        #expect(placement.scale < 1)
        #expect(placement.width <= 300.5)
    }

    @Test("Страница: формула рисуется цветом текста темы, выделение и подсветка — целиком")
    func renderingAndSelection() throws {
        let chapter = Self.chapter("<p>Тут <math><mfrac><mi>a</mi><mi>b</mi></mfrac></math> текст.</p>", width: 300, height: 300)
        let pages = Paginator().paginate(chapter, columnSize: CGSize(width: 300, height: 300))
        let layout = PageLayout(page: pages[0], chapter: chapter, columnSize: CGSize(width: 300, height: 300))
        let range = try #require(chapter.formulaRanges.first)
        let rect = try #require(layout.formulaRect(containing: range.location))
        #expect(rect.width > 5)

        // Слово под пальцем на формуле — вся формула.
        #expect(layout.wordRange(at: CGPoint(x: rect.midX, y: rect.midY), in: chapter) == range)
        // Подсветка найденного внутри формулы — прямоугольник формулы.
        let inside = NSRange(location: range.location + 3, length: 2)
        #expect(layout.rects(for: inside) == [rect])

        // Ночная тема: пиксели формулы светлые на тёмном фоне.
        let width = 300, height = 300
        let context = try #require(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(ReaderTheme.black.background)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.textMatrix = .identity
        PageRenderer().draw(layout: layout, chapter: chapter, in: context, theme: .black, images: [:])
        let pixels = try #require(context.data).bindMemory(to: UInt8.self, capacity: width * height * 4)
        var bright = 0
        for y in Int(rect.minY)..<Int(rect.maxY) {
            for x in Int(rect.minX)..<Int(rect.maxX) {
                // Строки битмапа идут сверху вниз, а координаты CoreText — снизу вверх.
                let offset = ((height - 1 - y) * width + x) * 4
                if pixels[offset] > 128 { bright += 1 }
            }
        }
        #expect(bright > 10)
    }

    // MARK: - Мусор

    @Test("Незнакомый элемент — линейный текст его содержимого, битая разметка не роняет")
    func unknownAndBroken() {
        let unknown = Self.box("<mfoo><mi>q</mi><mn>7</mn></mfoo>")
        #expect(unknown.width > 0)
        let chapter = Self.chapter("<p>А <math><mfoo><mi>q</mi><mn>7</mn></mfoo></math> б "
            + "<math><mfrac><mi>z</mi></mfrac><msup><mi>w</mi></math> в <math></math> г</p>")
        #expect(chapter.plainString.contains("q7"))
        #expect(chapter.plainString.contains("zw"))
        #expect(chapter.formulaRanges.count == 2)
    }

    @Test("Случайная каша из тегов MathML разбирается и верстается без падений")
    func fuzz() {
        let tags = ["mrow", "mi", "mn", "mo", "mfrac", "msup", "msub", "msubsup", "munder", "mover", "munderover", "msqrt",
                    "mroot", "mfenced", "mtable", "mtr", "mtd", "mstyle", "mpadded", "mphantom", "mspace", "menclose",
                    "semantics", "annotation", "mtext", "ms", "mglyph", "mmultiscripts", "none", "mprescripts", "p", "div"]
        let attributes = ["", " display=\"block\"", " linethickness=\"0\"", " stretchy=\"true\"", " mathvariant=\"bold-fraktur\"",
                          " scriptlevel=\"+9\"", " width=\"-3em\"", " open=\"\" close=\"{\"", " separators=\"\"", " notation=\"box radical\"",
                          " mathsize=\"900%\"", " columnalign=\"left right\""]
        var seed: UInt64 = 0x9E37_79B9_7F4A_7C15
        func next(_ bound: Int) -> Int {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int((seed >> 33) % UInt64(bound))
        }
        for _ in 0..<150 {
            var markup = ""
            for _ in 0..<(5 + next(40)) {
                switch next(5) {
                case 0: markup += "</\(tags[next(tags.count)])>"
                case 1: markup += ["x", "+", "(", "∑", "2", " ", "&lt;", "|", "]"][next(9)]
                default: markup += "<\(tags[next(tags.count)])\(attributes[next(attributes.count)])>"
                }
            }
            let chapter = Self.chapter("<p>Начало <math\(next(2) == 0 ? " display=\"block\"" : "")>\(markup)</math> конец.</p>", width: 200, height: 300)
            #expect(chapter.plainString.hasPrefix("Начало"))
            let pages = Paginator().paginate(chapter, columnSize: CGSize(width: 200, height: 300))
            #expect(!pages.isEmpty)
        }
    }

    @Test("Вложенность глубже предела — без переполнения стека")
    func deepNesting() {
        let deep = String(repeating: "<mrow><msqrt>", count: 60) + "<mi>x</mi>" + String(repeating: "</msqrt></mrow>", count: 60)
        let chapter = Self.chapter("<p><math>\(deep)</math></p>")
        #expect(chapter.plainString.contains("x"))
    }
}
