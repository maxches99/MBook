import CoreGraphics
import CoreText
import Foundation
import MBookDomain
@testable import MBookFormatEPUB
@testable import MBookTypeset
import MBookXML
import Testing

@Suite("Типографская вёрстка: Кнут — Пласс, переносы Ляна, стихи, капитель")
struct FineTypesettingTests {
    static let column = CGSize(width: 320, height: 520)

    static func settings(_ mode: Typesetting, hanging: Bool = true) -> ReaderSettings {
        var settings = ReaderSettings()
        settings.typesetting = mode
        settings.hangingPunctuation = hanging
        return settings
    }

    /// Глава длиннее 10 240 знаков: на такой у CoreText по умолчанию свой режим
    /// разбиения, который не учитывает `kern` (см. `makeFramesetter`).
    static func chapter(_ mode: Typesetting, paragraphs: Int = 60, hanging: Bool = true) -> TypesetChapter {
        var children: [DocumentNode] = [
            .block(.heading(level: 1), attrs: NodeAttributes(), children: [.text("Глава первая")]),
        ]
        let words = ["что", "князь", "Василий", "говорил", "всегда", "лениво", "как", "актёр", "говорит",
                     "роль", "старой", "пьесы", "напротив", "Анна", "Павловна", "несмотря", "на", "свои",
                     "сорок", "лет", "была", "преисполнена", "оживления", "и", "порывов", "«быть", "энтузиасткой»,"]
        for index in 0..<paragraphs {
            var style = ComputedStyle()
            style.firstLineIndent = 1.2
            let count = 25 + (index * 37) % 60
            let text = (0..<count).map { words[($0 * 7 + index) % words.count] }.joined(separator: " ") + "."
            children.append(.block(.paragraph, attrs: NodeAttributes(style: style), children: [.text(text)]))
        }
        return AttributedBuilder(settings: settings(mode, hanging: hanging)).build(.init(
            node: .block(.section(id: nil), attrs: NodeAttributes(), children: children), spineIndex: 0,
            columnWidth: column.width, columnHeight: column.height, bookLanguage: "ru"
        ))
    }

    // MARK: - Кнут — Пласс

    static func words(_ widths: [CGFloat], space: CGFloat = 6) -> [KnuthPlass.Item] {
        var items: [KnuthPlass.Item] = []
        for (index, width) in widths.enumerated() {
            if index > 0 { items.append(.glue(space, stretch: space / 2, shrink: space / 3)) }
            items.append(.box(width))
        }
        items.append(.glue(0, stretch: 100_000, shrink: 0))
        items.append(.penalty(0, -KnuthPlass.Parameters.infinity))
        return items
    }

