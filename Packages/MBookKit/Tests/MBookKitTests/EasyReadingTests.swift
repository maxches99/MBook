import CoreGraphics
import CoreText
import Foundation
import MBookDomain
@testable import MBookTypeset
import Testing

/// Режим чтения для дислексии и слабого зрения (ADR-112): интервалы, цветные строки,
/// «Лёгкое чтение» и шрифты из комплекта.
struct EasyReadingTests {
    static let column = CGSize(width: 320, height: 520)
    static let kernKey = NSAttributedString.Key(kCTKernAttributeName as String)
    static let fontKey = NSAttributedString.Key(kCTFontAttributeName as String)

    /// Глава длиннее 10 240 знаков — на такой CoreText по умолчанию не учитывает `kern`
    /// при разбиении (см. `makeFramesetter`).
    static func chapter(_ settings: ReaderSettings, paragraphs: Int = 60) -> TypesetChapter {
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
        return AttributedBuilder(settings: settings).build(.init(
            node: .block(.section(id: nil), attrs: NodeAttributes(), children: children), spineIndex: 0,
            columnWidth: column.width, columnHeight: column.height, bookLanguage: "ru"
        ))
    }

    static func spaced(_ mode: Typesetting, letter: Double = 0.06, word: Double = 0.16) -> ReaderSettings {
        var settings = ReaderSettings()
        settings.typesetting = mode
        settings.letterSpacing = letter
        settings.wordSpacing = word
        return settings
    }

    // MARK: - Интервалы

    /// Ширина куска строки со всеми его атрибутами — с `kern` и шрифтом пробела.
    static func width(_ string: NSAttributedString, _ range: NSRange? = nil) -> CGFloat {
        let piece = range.map { string.attributedSubstring(from: $0) } ?? string
        return CGFloat(CTLineGetTypographicBounds(CTLineCreateWithAttributedString(piece), nil, nil, nil))
    }

    @Test("Межбуквенный — по кеглю куска; мягкий перенос и ударение ширины не получают")
    func letterSpacing() {
        let font = CTFontCreateWithName("Georgia" as CFString, 20, nil)
        func spaced(_ text: String) -> NSAttributedString {
            let string = NSMutableAttributedString(string: text, attributes: [Self.fontKey: font])
            TextSpacing.apply(to: string, letter: 0.1, word: 0)
            return string
        }
        func plain(_ text: String) -> NSAttributedString { NSAttributedString(string: text, attributes: [Self.fontKey: font]) }
        // Каждой букве — 0,1 кегля 20, то есть 2 точки.
        #expect(abs(Self.width(spaced("мама")) - Self.width(plain("мама")) - 8) < 0.01)
        // Мягкий перенос ширины не получает: слово с ним и без него одной ширины.
        #expect(abs(Self.width(spaced("ма\u{AD}ма")) - Self.width(spaced("мама"))) < 0.01)
        // Ударение (ADR-105) — тоже: «до́м» шире «дом» ровно настолько же, насколько без интервала.
        let stress = Self.width(plain("до\u{301}м")) - Self.width(plain("дом"))
        #expect(abs(Self.width(spaced("до\u{301}м")) - Self.width(spaced("дом")) - stress) < 0.01)
        // Весь абзац — один кусок `kern`: без дробления (оно дорого типсеттеру).
        let string = spaced("ма\u{AD}ма до\u{301}м")
        var pieces = 0
        string.enumerateAttribute(Self.kernKey, in: NSRange(location: 0, length: string.length)) { _, _, _ in pieces += 1 }
        #expect(pieces == 1)
    }

