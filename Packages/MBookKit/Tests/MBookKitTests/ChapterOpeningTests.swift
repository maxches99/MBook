import CoreGraphics
import CoreText
import Foundation
import MBookDomain
@testable import MBookFormatEPUB
@testable import MBookTypeset
import MBookXML
import Testing

@Suite("Начало главы: буквица, капитель, спуск")
struct ChapterOpeningTests {
    static let column = CGSize(width: 320, height: 520)

    static let long = String(repeating: "Довольно длинное предложение для проверки обтекания буквицы и разрывов страниц. ", count: 4)

    /// Глава: заголовок, эпиграф и абзацы; первый абзац текста начинается с `first`.
    static func node(first: String = "Было раннее утро. ", epigraph: Bool = true, heading: Bool = true, paragraphs: Int = 30) -> DocumentNode {
        var children: [DocumentNode] = []
        if heading {
            children.append(.block(.heading(level: 1), attrs: NodeAttributes(id: "h"), children: [.text("Глава первая")]))
        }
        if epigraph {
            var style = ComputedStyle()
            style.italic = true
            style.marginLeading = 2
            style.alignment = .trailing
            children.append(.block(.epigraph, attrs: NodeAttributes(style: style), children: [
                .block(.paragraph, attrs: NodeAttributes(), children: [.text("Эпиграф к главе, который буквицу не получает.")]),
            ]))
        }
        for index in 0..<paragraphs {
            var style = ComputedStyle()
            style.firstLineIndent = 1.2
            children.append(.block(.paragraph, attrs: NodeAttributes(id: "p\(index)", style: style),
                                   children: [.text((index == 0 ? first : "Абзац \(index). ") + long)]))
        }
        return .block(.section(id: nil), attrs: NodeAttributes(), children: children)
    }

    static func build(_ node: DocumentNode, _ settings: ReaderSettings, column: CGSize = column, textOnly: Bool = false) -> TypesetChapter {
        AttributedBuilder(settings: settings).build(.init(
            node: node, spineIndex: 0, columnWidth: column.width, columnHeight: column.height,
            bookLanguage: "ru", textOnly: textOnly
        ))
    }

    static func settings(_ initial: InitialLetterStyle = .dropped, lines: Int = 3, smallCaps: OpeningSmallCaps = .off,
                         opening: Bool = false, ornament: ChapterOrnament = .none) -> ReaderSettings {
        var settings = ReaderSettings()
        settings.initialLetter = initial
        settings.initialLines = lines
        settings.openingSmallCaps = smallCaps
        settings.chapterOpening = opening
        settings.chapterOrnament = ornament
        return settings
    }

    /// Страницы покрывают главу подряд, без дыр и пересечений.
    static func expectCoverage(_ chapter: TypesetChapter, column: CGSize = column, sourceLocation: SourceLocation = #_sourceLocation) -> [PageBox] {
        let pages = Paginator().paginate(chapter, columnSize: column)
        var expected = 0
        for page in pages {
            #expect(page.range.location == expected, sourceLocation: sourceLocation)
            #expect(page.range.length > 0, sourceLocation: sourceLocation)
            expected = NSMaxRange(page.range)
        }
        #expect(expected == chapter.length, sourceLocation: sourceLocation)
        // Страница рисуется ровно тем диапазоном, что посчитал пагинатор.
        for page in pages {
            let layout = PageLayout(page: page, chapter: chapter, columnSize: column)
            #expect(layout.visibleRange == page.range, sourceLocation: sourceLocation)
        }
        return pages
    }