    @Test("Разбиение по всему абзацу ровнее жадного")
    func optimalBeatsGreedy() throws {
        // Жадно строка забирает слова, пока влезают, и оставляет следующей хвост с дырой;
        // оптимум делит абзац так, что сумма штрафов строк заметно меньше.
        let widths: [CGFloat] = [40, 60, 30, 30, 50, 60, 60, 50, 50, 30, 30, 30]
        let items = Self.words(widths)
        var parameters = KnuthPlass.Parameters()
        parameters.tolerance = KnuthPlass.Parameters.infinity
        let lines = try #require(KnuthPlass.breakLines(items, lineWidth: { _ in 180 }, parameters: parameters))
        #expect(lines.last?.breakIndex == items.count - 1)
        for line in lines.dropLast() { #expect(line.ratio >= -1) }
        func cost(_ ratio: CGFloat) -> CGFloat {
            let base = parameters.linePenalty + KnuthPlass.badness(ratio)
            return base * base
        }
        let optimal = lines.dropLast().reduce(0) { $0 + cost($1.ratio) }

        // Жадно: берём слова, пока влезают (пробел 6, растяжение 3, сжатие 2).
        var greedy: CGFloat = 0
        var line: [CGFloat] = []
        func close() {
            let natural = line.reduce(0, +) + 6 * CGFloat(line.count - 1)
            let gaps = CGFloat(line.count - 1)
            let ratio = gaps == 0 ? 1000 : (180 > natural ? (180 - natural) / (gaps * 3) : (180 - natural) / (gaps * 2))
            greedy += cost(ratio)
        }
        for word in widths {
            if !line.isEmpty, line.reduce(0, +) + 6 * CGFloat(line.count) + word > 180 {
                close()
                line = [word]
            } else {
                line.append(word)
            }
        }
        #expect(optimal < greedy / 2, "оптимум \(optimal), жадно \(greedy)")
    }

    @Test("Слово шире строки — решения нет, абзац остаётся CoreText")
    func overfull() {
        let items = Self.words([50, 400, 50])
        #expect(KnuthPlass.breakLines(items, lineWidth: { _ in 200 }, parameters: .init()) == nil)
    }

    @Test("Два переноса подряд дороже, чем перенос через строку")
    func doubleHyphen() throws {
        // Одна и та же картина, где у разрывов есть выбор: переносом или пробелом.
        var items: [KnuthPlass.Item] = []
        for index in 0..<16 {
            if index > 0 { items.append(.glue(6, stretch: 3, shrink: 2)) }
            items.append(.box(22))
            items.append(.penalty(5, 50, flagged: true))
            items.append(.box(22))
        }
        items.append(.glue(0, stretch: 100_000, shrink: 0))
        items.append(.penalty(0, -KnuthPlass.Parameters.infinity))
        var parameters = KnuthPlass.Parameters()
        parameters.tolerance = 1000
        let lines = try #require(KnuthPlass.breakLines(items, lineWidth: { _ in 150 }, parameters: parameters))
        let flags = lines.dropLast().map { items[$0.breakIndex].flagged }
        #expect(!zip(flags, flags.dropFirst()).contains { $0 && $1 }, "переносы подряд: \(flags)")
    }

    @Test("Ширина строки по номеру: красная строка короче остальных")
    func varyingWidths() throws {
        let items = Self.words(Array(repeating: 30, count: 30))
        var parameters = KnuthPlass.Parameters()
        parameters.tolerance = KnuthPlass.Parameters.infinity
        let lines = try #require(KnuthPlass.breakLines(items, lineWidth: { $0 == 0 ? 120 : 200 }, parameters: parameters))
        #expect(lines[0].width == 120)
        #expect(lines[1].width == 200)
    }

    // MARK: - Переносы Ляна

    static func hyphenated(_ word: String, _ language: String) -> String {
        let units = Array(word.utf16)
        guard let patterns = LiangPatterns.forLanguage(language) else { return word }
        var result = units
        for point in patterns.points(inCompound: units[...]).sorted(by: >) { result.insert(0x2D, at: point) }
        return String(decoding: result, as: UTF16.self)
    }

    @Test("Словари Ляна: русский, английский, минимумы и исключения")
    func liang() {
        #expect(Self.hyphenated("hyphenation", "en") == "hy-phen-ation")
        #expect(Self.hyphenated("переносы", "ru").contains("-"))
        // Левый и правый минимум: ни одной буквы в одиночестве.
        for word in ["переносы", "оживления", "преисполнена", "энтузиасткой", "Павловна"] {
            let parts = Self.hyphenated(word, "ru").split(separator: "-")
            #expect(parts.allSatisfy { $0.count >= 2 }, "\(Self.hyphenated(word, "ru"))")
        }
        // Исключение из hyph-ru.hyp.txt.
        #expect(Self.hyphenated("асбест", "ru") == "ас-бест")
        // Короткое слово не делится.
        #expect(Self.hyphenated("кошка", "ru") == "кошка" || Self.hyphenated("кошка", "ru").split(separator: "-").allSatisfy { $0.count >= 2 })
        #expect(Self.hyphenated("кот", "ru") == "кот")
        // Части составного слова делятся сами.
        #expect(Self.hyphenated("северо-западный", "ru").hasPrefix("се"))
        // Языка без словаря нет — запасной путь системный.
        #expect(LiangPatterns.forLanguage("ja") == nil)
        #expect(LiangPatterns.forLanguage("en-GB") != nil)
    }

    @Test("Типографская вёрстка ставит мягкие переносы по словарю Ляна")
    func liangInChapter() {
        let chapter = Self.chapter(.typographic, paragraphs: 3)
        #expect(chapter.attributed.string.contains("\u{00AD}"))
        #expect(chapter.typographic)
        #expect(!Self.chapter(.ordinary, paragraphs: 3).typographic)
    }

    // MARK: - Отрисовка

    /// Правый край чернил каждой строки: страница целиком через `PageRenderer` или каждая
    /// строка `CTLineDraw` — эталон, у которого позиции прогонов с матрицей шрифта верны.
    static func rightInk(_ layout: PageLayout, chapter: TypesetChapter, reference: Bool) -> [CGFloat] {
        let scale: CGFloat = 4
        let width = Int((column.width + 40) * scale), height = Int(column.height * scale)
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return [] }
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.scaleBy(x: scale, y: scale)
        context.textMatrix = .identity
        if reference {
            context.setFillColor(gray: 0, alpha: 1)
            for (index, line) in layout.lines.enumerated() {
                context.textPosition = layout.origins[index]
                CTLineDraw(line, context)
            }
        } else {
            PageRenderer().draw(layout: layout, chapter: chapter, in: context, theme: .light, images: [:])
        }
        guard let data = context.data?.assumingMemoryBound(to: UInt8.self) else { return [] }
        return layout.origins.map { origin in
            // Полоса строки: от базовой линии на половину кегля вверх.
            let low = Int(origin.y * scale), high = min(Int((origin.y + 8) * scale), height - 1)
            var right = -1
            for y in max(low, 0)...max(high, 0) {
                let row = (height - 1 - y) * width
                for x in stride(from: width - 1, to: right, by: -1) where data[row + x] < 128 {
                    right = x
                    break
                }
            }
            return CGFloat(right) / scale
        }
    }