    @Test("Межсловный — пробел шире на долю кегля своего куска; уже стоящий kern сохраняется")
    func wordSpacing() {
        let small = CTFontCreateWithName("Georgia" as CFString, 10, nil)
        let large = CTFontCreateWithName("Georgia" as CFString, 20, nil)
        let plain = NSMutableAttributedString(string: "аб вг де", attributes: [Self.fontKey: small])
        plain.addAttribute(Self.fontKey, value: large, range: NSRange(location: 5, length: 3))
        plain.addAttribute(Self.kernKey, value: 2.0, range: NSRange(location: 7, length: 1))
        let spaced = NSMutableAttributedString(attributedString: plain)
        TextSpacing.apply(to: spaced, letter: 0.1, word: 0.2)
        func grown(_ index: Int) -> CGFloat {
            let range = NSRange(location: index, length: 1)
            return Self.width(spaced, range) - Self.width(plain, range)
        }
        #expect(abs(grown(2) - 3) < 0.01, "пробел мелкого куска: 0,1 + 0,2 кегля 10")
        #expect(abs(grown(5) - 6) < 0.01, "пробел крупного куска: 0,1 + 0,2 кегля 20")
        #expect(abs(grown(3) - 1) < 0.01, "буква мелкого куска")
        #expect(abs(grown(7) - 2) < 0.01, "к уже стоящему kern — добавка")
    }

    @Test("Без интервалов строка главы та же, что и до настройки")
    func noSpacingNoKern() {
        let chapter = Self.chapter(ReaderSettings(), paragraphs: 3)
        var kerned = false
        chapter.attributed.enumerateAttribute(Self.kernKey, in: NSRange(location: 0, length: chapter.length)) { value, _, _ in
            if value != nil { kerned = true }
        }
        #expect(!kerned)
        #expect(!chapter.spaced)
    }

    @Test("С интервалами строки не шире колонки, страницы без дыр, разрывы по плану",
          arguments: [Typesetting.ordinary, .typographic], [true, false])
    func spacedLayout(mode: Typesetting, justified: Bool) {
        var settings = Self.spaced(mode)
        settings.justified = justified
        // Висячая пунктуация выносит знаки за край нарочно — меряем без неё.
        settings.hangingPunctuation = false
        let chapter = Self.chapter(settings)
        #expect(chapter.spaced)
        #expect(chapter.length > 10_240)
        let pages = Paginator().paginate(chapter, columnSize: Self.column)
        var expected = 0
        for page in pages {
            #expect(page.range.location == expected)
            expected = NSMaxRange(page.range)
        }
        #expect(expected == chapter.length)
        for page in pages.prefix(4) + pages.suffix(2) {
            let layout = PageLayout(page: page, chapter: chapter, columnSize: Self.column)
            for (index, line) in layout.lines.enumerated() {
                let right = layout.origins[index].x + CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
                    - CGFloat(CTLineGetTrailingWhitespaceWidth(line))
                // Последней букве строки тоже достаётся интервал — край может уйти на него.
                #expect(right <= Self.column.width + 0.06 * 19 + 0.01, "строка шире колонки: \(right) \((chapter.attributed.string as NSString).substring(with: NSRange(location: CTLineGetStringRange(line).location, length: CTLineGetStringRange(line).length)).debugDescription)")
            }
        }
        if mode == .typographic, justified {
            let metrics = TypographyMetrics.measure(chapter: chapter, pages: pages, columnSize: Self.column)
            #expect(metrics.mismatches == 0, "CoreText разорвал строки не там, где выбрал Кнут — Пласс")
            #expect(metrics.typographicParagraphs > 50)
        }
        // Шире буквы — больше страниц.
        var plain = settings
        plain.letterSpacing = 0
        plain.wordSpacing = 0
        let before = Paginator().paginate(Self.chapter(plain), columnSize: Self.column)
        #expect(pages.count > before.count)
    }

    @Test("Ключ кэша: интервалы входят, цветные строки — нет; без интервалов ключ прежний")
    func signature() {
        let base = ReaderSettings()
        let key = base.layoutSignature(columnSize: Self.column)
        #expect(!key.contains("ls") && !key.contains("ws"))
        var letter = base
        letter.letterSpacing = 0.05
        var word = base
        word.wordSpacing = 0.08
        var both = letter
        both.wordSpacing = 0.08
        let keys = Set([base, letter, word, both].map { $0.layoutSignature(columnSize: Self.column) })
        #expect(keys.count == 4)
        #expect(letter.layout != base.layout && word.layout != base.layout)

        var tinted = base
        tinted.lineGradient = true
        #expect(tinted.layoutSignature(columnSize: Self.column) == key)
        #expect(tinted.layout == base.layout, "цвет строк — только перерисовка")
    }