    @Test("Текст и смещения не меняются: буквица и капитель — только атрибуты")
    func textUnchanged() {
        let plain = Self.build(Self.node(), ReaderSettings())
        for settings in [
            Self.settings(.dropped), Self.settings(.raised, lines: 2),
            Self.settings(.dropped, smallCaps: .line, opening: true, ornament: .fleuron),
            Self.settings(.off, smallCaps: .words, opening: true, ornament: .rule),
        ] {
            let chapter = Self.build(Self.node(), settings)
            // Заголовок по центру набирается без переносов — мягкие переносы в нём
            // могут исчезнуть, но они не текст: смещения читателя те же.
            #expect(chapter.plainString == plain.plainString)
            #expect(chapter.anchors.mapValues(chapter.plainOffset(for:)) == plain.anchors.mapValues(plain.plainOffset(for:)))
            if !settings.chapterOpening { #expect(chapter.attributed.string == plain.attributed.string) }
            // Поиск верстает главу «только текст» — та же строка.
            #expect(Self.build(Self.node(), settings, textOnly: true).attributed.string == chapter.attributed.string)
        }
    }

    @Test("Опущенная буквица: первый абзац после эпиграфа, текст обтекает её на N строк")
    func dropped() throws {
        for lines in [2, 3] {
            let chapter = Self.build(Self.node(), Self.settings(.dropped, lines: lines))
            #expect(chapter.initials.count == 1)
            let mark = try #require(chapter.initials.first)
            #expect(mark.range.location == chapter.anchors["p0"])
            #expect(mark.range.length == 1)
            #expect((chapter.attributed.string as NSString).substring(with: mark.range) == "Б")

            let pages = Self.expectCoverage(chapter)
            let layout = PageLayout(page: pages[0], chapter: chapter, columnSize: Self.column)
            let first = try #require(layout.lines.firstIndex { CTLineGetStringRange($0).location == mark.range.location })
            let wrap = mark.placement.wrapWidth
            for index in first..<(first + lines) {
                #expect(layout.origins[index].x >= wrap - 0.5, "строка \(index - first + 1) обтекает буквицу")
            }
            #expect(layout.origins[first + lines].x < 1, "строка за буквицей — снова от края")

            // Верх буквицы — по высоте прописных первой строки, низ — по базовой линии N-й.
            let frame = try #require(layout.initialFrames.first)
            let font = chapter.attributed.attribute(NSAttributedString.Key(kCTFontAttributeName as String),
                                                    at: mark.range.location + 1, effectiveRange: nil) as! CTFont
            #expect(abs(frame.rect.maxY - (layout.origins[first].y + CTFontGetCapHeight(font))) < 1.5)
            #expect(abs(frame.rect.minY - layout.origins[first + lines - 1].y) < 1.5)
            #expect(frame.rect.minX >= -0.5 && frame.rect.minX < 1, "буква — от края колонки")
        }
    }

    @Test("Выделение и подсветка: буквица — часть слова, смещения те же")
    func hitTesting() throws {
        let chapter = Self.build(Self.node(), Self.settings(.dropped))
        let mark = try #require(chapter.initials.first)
        let page = Paginator().paginate(chapter, columnSize: Self.column)[0]
        let layout = PageLayout(page: page, chapter: chapter, columnSize: Self.column)
        let frame = try #require(layout.initialFrames.first)
        let center = CGPoint(x: frame.rect.midX, y: frame.rect.midY)

        // Слово под пальцем на букве — «Было» целиком.
        let word = try #require(layout.wordRange(at: center, in: chapter))
        #expect(word.location == mark.range.location)
        #expect(chapter.plainText(in: word) == "Было")
        // Подсветка слова — прямоугольник буквы и остаток слова в строке.
        let rects = layout.rects(for: word)
        #expect(rects.first == frame.rect)
        #expect(rects.count == 2)
        #expect(rects[1].minX >= mark.placement.wrapWidth - 1)
        // Точка выделения: левая половина буквы — перед ней, правая — после.
        #expect(layout.stringIndex(at: CGPoint(x: frame.rect.minX + 1, y: center.y)) == mark.range.location)
        #expect(layout.stringIndex(at: CGPoint(x: frame.rect.maxX - 1, y: center.y)) == NSMaxRange(mark.range))
    }

    @Test("Приподнятая буквица: стоит на первой строке, обтекания нет")
    func raised() throws {
        let plain = Self.build(Self.node(), ReaderSettings())
        let chapter = Self.build(Self.node(), Self.settings(.raised))
        let mark = try #require(chapter.initials.first)
        #expect(mark.placement.kind == .raised)
        let pages = Self.expectCoverage(chapter)
        let layout = PageLayout(page: pages[0], chapter: chapter, columnSize: Self.column)
        let first = try #require(layout.lines.firstIndex { CTLineGetStringRange($0).location == mark.range.location })
        #expect(layout.origins[first + 1].x < 1 && layout.origins[first + 2].x < 1, "обтекания нет")
        let frame = try #require(layout.initialFrames.first)
        // Базовая линия буквы — базовая линия первой строки абзаца, сама буква выше строки.
        #expect(abs(frame.anchor.y - layout.origins[first].y) < 0.5)
        var ascent: CGFloat = 0
        CTLineGetTypographicBounds(layout.lines[first + 1], &ascent, nil, nil)
        #expect(frame.rect.maxY > layout.origins[first].y + ascent * 1.5)
        // Строка с буквой выше обычной: страница вмещает меньше.
        let plainFirst = Paginator().paginate(plain, columnSize: Self.column)[0]
        #expect(pages[0].range.length < plainFirst.range.length)
    }

    @Test("Кавычка и тире прямой речи — вместе с буквой")
    func openingPunctuation() throws {
        for (first, unit) in [("«Было утро», — сказал он. ", "«Б"), ("— Здравствуйте, — сказал он. ", "— З"), ("„Ja“, sagte er. ", "„J")] {
            for hanging in [true, false] {
                var settings = Self.settings(.dropped)
                settings.hangingPunctuation = hanging
                let chapter = Self.build(Self.node(first: first), settings)
                let mark = try #require(chapter.initials.first)
                #expect((chapter.attributed.string as NSString).substring(with: mark.range) == unit)
                let page = Self.expectCoverage(chapter)[0]
                let layout = PageLayout(page: page, chapter: chapter, columnSize: Self.column)
                let frame = try #require(layout.initialFrames.first)
                // Висячая кавычка — за краем колонки, в поле; тире с пробелом в поле
                // 22 точки не помещается и стоит внутри, как и всё без висячей пунктуации.
                if hanging, !first.hasPrefix("—") { #expect(frame.rect.minX < -1) } else { #expect(frame.rect.minX > -1) }
            }
        }
        // Абзац с картинки или цифры в индексе — без буквицы, но глава верстается.
        let chapter = Self.build(Self.node(first: "* * * "), Self.settings(.dropped))
        #expect(chapter.initials.isEmpty)
    }

    @Test("Без заголовка (продолжение главы) — без своей буквицы")
    func noHeading() {
        let chapter = Self.build(Self.node(epigraph: false, heading: false), Self.settings(.dropped, smallCaps: .line, opening: true))
        #expect(chapter.initials.isEmpty)
        #expect(chapter.openingSink == 0)
        let fallback = chapter.attributed.attribute(smallCapsAttributeName, at: 2, effectiveRange: nil)
        #expect(fallback == nil)
    }

    @Test("Капитель первой строки: ровно до конца первой строки, в шрифте без капители — уменьшенные прописные")
    func smallCapsLine() throws {
        let chapter = Self.build(Self.node(), Self.settings(.dropped, smallCaps: .line))
        let mark = try #require(chapter.initials.first)
        let page = Self.expectCoverage(chapter)[0]
        let layout = PageLayout(page: page, chapter: chapter, columnSize: Self.column)
        let first = try #require(layout.lines.firstIndex { CTLineGetStringRange($0).location == mark.range.location })
        let line = CTLineGetStringRange(layout.lines[first])
        var capsEnd = NSMaxRange(mark.range)
        while capsEnd < chapter.length,
              chapter.attributed.attribute(NSAttributedString.Key(kCTLigatureAttributeName as String), at: capsEnd, effectiveRange: nil) != nil {
            capsEnd += 1
        }
        let string = chapter.attributed.string as NSString
        // Капитель — целыми словами и вся в первой строке.
        #expect(capsEnd > NSMaxRange(mark.range) + 3)
        #expect(capsEnd <= line.location + line.length)
        // На второй строке капители уже нет, а слово после неё в первую не влезло бы.
        #expect(string.substring(with: NSRange(location: capsEnd, length: line.location + line.length - capsEnd))
            .trimmingCharacters(in: .whitespaces).split(separator: " ").count <= 1)
        // Georgia без своей капители: строчные помечены для отрисовки прописными.
        #expect(chapter.attributed.attribute(smallCapsAttributeName, at: NSMaxRange(mark.range), effectiveRange: nil) is SmallCapsFallback)
    }

    @Test("Капитель первых слов: до знака препинания")
    func smallCapsWords() {
        let chapter = Self.build(Self.node(first: "Утро, как всегда, началось с дождя. "), Self.settings(.off, smallCaps: .words))
        #expect(chapter.initials.isEmpty)
        let start = chapter.anchors["p0"]!
        let key = NSAttributedString.Key(kCTLigatureAttributeName as String)
        var range = NSRange()
        _ = chapter.attributed.attribute(key, at: start, longestEffectiveRange: &range,
                                         in: NSRange(location: 0, length: chapter.length))
        #expect(chapter.plainText(in: range) == "Утро,")
    }

    @Test("Настоящая капитель, если она есть в шрифте")
    func trueSmallCaps() throws {
        let iowan = CTFontCreateWithName("Iowan Old Style" as CFString, 19, nil)
        try #require(CTFontCopyFamilyName(iowan) as String == "Iowan Old Style")
        #expect(SmallCaps.trueSmallCaps(iowan, for: "morning") != nil)
        // Кириллицы в капители Iowan нет — тогда рисуем уменьшенными прописными.
        #expect(SmallCaps.trueSmallCaps(iowan, for: "утро") == nil)
    }

    @Test("Оформление начала главы: спуск, заголовок по центру, украшение, без отступа")
    func chapterOpening() throws {
        let plain = Self.build(Self.node(), Self.settings(.off))
        let chapter = Self.build(Self.node(), Self.settings(.off, opening: true, ornament: .rule))
        #expect(chapter.openingSink == (Self.column.height * 0.3).rounded())
        let pages = Self.expectCoverage(chapter)
        let layout = PageLayout(page: pages[0], chapter: chapter, columnSize: Self.column)
        let plainLayout = PageLayout(page: Paginator().paginate(plain, columnSize: Self.column)[0], chapter: plain, columnSize: Self.column)
        #expect(abs((plainLayout.origins[0].y - layout.origins[0].y) - chapter.openingSink) < 1)
        // Вторая страница — без спуска.
        let second = PageLayout(page: pages[1], chapter: chapter, columnSize: Self.column)
        #expect(abs(second.origins[0].y - plainLayout.origins[0].y) < 6)
        #expect(layout.ornamentFrames.count == 1)
        #expect(second.ornamentFrames.isEmpty)
        let ornament = try #require(layout.ornamentFrames.first)
        #expect(ornament.center.y < layout.origins[0].y && ornament.center.y > layout.origins[1].y)
        // Первый абзац — без отступа, следующий — с книжным.
        #expect(TypographyTests.paragraphStyle(chapter, at: chapter.anchors["p0"]!).indent == 0)
        #expect(TypographyTests.paragraphStyle(chapter, at: chapter.anchors["p1"]!).indent > 0)
    }

    @Test("Разворот, узкая колонка и мелкая страница: страницы без дыр, буквица не режется низом")
    func coverageEverywhere() throws {
        let variants: [ReaderSettings] = [
            Self.settings(.dropped), Self.settings(.dropped, lines: 2, smallCaps: .line, opening: true, ornament: .asterism),
            Self.settings(.raised, smallCaps: .words, opening: true, ornament: .fleuron),
        ]
        // Длинный эпиграф уводит первый абзац к низу страницы.
        let longEpigraph: DocumentNode = .block(.section(id: nil), attrs: NodeAttributes(), children: [
            .block(.heading(level: 1), attrs: NodeAttributes(), children: [.text("Глава")]),
            .block(.epigraph, attrs: NodeAttributes(), children: (0..<9).map { _ in
                .block(.paragraph, attrs: NodeAttributes(), children: [.text("Строка эпиграфа, довольно длинная, чтобы занять место.")])
            }),
        ] + (0..<12).map { index in
            .block(.paragraph, attrs: NodeAttributes(id: "p\(index)"), children: [.text("Абзац \(index). " + Self.long)])
        })
        for settings in variants {
            for column in [Self.column, CGSize(width: 220, height: 520), CGSize(width: 420, height: 300)] {
                for node in [Self.node(), longEpigraph] {
                    let chapter = Self.build(node, settings, column: column)
                    let pages = Self.expectCoverage(chapter, column: column)
                    for page in pages {
                        let layout = PageLayout(page: page, chapter: chapter, columnSize: column)
                        for frame in layout.initialFrames where frame.placement.kind == .dropped {
                            #expect(frame.rect.minY >= -1, "буквица целиком на странице")
                        }
                    }
                }
            }
        }
    }

    @Test("Подпись кэша и старые настройки")
    func signatureAndDecoding() throws {
        let base = ReaderSettings()
        var signatures: Set<String> = [base.layoutSignature(columnSize: Self.column)]
        for settings in [Self.settings(.dropped), Self.settings(.raised), Self.settings(.dropped, lines: 2),
                         Self.settings(.off, smallCaps: .line), Self.settings(.off, opening: true),
                         Self.settings(.off, opening: true, ornament: .rule)] {
            signatures.insert(settings.layoutSignature(columnSize: Self.column))
            #expect(settings.layout != base.layout)
        }
        #expect(signatures.count == 7)
        var noBook = base
        noBook.bookInitials = false
        #expect(noBook.layoutSignature(columnSize: Self.column) != base.layoutSignature(columnSize: Self.column))

        // Настройки до ADR-090 читаются без потерь, новое — по умолчанию.
        let old = #"{"fontFamily":"Charter","fontSize":21}"#
        let decoded = try JSONDecoder().decode(ReaderSettings.self, from: Data(old.utf8))
        #expect(decoded.fontFamily == "Charter")
        #expect(decoded.initialLetter == .off && decoded.initialLines == 3 && decoded.bookInitials)
        let roundTrip = try JSONDecoder().decode(ReaderSettings.self, from: JSONEncoder().encode(Self.settings(.raised, lines: 2, smallCaps: .line, opening: true, ornament: .fleuron)))
        #expect(roundTrip == Self.settings(.raised, lines: 2, smallCaps: .line, opening: true, ornament: .fleuron))
    }

    @Test("Буквица и сноска внизу первой страницы: одна укороченная колонка с вырезом у пагинатора и отрисовки")
    func initialWithBottomFootnote() throws {
        var settings = Self.settings(.dropped, smallCaps: .line, opening: true, ornament: .rule)
        settings.footnotePlacement = .bottom
        let first: DocumentNode = .block(.paragraph, attrs: NodeAttributes(id: "p0"), children: [
            .text("Было раннее утро, и туман лежал над рекой"),
            .inline(.footnote(id: "n1"), children: [.text("[1]")]),
            .text(" Конец фразы. " + Self.long),
        ])
        var children: [DocumentNode] = [
            .block(.heading(level: 1), attrs: NodeAttributes(), children: [.text("Глава первая")]), first,
        ]
        for index in 1..<20 {
            children.append(.block(.paragraph, attrs: NodeAttributes(id: "p\(index)"), children: [.text("Абзац \(index). " + Self.long)]))
        }
        let node: DocumentNode = .block(.section(id: nil), attrs: NodeAttributes(), children: children)
        let note: DocumentNode = .block(.section(id: nil), attrs: NodeAttributes(), children: [
            .block(.paragraph, attrs: NodeAttributes(), children: [.text("Текст сноски, довольно длинный, чтобы занять пару строк внизу страницы под линейкой.")]),
        ])

        func build(_ settings: ReaderSettings) -> TypesetChapter {
            let chapter = Self.build(node, settings)
            var labels: [String: String] = [:]
            for marker in FootnoteArea.markers(in: chapter) { labels[marker.id] = marker.label }
            chapter.footnoteArea = FootnoteArea.make(
                nodes: ["n1": note], labels: labels, settings: settings, columnWidth: Self.column.width, language: "ru"
            )
            return chapter
        }
        let chapter = build(settings)
        var plainSettings = ReaderSettings()
        plainSettings.footnotePlacement = .bottom
        let plain = build(plainSettings)
        // Смещения читателя те же, что без оформления начала главы.
        #expect(chapter.plainString == plain.plainString)
        #expect(chapter.anchors.mapValues(chapter.plainOffset(for:)) == plain.anchors.mapValues(plain.plainOffset(for:)))

        let mark = try #require(chapter.initials.first)
        let pages = Self.expectCoverage(chapter)
        let page = pages[0]
        #expect(page.footnoteReserve > 0, "сноска — внизу первой страницы")
        #expect(page.footnotes.contains { $0.id == "n1" })
        #expect(NSLocationInRange(mark.range.location, page.range))

        let layout = PageLayout(page: page, chapter: chapter, columnSize: Self.column)
        let line = try #require(layout.lines.firstIndex { CTLineGetStringRange($0).location == mark.range.location })
        for index in line..<(line + 3) {
            #expect(layout.origins[index].x >= mark.placement.wrapWidth - 0.5, "обтекание и в укороченной колонке")
        }
        let frame = try #require(layout.initialFrames.first)
        // Маркер сноски в верхнем индексе делает свою строку чуть выше: буква держится
        // за первую строку, и её низ может разойтись с третьей на пару точек.
        #expect(abs(frame.rect.minY - layout.origins[line + 2].y) < 4)
        // Текст — над сносками, спуск — от верха колонки.
        let lowest = layout.origins.map(\.y).min() ?? 0
        #expect(lowest > page.footnoteReserve - 1)
        #expect(layout.origins[0].y < Self.column.height - chapter.openingSink + 1)
    }

    // MARK: - Буквицы книги

    static func epub(_ html: String, css: String) -> DocumentNode {
        let body = XMLReader.parse("<html><body>\(html)</body></html>").firstDescendant(named: "body")!
        return XHTMLNodeBuilder.build(body, filePath: "OEBPS/ch.xhtml", styles: StyleSheet(css: css))
    }

    static func paragraphs(_ node: DocumentNode) -> [NodeAttributes] {
        switch node {
        case .block(.paragraph, let attrs, _): [attrs]
        case .block(_, _, let children): children.flatMap(paragraphs)
        default: []
        }
    }

    @Test("Буквица книги: span.dropcap и ::first-letter помечают абзац")
    func bookInitialParsing() {
        let css = """
        .dropcap { float: left; font-size: 3.2em; line-height: 0.8 }
        p.first::first-letter { font-size: 300%; float: left }
        p.big:first-letter { color: red }
        """
        let node = Self.epub("""
        <h1>Глава</h1>
        <p><span class="dropcap">Б</span>ыло утро.</p>
        <p class="first">Второй абзац.</p>
        <p class="big">Цвет — не буквица.</p>
        <p><span class="smallcaps">Не</span> буквица.</p>
        <p><span style="float:left;font-size:2.5em">В</span>ечер.</p>
        """, css: css)
        #expect(Self.paragraphs(node).map(\.style.initialLetter) == [true, true, false, false, true])
        // Буква осталась текстом абзаца.
        #expect(node.plainText.contains("Было утро."))
        // Кегль буквы на абзац не переносится.
        #expect(Self.paragraphs(node)[1].style.fontScale == 1)
    }

    @Test("Буквица книги: оставить или заменить своей")
    func bookInitials() throws {
        let node = Self.epub("""
        <h1>Глава</h1>
        <p>Первый абзац без буквицы, \(Self.long)</p>
        <h2>Часть вторая</h2>
        <p><span class="dropcap">В</span>торая часть начинается с буквицы книги. \(Self.long)</p>
        """, css: ".dropcap { float: left; font-size: 3em }")
        // Оставить: буквица там, где её поставила книга, своей на первом абзаце нет.
        let kept = Self.build(node, Self.settings(.dropped))
        #expect(kept.initials.count == 1)
        #expect(kept.initials.first.map { kept.plainText(in: $0.range) } == "В")
        // Даже когда своя буквица выключена.
        #expect(Self.build(node, Self.settings(.off)).initials.count == 1)
        _ = Self.expectCoverage(kept)

        // Заменить своей: только на первом абзаце главы.
        var own = Self.settings(.dropped)
        own.bookInitials = false
        let replaced = Self.build(node, own)
        #expect(replaced.initials.count == 1)
        #expect(replaced.initials.first.map { replaced.plainText(in: $0.range) } == "П")
        // Без оформления книги её разметка не видна вовсе.
        var plain = Self.settings(.off)
        plain.respectBookStyles = false
        #expect(Self.build(node, plain).initials.isEmpty)
    }
}