    @Test("Отрисовка: строка с расширенными глифами — на своём месте, край колонки ровный")
    func expandedRunsDrawnInPlace() throws {
        // Расширение глифов — шрифт с матрицей, и позиции его прогона в пространстве этой
        // матрицы. `CTRunDraw` без матрицы в контексте рисовал строку на 1 % короче или
        // длиннее: край колонки неровный, формула в строке не на своём месте (ADR-123).
        let chapter = Self.chapter(.typographic, paragraphs: 12)
        let pages = Paginator().paginate(chapter, columnSize: Self.column)
        let layout = PageLayout(page: try #require(pages.first), chapter: chapter, columnSize: Self.column)
        let expanded = layout.lines.filter { line in
            ((CTLineGetGlyphRuns(line) as? [CTRun]) ?? []).contains { abs(CTRunGetTextMatrix($0).a - 1) > 0.001 }
        }
        #expect(expanded.count > 3, "на странице должны быть строки с расширенными глифами")
        let drawn = Self.rightInk(layout, chapter: chapter, reference: false)
        let reference = Self.rightInk(layout, chapter: chapter, reference: true)
        #expect(drawn.count == reference.count)
        let string = chapter.attributed.string as NSString
        var compared = 0
        for (index, pair) in zip(drawn, reference).enumerated() {
            // Дефис переноса рисует сама страница за концом строки — у эталона его нет.
            let range = CTLineGetStringRange(layout.lines[index])
            guard range.length > 0, string.character(at: range.location + range.length - 1) != 0x00AD else { continue }
            compared += 1
            #expect(abs(pair.0 - pair.1) <= 0.5, "строка \(index): \(pair.0) вместо \(pair.1)")
        }
        #expect(compared > 5)
    }

    // MARK: - Строка кадра и страницы

    @Test("Строка кадра той же длины, отличается только разрывами U+2028")
    func frameString() {
        let chapter = Self.chapter(.typographic)
        let original = chapter.attributed.string as NSString
        let frame = chapter.frameString(width: Self.column.width).string as NSString
        #expect(original.length > 10_240, "глава должна быть длинной: проверяем режим CoreText для длинных строк")
        #expect(frame.length == original.length)
        var breaks = 0
        for index in 0..<original.length where original.character(at: index) != frame.character(at: index) {
            #expect(frame.character(at: index) == 0x2028)
            #expect([0x20, 0x00AD].contains(original.character(at: index)))
            breaks += 1
        }
        #expect(breaks > 50)
        // Обычная вёрстка строку не трогает.
        let plain = Self.chapter(.ordinary)
        #expect(plain.frameString(width: Self.column.width) === plain.attributed)
    }

    @Test("Сжатая строка сужает пробелы шрифтом, а не `kern` на каждом пробеле")
    func narrowSpaces() throws {
        // `kern` на одиночных пробелах тысяч строк делает типсеттер главы нелинейно
        // долгим (TrackRuns): глава в 800 тыс. знаков верстается 8 с вместо одной.
        let chapter = Self.chapter(.typographic, paragraphs: 120)
        let frame = chapter.frameString(width: Self.column.width)
        let text = frame.string as NSString
        let fontKey = NSAttributedString.Key(kCTFontAttributeName as String)
        let kernKey = NSAttributedString.Key(kCTKernAttributeName as String)
        var narrowed = 0
        var kerned = 0
        for index in 0..<text.length where text.character(at: index) == 0x20 {
            // Свой `kern` у пробела бывает и в строке главы (висячая пунктуация) — считаем добавленный.
            let had = (chapter.attributed.attribute(kernKey, at: index, effectiveRange: nil) as? NSNumber)?.doubleValue
            let has = (frame.attribute(kernKey, at: index, effectiveRange: nil) as? NSNumber)?.doubleValue
            let wide = chapter.attributed.attribute(fontKey, at: index, effectiveRange: nil) as! CTFont
            // `kern` остаётся только там, где пробел сжимается почти в ноль: шрифт так не сузить.
            if has != had, let has, let own = SmallCaps.advance(of: 0x20, font: wide),
               own + CGFloat(has - (had ?? 0)) > own * 0.25 { kerned += 1 }
            let font = frame.attribute(fontKey, at: index, effectiveRange: nil) as! CTFont
            if let own = SmallCaps.advance(of: 0x20, font: wide), let now = SmallCaps.advance(of: 0x20, font: font),
               now < own - 0.01 { narrowed += 1 }
        }
        #expect(narrowed > 0, "в главе должны быть сжатые строки")
        #expect(kerned == 0)

        // Пробел у сужённого шрифта ровно на заданную величину уже — и у шрифта, который
        // уже расширен матрицей (font expansion).
        let base = CTFontCreateWithName("Georgia" as CFString, 17, nil)
        var matrix = CGAffineTransform(scaleX: 1.01, y: 1)
        let expanded = CTFontCreateCopyWithAttributes(base, 0, &matrix, nil)
        for font in [base, expanded] {
            let space = try #require(SmallCaps.advance(of: 0x20, font: font))
            let narrow = try #require(TypographicLayout.narrowSpaceFont(font, unit: 0x20, by: -1.25))
            let now = try #require(SmallCaps.advance(of: 0x20, font: narrow))
            #expect(abs(now - (space - 1.25)) < 0.01)
        }
    }

    @Test("Страницы покрывают главу без дыр и пересечений, разрывы — по плану",
          arguments: [true, false])
    func coverage(hanging: Bool) {
        let chapter = Self.chapter(.typographic, hanging: hanging)
        let pages = Paginator().paginate(chapter, columnSize: Self.column)
        #expect(pages.count > 3)
        var expected = 0
        for page in pages {
            #expect(page.range.location == expected)
            #expect(page.range.length > 0)
            expected = NSMaxRange(page.range)
        }
        #expect(expected == chapter.length)
        #expect(Paginator().paginate(chapter, columnSize: Self.column) == pages, "повторный прогон — то же самое")

        let metrics = TypographyMetrics.measure(chapter: chapter, pages: pages, columnSize: Self.column)
        #expect(metrics.mismatches == 0, "CoreText разорвал строки не там, где выбрал Кнут — Пласс")
        #expect(metrics.fallbackParagraphs == 0)
        #expect(metrics.typographicParagraphs > 50)
    }

    @Test("Строки выключены ровно по колонке, дефис переноса — внутри без висячей пунктуации")
    func justifiedEdges() {
        let chapter = Self.chapter(.typographic, paragraphs: 20, hanging: false)
        let page = Paginator().paginate(chapter, columnSize: Self.column)[0]
        let layout = PageLayout(page: page, chapter: chapter, columnSize: Self.column)
        let string = chapter.attributed.string as NSString
        var hyphenLines = 0
        for (index, line) in layout.lines.enumerated() {
            let range = CTLineGetStringRange(line)
            let last = range.location + range.length - 1
            guard string.character(at: last) != 0x0A else { continue }
            let right = layout.origins[index].x + CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
            #expect(right <= Self.column.width + 0.01, "строка шире колонки")
            if string.character(at: last) == 0x00AD {
                hyphenLines += 1
                // Место под дефис: после последней буквы оставлена пустота шириной с дефис,
                // а строка по-прежнему выключена ровно по колонке.
                let fontKey = NSAttributedString.Key(kCTFontAttributeName as String)
                let font = chapter.attributed.attribute(fontKey, at: last - 1, effectiveRange: nil) as! CTFont
                func width(_ text: String) -> CGFloat {
                    CGFloat(CTLineGetTypographicBounds(
                        CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [fontKey: font])), nil, nil, nil
                    ))
                }
                let letter = String(utf16CodeUnits: [string.character(at: last - 1)], count: 1)
                let cell = CTLineGetOffsetForStringIndex(line, last, nil) - CTLineGetOffsetForStringIndex(line, last - 1, nil)
                #expect(abs(cell - width(letter) - width("-")) < 1.5, "ячейка \(cell), буква \(width(letter)), дефис \(width("-"))")
            }
        }
        #expect(hyphenLines > 0)
    }

    @Test("Пробелы ровнее, чем у жадной вёрстки")
    func evenSpaces() {
        let ordinary = Self.chapter(.ordinary)
        let typographic = Self.chapter(.typographic)
        let before = TypographyMetrics.measure(
            chapter: ordinary, pages: Paginator().paginate(ordinary, columnSize: Self.column), columnSize: Self.column
        )
        let after = TypographyMetrics.measure(
            chapter: typographic, pages: Paginator().paginate(typographic, columnSize: Self.column), columnSize: Self.column
        )
        #expect(after.spaceDeviation < before.spaceDeviation, "σ \(after.spaceDeviation) против \(before.spaceDeviation)")
        #expect(after.looseLines <= before.looseLines)
    }

    @Test("Ключ кэша пагинации различает вёрстку и OpenType-фичи")
    func signature() {
        let ordinary = Self.settings(.ordinary)
        let typographic = Self.settings(.typographic)
        #expect(ordinary.layoutSignature(columnSize: Self.column) != typographic.layoutSignature(columnSize: Self.column))
        var figures = ordinary
        figures.oldstyleFigures = true
        #expect(figures.layoutSignature(columnSize: Self.column) != ordinary.layoutSignature(columnSize: Self.column))
        var ligatures = ordinary
        ligatures.ligatures = .none
        #expect(ligatures.layoutSignature(columnSize: Self.column) != ordinary.layoutSignature(columnSize: Self.column))
        // Обычная вёрстка без фич — ключ как до ADR-105: старый кэш годен.
        #expect(!ordinary.layoutSignature(columnSize: Self.column).contains("kp"))
        // Настройки без новых полей читаются с умолчаниями.
        let decoded = try? JSONDecoder().decode(ReaderSettings.self, from: Data("{\"fontSize\": 20}".utf8))
        #expect(decoded?.typesetting == ReaderSettings().typesetting)
        #expect(decoded?.ligatures == .standard)
    }

    // MARK: - Стихи

    static func poem(_ mode: Typesetting) -> TypesetChapter {
        var children: [DocumentNode] = []
        for paragraph in 0..<8 {
            children.append(.block(.paragraph, attrs: NodeAttributes(), children: [
                .text(String(repeating: "Проза перед стихами, чтобы строфа оказалась у низа страницы. ", count: 2 + paragraph % 3)),
            ]))
        }
        var stanzas: [DocumentNode] = []
        for stanza in 0..<6 {
            for line in 0..<4 {
                var style = ComputedStyle()
                style.alignment = .leading
                if line == 3 { style.spaceAfter = 0.9 }
                let text = line == 1
                    ? "Длинная строка стиха \(stanza), которая не помещается в узкую колонку и переезжает"
                    : "Строка \(line + 1) строфы \(stanza + 1)"
                stanzas.append(.block(.verse, attrs: NodeAttributes(style: style), children: [.text(text)]))
            }
        }
        children.append(.block(.poem, attrs: NodeAttributes(), children: stanzas))
        return AttributedBuilder(settings: settings(mode)).build(.init(
            node: .block(.section(id: nil), attrs: NodeAttributes(), children: children), spineIndex: 0,
            columnWidth: column.width, columnHeight: column.height, bookLanguage: "ru"
        ))
    }

    @Test("Стих: висячий отступ, строфа не рвётся между страницами")
    func verse() throws {
        let chapter = Self.poem(.typographic)
        let string = chapter.attributed.string as NSString
        let long = string.range(of: "Длинная строка стиха 0")
        let style = chapter.attributed.attribute(
            NSAttributedString.Key(kCTParagraphStyleAttributeName as String), at: long.location, effectiveRange: nil
        ) as! CTParagraphStyle
        var first: CGFloat = 0
        var head: CGFloat = 0
        var alignment = CTTextAlignment.natural
        CTParagraphStyleGetValueForSpecifier(style, .firstLineHeadIndent, MemoryLayout<CGFloat>.size, &first)
        CTParagraphStyleGetValueForSpecifier(style, .headIndent, MemoryLayout<CGFloat>.size, &head)
        CTParagraphStyleGetValueForSpecifier(style, .alignment, MemoryLayout<CTTextAlignment>.size, &alignment)
        #expect(head > first, "переехавшая часть строки — с висячим отступом")
        #expect(alignment == .left)

        // Строки строфы держатся вместе: внутри строфы keepWithNext, на последней — нет.
        let verses = chapter.breaks.filter { string.substring(with: NSRange(location: $0.location, length: 6)).hasPrefix("Стро")
            || string.substring(with: NSRange(location: $0.location, length: 7)).hasPrefix("Длинн") }
        #expect(verses.count == 24)
        for (index, block) in verses.enumerated() {
            #expect(block.keepWithNext == (index % 4 != 3), "строка \(index)")
        }

        // Ни одна страница не начинается посреди строфы.
        let pages = Paginator().paginate(chapter, columnSize: Self.column)
        for page in pages.dropFirst() {
            guard let index = verses.firstIndex(where: { $0.location == page.range.location }) else { continue }
            #expect(index % 4 == 0, "страница начинается со строки \(index % 4 + 1) строфы")
        }
        // Обычная вёрстка строфы не держит.
        let ordinary = Self.poem(.ordinary)
        #expect(!ordinary.breaks.contains { $0.keepWithNext })
    }

    // MARK: - Капитель и OpenType

    @Test("Капитель из CSS книги: font-variant разбирается и набирается капителью")
    func bookSmallCaps() throws {
        let body = XMLReader.parse(
            "<html><body><p>Текст и <span class=\"sc\">Капитель Здесь</span> дальше.</p><p class=\"all\">NASA и ООН</p></body></html>"
        ).firstDescendant(named: "body")!
        let node = XHTMLNodeBuilder.build(
            body, filePath: "OEBPS/ch.xhtml",
            styles: StyleSheet(css: ".sc { font-variant: small-caps } .all { font-variant-caps: all-small-caps }")
        )
        let chapter = AttributedBuilder(settings: Self.settings(.typographic)).build(.init(
            node: node, spineIndex: 0, columnWidth: Self.column.width, columnHeight: Self.column.height, bookLanguage: "ru"
        ))
        let string = chapter.attributed.string as NSString
        let fontKey = NSAttributedString.Key(kCTFontAttributeName as String)
        func features(of font: CTFont) -> [[String: Any]] {
            (CTFontDescriptorCopyAttribute(CTFontCopyFontDescriptor(font), kCTFontFeatureSettingsAttribute) as? [[String: Any]]) ?? []
        }
        func isSmallCaps(_ index: Int) -> Bool {
            guard index != NSNotFound, index < chapter.attributed.length else { return false }
            if chapter.attributed.attribute(smallCapsAttributeName, at: index, effectiveRange: nil) != nil { return true }
            let font = chapter.attributed.attribute(fontKey, at: index, effectiveRange: nil) as! CTFont
            return features(of: font).contains { ($0[kCTFontOpenTypeFeatureTag as String] as? String) == "smcp" }
        }
        let caps = string.range(of: "Ка")
        #expect(caps.location != NSNotFound, "\(string)")
        let lower = caps.location + 1
        #expect(isSmallCaps(lower), "строчные внутри span.sc — капителью")
        #expect(!isSmallCaps(string.range(of: "Те").location))
        let all = string.range(of: "NASA")
        #expect(isSmallCaps(all.location), "all-small-caps — и прописные")
        // Обычная вёрстка книжную капитель не набирает.
        let plain = AttributedBuilder(settings: Self.settings(.ordinary)).build(.init(
            node: node, spineIndex: 0, columnWidth: Self.column.width, columnHeight: Self.column.height, bookLanguage: "ru"
        ))
        #expect(plain.attributed.attribute(smallCapsAttributeName, at: caps.location, effectiveRange: nil) == nil)
    }

    @Test("Старостильные цифры и лигатуры — атрибутами строки")
    func openType() {
        var settings = Self.settings(.typographic)
        settings.oldstyleFigures = true
        settings.ligatures = .none
        let node = DocumentNode.block(.section(id: nil), attrs: NodeAttributes(), children: [
            .block(.paragraph, attrs: NodeAttributes(), children: [.text("В 1812 году fine")]),
        ])
        let chapter = AttributedBuilder(settings: settings).build(.init(
            node: node, spineIndex: 0, columnWidth: Self.column.width, columnHeight: Self.column.height, bookLanguage: "ru"
        ))
        let digits = (chapter.attributed.string as NSString).range(of: "1812").location
        let font = chapter.attributed.attribute(NSAttributedString.Key(kCTFontAttributeName as String), at: digits, effectiveRange: nil) as! CTFont
        // Шрифт с фичей — другой объект, если шрифт её умеет и по умолчанию цифры у него
        // не строчные (у Georgia они строчные и так): ищем такой среди системных.
        let candidates = ["Hoefler Text", "Palatino", "Baskerville", "Charter", "Times New Roman", "Avenir Next", "Gill Sans"]
        let changed = candidates.contains { name in
            let original = CTFontCreateWithName(name as CFString, 19, nil)
            return !CFEqual(OpenTypeFeatures.font(original, oldstyleFigures: true), original)
        }
        #expect(changed, "ни один из шрифтов не принял фичу строчных цифр")
        let same = CTFontCreateWithName("Georgia" as CFString, 19, nil)
        #expect(OpenTypeFeatures.font(same, oldstyleFigures: false) === same)
        let ligature = chapter.attributed.attribute(NSAttributedString.Key(kCTLigatureAttributeName as String), at: digits, effectiveRange: nil)
        #expect((ligature as? Int) == 0)
    }
}