    @Test("Интервалы ограничены пределами WCAG")
    func clamps() {
        let settings = ReaderSettings(letterSpacing: 1, wordSpacing: -1)
        #expect(settings.letterSpacing == 0.12)
        #expect(settings.wordSpacing == 0)
    }

    // MARK: - Цветные строки

    @Test("Конец строки и начало следующей — один оттенок, первая начинается цветом текста",
          arguments: ReaderTheme.allCases)
    func continuity(theme: ReaderTheme) {
        #expect(LineTint.colors(line: 0, theme: theme).start == theme.foreground)
        for line in 0..<12 {
            let end = LineTint.color(line: line, fraction: 1, theme: theme)
            let next = LineTint.color(line: line + 1, fraction: 0, theme: theme)
            #expect(LineTint.contrast(end, next) < 1.0001, "строка \(line)")
            #expect(LineTint.colors(line: line, theme: theme).start != LineTint.colors(line: line, theme: theme).end)
        }
    }

    @Test("Контраст к фону во всех темах — не ниже 7:1 по всей строке", arguments: ReaderTheme.allCases)
    func contrast(theme: ReaderTheme) {
        for line in 0..<4 {
            for step in 0...10 {
                let color = LineTint.color(line: line, fraction: CGFloat(step) / 10, theme: theme)
                let ratio = LineTint.contrast(color, theme.background)
                #expect(ratio >= 7, "\(theme) строка \(line), \(step * 10) %: \(ratio)")
            }
        }
    }

    @Test("Цветные строки красят при отрисовке, без них страница одного цвета")
    func rendering() {
        let chapter = Self.chapter(ReaderSettings(), paragraphs: 6)
        let page = Paginator().paginate(chapter, columnSize: Self.column)[0]
        let layout = PageLayout(page: page, chapter: chapter, columnSize: Self.column)
        func colored(_ tint: Bool) -> Int {
            let width = Int(Self.column.width)
            let height = Int(Self.column.height)
            let context = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )!
            context.setFillColor(ReaderTheme.light.background)
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            context.textMatrix = .identity
            PageRenderer().draw(layout: layout, chapter: chapter, in: context, theme: .light, images: [:], lineTint: tint)
            let pixels = context.data!.bindMemory(to: UInt8.self, capacity: width * height * 4)
            var count = 0
            for index in 0..<(width * height) {
                let r = Int(pixels[index * 4])
                let b = Int(pixels[index * 4 + 2])
                if abs(r - b) > 40 { count += 1 }
            }
            return count
        }
        #expect(colored(false) == 0)
        #expect(colored(true) > 500)
    }

    // MARK: - «Лёгкое чтение»

    static func custom() -> ReaderSettings {
        var settings = ReaderSettings()
        settings.fontFamily = "Palatino"
        settings.bookFonts = false
        settings.fontSize = 17
        settings.lineHeightMultiple = 1.3
        settings.justified = true
        settings.hyphenation = true
        return settings
    }

    @Test("Включение ставит пресет, выключение возвращает прежнее целиком")
    func roundTrip() {
        let before = Self.custom()
        let easy = before.withEasyReading(font: "Verdana")
        #expect(easy.isEasyReading)
        #expect(easy.fontFamily == "Verdana" && !easy.bookFonts)
        #expect(easy.fontSize == EasyReading.minimumFontSize && easy.lineHeightMultiple == EasyReading.minimumLineHeight)
        #expect(easy.letterSpacing == EasyReading.letterSpacing && easy.wordSpacing == EasyReading.wordSpacing)
        #expect(!easy.justified && !easy.hyphenation && easy.lineGradient)
        #expect(easy.layoutSignature(columnSize: Self.column) != before.layoutSignature(columnSize: Self.column))
        #expect(easy.withoutEasyReading() == before)
        #expect(easy.togglingEasyReading() == before)
        #expect(easy.withEasyReading(font: "Georgia") == easy, "повторное включение не перетирает возврат")
    }

    @Test("Крупный кегль читателя пресет не уменьшает")
    func keepsLarger() {
        var big = Self.custom()
        big.fontSize = 28
        big.lineHeightMultiple = 1.9
        let easy = big.withEasyReading(font: "Verdana")
        #expect(easy.fontSize == 28 && easy.lineHeightMultiple == 1.9)
        #expect(easy.withoutEasyReading() == big)
    }

    @Test("Своя правка в режиме переживает выключение, остальное возвращается")
    func userEditSurvives() {
        let before = Self.custom()
        var easy = before.withEasyReading(font: "Verdana")
        easy.fontSize = 25
        easy.lineGradient = false
        easy.theme = .dark
        let back = easy.withoutEasyReading()
        #expect(back.fontSize == 25)
        #expect(!back.lineGradient)
        #expect(back.theme == .dark)
        #expect(back.fontFamily == "Palatino" && back.justified && back.hyphenation)
        #expect(back.letterSpacing == 0 && back.lineHeightMultiple == 1.3)
        #expect(!back.isEasyReading)
    }

    @Test("Возврат хранится с настройками; старые настройки без новых ключей читаются")
    func coding() throws {
        let easy = Self.custom().withEasyReading(font: "Verdana")
        let decoded = try JSONDecoder().decode(ReaderSettings.self, from: JSONEncoder().encode(easy))
        #expect(decoded == easy)
        #expect(decoded.withoutEasyReading() == Self.custom())

        var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(ReaderSettings())) as! [String: Any]
        for key in ["letterSpacing", "wordSpacing", "lineGradient", "easyReading"] { json.removeValue(forKey: key) }
        let old = try JSONDecoder().decode(ReaderSettings.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(old == ReaderSettings())
    }

    @Test("Именованный пресет выключает режим")
    func namedPreset() {
        let easy = Self.custom().withEasyReading(font: "Verdana")
        let applied = easy.applying(easy)
        #expect(!applied.isEasyReading)
        #expect(applied.fontFamily == "Verdana")
    }

    // MARK: - Шрифты из комплекта

    @Test("Пустой комплект: пресет берёт Verdana, запасного шрифта не нужно")
    func emptyBundle() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("bundled-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fonts = BundledFonts(directory: directory)
        #expect(fonts.families.isEmpty)
        #expect(fonts.preferredFamily == nil)
        #expect(fonts.fallbackFamily(for: "Verdana") == nil)
    }

    @Test("Комплект: семейства из файлов, кириллица — по таблице символов, без неё — запасной шрифт")
    func bundleCoverage() throws {
        let supplemental = URL(fileURLWithPath: "/System/Library/Fonts/Supplemental")
        let cyrillic = supplemental.appendingPathComponent("Verdana.ttf")
        let latin = supplemental.appendingPathComponent("Zapfino.ttf")
        guard FileManager.default.fileExists(atPath: cyrillic.path), FileManager.default.fileExists(atPath: latin.path) else { return }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("bundled-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.copyItem(at: cyrillic, to: directory.appendingPathComponent("Verdana.ttf"))
        try FileManager.default.copyItem(at: latin, to: directory.appendingPathComponent("Zapfino.ttf"))
        try Data("не шрифт".utf8).write(to: directory.appendingPathComponent("FONTS.txt"))
        let fonts = BundledFonts(directory: directory)
        #expect(Set(fonts.families) == ["Verdana", "Zapfino"])
        #expect(fonts.coversCyrillic("Verdana") == true)
        #expect(fonts.coversCyrillic("Zapfino") == false)
        #expect(fonts.preferredFamily == "Verdana", "с кириллицей — впереди")
        #expect(fonts.fallbackFamily(for: "Zapfino") == "Verdana")
        #expect(fonts.fallbackFamily(for: "Verdana") == nil)
    }
}
