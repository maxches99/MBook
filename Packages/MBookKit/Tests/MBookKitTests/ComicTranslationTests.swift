import CoreGraphics
import CoreText
import Foundation
import ImageIO
@testable import MBookReader
import Testing
import UniformTypeIdentifiers

@Suite("Перевод манги и комиксов: реплики, подгонка, кэш")
struct ComicTranslationTests {
    // MARK: - Группировка

    /// Строка в долях страницы по точкам страницы `width × height`.
    static func line(_ text: String, x: Double, y: Double, w: Double, h: Double,
                     page: CGSize = CGSize(width: 1000, height: 1500)) -> ComicTextLine {
        ComicTextLine(text: text, rect: CGRect(x: x / page.width, y: y / page.height, width: w / page.width, height: h / page.height))
    }

    static let aspect = 1000.0 / 1500.0

    @Test("строки облачка сливаются, далёкое облачко — отдельно, перенос через дефис склеен")
    func groupsBubbles() {
        let lines = [
            Self.line("WHERE DID", x: 120, y: 100, w: 200, h: 30),
            Self.line("YOU GO, my", x: 110, y: 136, w: 220, h: 30),
            Self.line("won-", x: 150, y: 172, w: 90, h: 30),
            Self.line("derful friend?", x: 120, y: 208, w: 210, h: 30),
            Self.line("Home.", x: 700, y: 900, w: 120, h: 30),
        ]
        let blocks = ComicBubbleGrouper.group(lines, aspect: Self.aspect, rightToLeft: false)
        #expect(blocks.count == 2)
        #expect(blocks[0].text == "WHERE DID YOU GO, my wonderful friend?")
        #expect(blocks[0].lines.count == 4)
        #expect(!blocks[0].vertical)
        #expect(blocks[1].text == "Home.")
        #expect(blocks.map(\.id) == [0, 1])
    }

    @Test("вертикальные столбцы японского — одна реплика, столбцы справа налево, без пробелов")
    func groupsVerticalColumns() {
        let lines = [
            Self.line("いるんですか", x: 540, y: 200, w: 40, h: 240),
            Self.line("どうしてここに", x: 600, y: 180, w: 40, h: 280),
        ]
        let blocks = ComicBubbleGrouper.group(lines, aspect: Self.aspect, rightToLeft: true)
        #expect(blocks.count == 1)
        #expect(blocks[0].vertical)
        #expect(blocks[0].text == "どうしてここにいるんですか")
        // Размер знака — ширина столбца.
        #expect(abs(blocks[0].glyphSize - 40.0 / 1500.0) < 0.002)
    }

    @Test("отдельные иероглифы друг под другом собираются в столбец")
    func groupsSingleGlyphs() {
        let lines = (0..<4).map { index in
            Self.line(["ど", "う", "し", "て"][index], x: 600, y: 200 + Double(index) * 44, w: 40, h: 40)
        }
        let blocks = ComicBubbleGrouper.group(lines, aspect: Self.aspect, rightToLeft: true)
        #expect(blocks.count == 1)
        #expect(blocks[0].vertical)
        #expect(blocks[0].text == "どうして")
    }

    @Test("порядок реплик: полоса сверху вниз, у манги — справа налево")
    func readingOrder() {
        let lines = [
            Self.line("left side", x: 100, y: 100, w: 200, h: 30),
            Self.line("right side", x: 650, y: 110, w: 200, h: 30),
            Self.line("bottom text", x: 400, y: 900, w: 200, h: 30),
        ]
        let western = ComicBubbleGrouper.group(lines, aspect: Self.aspect, rightToLeft: false).map(\.text)
        let manga = ComicBubbleGrouper.group(lines, aspect: Self.aspect, rightToLeft: true).map(\.text)
        #expect(western == ["left side", "right side", "bottom text"])
        #expect(manga == ["right side", "left side", "bottom text"])
    }

    @Test("крупный звук рядом с репликой — отдельно; номер страницы и «!!» — шум")
    func separatesSizesAndNoise() {
        let lines = [
            Self.line("I told you", x: 100, y: 100, w: 200, h: 30),
            Self.line("BOOM", x: 100, y: 140, w: 300, h: 90),
            Self.line("12", x: 480, y: 1450, w: 30, h: 20),
            Self.line("!!", x: 700, y: 400, w: 30, h: 40),
            ComicTextLine(text: "ghost", rect: CGRect(x: 0.5, y: 0.5, width: 0.1, height: 0.02), confidence: 0.1),
        ]
        let blocks = ComicBubbleGrouper.group(lines, aspect: Self.aspect, rightToLeft: false)
        #expect(blocks.map(\.text).sorted() == ["BOOM", "I told you"])
    }

    @Test("текст реплики: японский без пробелов, перенос склеивается только перед строчной")
    func joinsText() {
        #expect(ComicBubbleGrouper.join(["こんにちは", "元気？"], vertical: false) == "こんにちは元気？")
        #expect(ComicBubbleGrouper.join(["well-", "known"], vertical: false) == "wellknown")
        #expect(ComicBubbleGrouper.join(["X-", "Men"], vertical: false) == "X- Men")
        #expect(ComicBubbleGrouper.join(["안녕", "하세요"], vertical: false) == "안녕하세요")
    }

    @Test("рамка перевода: запас вокруг строк, узкий столбец расширяется")
    func textBox() {
        let horizontal = ComicTextBlock(id: 0, rect: CGRect(x: 0.2, y: 0.2, width: 0.3, height: 0.05), lines: [],
                                        text: "a", vertical: false, glyphSize: 0.02)
        let box = horizontal.textBox(aspect: Self.aspect)
        #expect(box.contains(horizontal.rect))
        #expect(box.width < 0.36)
        let vertical = ComicTextBlock(id: 0, rect: CGRect(x: 0.6, y: 0.1, width: 0.06, height: 0.2), lines: [],
                                      text: "あ", vertical: true, glyphSize: 0.027)
        let wide = vertical.textBox(aspect: Self.aspect)
        #expect(wide.width > vertical.rect.width * 1.8)
        #expect(abs(wide.midX - vertical.rect.midX) < 0.001)
        #expect(wide.maxX <= 1 && wide.minX >= 0)
    }

    // MARK: - Фон

    static func pixels(width: Int, height: Int, fill: (Int, Int) -> UInt8) -> ComicBubblePainter.Pixels {
        var bytes = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let value = fill(x, y)
                let offset = (y * width + x) * 4
                bytes[offset] = value
                bytes[offset + 1] = value
                bytes[offset + 2] = value
            }
        }
        return ComicBubblePainter.Pixels(width: width, height: height, bytes: bytes)
    }

    @Test("фон облачка — белый и ровный, хотя строки чёрные; по рисунку — неровный")
    func paintsBackground() throws {
        // Страница 200 × 300: серый фон, белое облачко 40…160 × 40…120, чёрные строки.
        let bubble = Self.pixels(width: 200, height: 300) { x, y in
            if (60..<140).contains(x), (60..<70).contains(y) || (80..<90).contains(y) { return 0 }
            if (40..<160).contains(x), (40..<120).contains(y) { return 255 }
            return 128
        }
        let block = ComicTextBlock(id: 0, rect: CGRect(x: 60.0 / 200, y: 60.0 / 300, width: 80.0 / 200, height: 30.0 / 300),
                                   lines: [CGRect(x: 0.3, y: 0.2, width: 0.4, height: 10.0 / 300),
                                           CGRect(x: 0.3, y: 80.0 / 300, width: 0.4, height: 10.0 / 300)],
                                   text: "hi", vertical: false, glyphSize: 10.0 / 300)
        let (color, uniform) = ComicBubblePainter.paint(block, aspect: 200.0 / 300, pixels: bubble)
        #expect(color.luminance > 0.95)
        #expect(uniform)
        #expect(color.ink.luminance < 0.2)
        // Нутро облачка: раздвинулось до его краёв (40…160 × 40…120), но не за них.
        let area = try #require(ComicBubblePainter.area(of: block, background: color, aspect: 200.0 / 300, pixels: bubble))
        #expect(area.contains(block.rect))
        #expect(area.minX >= 40.0 / 200 - 0.001 && area.maxX <= 160.0 / 200 + 0.001)
        #expect(area.minY >= 40.0 / 300 - 0.001 && area.maxY <= 120.0 / 300 + 0.001)
        #expect(area.width > block.rect.width + 0.1)
        var inBubble = block
        inBubble.area = area
        #expect(inBubble.textBox(aspect: 200.0 / 300).contains(area))

        // Шахматка вместо облачка — рисунок.
        let art = Self.pixels(width: 200, height: 300) { x, y in ((x / 3 + y / 3) % 2 == 0) ? 20 : 230 }
        let (_, artUniform) = ComicBubblePainter.paint(block, aspect: 200.0 / 300, pixels: art)
        #expect(!artUniform)

        // Тёмная плашка — светлые буквы.
        #expect(ComicColor(gray: 0.1).ink.luminance > 0.9)
    }

    // MARK: - Подгонка

    /// Моноширинный замер: знак — полкегля в ширину, строка — 1,2 кегля, перенос по словам.
    static func monoMeasure(_ text: String, _ font: CGFloat, _ width: CGFloat) -> (size: CGSize, longestWord: CGFloat) {
        let charWidth = font * 0.5
        var lines = 1
        var current: CGFloat = 0
        var longest: CGFloat = 0
        for word in text.split(separator: " ") {
            let wordWidth = CGFloat(word.count) * charWidth
            longest = max(longest, wordWidth)
            let needed = current == 0 ? wordWidth : current + charWidth + wordWidth
            if needed > width, current > 0 {
                lines += 1
                current = wordWidth
            } else {
                current = needed
            }
        }
        return (CGSize(width: width, height: CGFloat(lines) * font * 1.2), longest)
    }

    @Test("короткий текст — кегль оригинала, длинный — мельче, но помещается")
    func fitsText() {
        let short = ComicTextFitter.fit("Hi", in: CGSize(width: 100, height: 60), maxFont: 20, measure: Self.monoMeasure)
        #expect(short == ComicTextFitter.Fit(fontSize: 20, fits: true))

        let text = "Where did you go yesterday evening my friend"
        let room = CGSize(width: 100, height: 80)
        let fit = ComicTextFitter.fit(text, in: room, maxFont: 20, measure: Self.monoMeasure)
        #expect(fit.fits)
        #expect(fit.fontSize < 20 && fit.fontSize >= 6)
        #expect(Self.monoMeasure(text, fit.fontSize, room.width).size.height <= room.height)
        // На четверть пункта крупнее — уже не влезает.
        let bigger = Self.monoMeasure(text, fit.fontSize + 0.5, room.width)
        #expect(bigger.size.height > room.height || bigger.longestWord > room.width)
    }

    @Test("длинное слово уменьшает кегль; не влезает и при самом мелком — мелкий и «не поместилось»")
    func fitsLongWords() {
        let word = ComicTextFitter.fit("Supercalifragilistic", in: CGSize(width: 60, height: 200), maxFont: 20, measure: Self.monoMeasure)
        #expect(word.fits)
        #expect(CGFloat(20) * word.fontSize * 0.5 <= 60.5)
        let tight = ComicTextFitter.fit(String(repeating: "word ", count: 80), in: CGSize(width: 40, height: 20),
                                        maxFont: 14, minFont: 6, measure: Self.monoMeasure)
        #expect(tight == ComicTextFitter.Fit(fontSize: 6, fits: false))
    }

    @Test("замер Core Text: крупнее кегль — выше текст; японский переносится где угодно")
    func coreTextMeasure() {
        let small = ComicTextFitter.coreTextMeasure("Where did you go yesterday?", 10, 80)
        let large = ComicTextFitter.coreTextMeasure("Where did you go yesterday?", 20, 80)
        #expect(large.size.height > small.size.height)
        #expect(large.longestWord > small.longestWord)
        #expect(ComicTextFitter.coreTextMeasure("どうしてここにいるんですか", 20, 40).longestWord == 0)
        let fit = ComicTextFitter.fit("Where did you go yesterday?", in: CGSize(width: 80, height: 60), maxFont: 30)
        #expect(fit.fits)
        #expect(ComicTextFitter.coreTextMeasure("Where did you go yesterday?", fit.fontSize, 80).size.height <= 60.5)
    }

    // MARK: - Языки

    @Test("язык книги → язык перевода и распознавания")
    func languages() {
        #expect(ComicTranslationLanguages.source(of: "jpn") == "ja")
        #expect(ComicTranslationLanguages.source(of: "ja-JP") == "ja")
        #expect(ComicTranslationLanguages.source(of: "zh") == "zh-Hans")
        #expect(ComicTranslationLanguages.source(of: "zh_TW") == "zh-Hant")
        #expect(ComicTranslationLanguages.source(of: "kor") == "ko")
        #expect(ComicTranslationLanguages.source(of: "") == nil)
        #expect(ComicTranslationLanguages.source(of: "klingon") == nil)
        #expect(ComicTranslationLanguages.recognition(for: "ja") == ["ja-JP", "en-US"])
        #expect(ComicTranslationLanguages.recognition(for: "en") == ["en-US"])
        #expect(ComicTranslationLanguages.recognition(for: nil).isEmpty)
        #expect(ComicTranslationLanguages.key("../x") == "x")
        #expect(ComicTranslationLanguages.key(nil) == "auto")
    }

    @Test("порядок работы: экран, следующая, предыдущая, через одну; края книги")
    func workOrder() {
        #expect(ComicTranslationController.order(visible: [5], pageCount: 20) == [5, 6, 4, 7])
        #expect(ComicTranslationController.order(visible: [4, 5], pageCount: 20) == [4, 5, 6, 3, 7])
        #expect(ComicTranslationController.order(visible: [0], pageCount: 1) == [0])
        #expect(ComicTranslationController.order(visible: [19], pageCount: 20) == [19, 18])
    }

    // MARK: - Кэш

    final class CountingRecognizer: ComicTextRecognizer, @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        var lines: [ComicTextLine]

        init(lines: [ComicTextLine]) { self.lines = lines }

        var calls: Int { lock.withLock { count } }

        func recognize(_ image: CGImage, languages: [String]) async throws -> [ComicTextLine] {
            lock.withLock { count += 1 }
            return lines
        }
    }

    final class Calls: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [[String]] = []
        func add(_ texts: [String]) { lock.withLock { items.append(texts) } }
        var all: [[String]] { lock.withLock { items } }
    }

    static func pngPage(width: Int = 300, height: Int = 450) -> Data {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let data = NSMutableData()
        let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        CGImageDestinationFinalize(destination)
        return data as Data
    }

    static func tempRoot() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("comic-text-\(UUID().uuidString)")
    }

    static let twoBubbles = [
        line("Hello there", x: 100, y: 100, w: 200, h: 30),
        line("Goodbye", x: 600, y: 900, w: 150, h: 30),
    ]

    @Test("распознаётся один раз, второй раз — из памяти и с диска; пустая страница тоже помнится")
    func cachesText() async throws {
        let root = Self.tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let recognizer = CountingRecognizer(lines: Self.twoBubbles)
        let page = Self.pngPage()
        let cache = ComicTranslationCache(root: root, recognizer: recognizer, available: { nil })
        let first = try #require(await cache.text(book: "book", page: 3, source: "en", rightToLeft: false) { page })
        #expect(first.blocks.map(\.text) == ["Hello there", "Goodbye"])
        #expect(first.imageSize == CGSize(width: 300, height: 450))
        _ = await cache.text(book: "book", page: 3, source: "en", rightToLeft: false) { page }
        #expect(recognizer.calls == 1)

        let again = ComicTranslationCache(root: root, recognizer: recognizer, available: { nil })
        let stored = await again.text(book: "book", page: 3, source: "en", rightToLeft: false) { page }
        #expect(stored == first)
        #expect(recognizer.calls == 1)
        // Другое направление чтения — другой порядок, распознаётся заново.
        _ = await again.text(book: "book", page: 3, source: "en", rightToLeft: true) { page }
        #expect(recognizer.calls == 2)

        recognizer.lines = []
        let empty = await again.text(book: "book", page: 4, source: "en", rightToLeft: false) { page }
        #expect(empty?.blocks.isEmpty == true)
        _ = await again.text(book: "book", page: 4, source: "en", rightToLeft: false) { page }
        #expect(recognizer.calls == 3)
    }

    @Test("мало памяти или нет картинки — не распознаём и не запоминаем")
    func skipsWithoutMemory() async {
        let root = Self.tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let recognizer = CountingRecognizer(lines: Self.twoBubbles)
        let tight = ComicTranslationCache(root: root, recognizer: recognizer, minimumFreeMemory: 100, available: { 10 })
        let page = Self.pngPage()
        #expect(await tight.text(book: "b", page: 0, source: nil, rightToLeft: false) { page } == nil)
        let roomy = ComicTranslationCache(root: root, recognizer: recognizer, available: { nil })
        #expect(await roomy.text(book: "b", page: 0, source: nil, rightToLeft: false) { nil } == nil)
        #expect(recognizer.calls == 0)
        #expect(await roomy.text(book: "b", page: 0, source: nil, rightToLeft: false) { page } != nil)
    }

    @Test("перевод: один раз на пару языков, другой язык — без нового распознавания, недостающее допрашивается")
    func cachesTranslation() async throws {
        let root = Self.tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let recognizer = CountingRecognizer(lines: Self.twoBubbles)
        let cache = ComicTranslationCache(root: root, recognizer: recognizer, available: { nil })
        let page = Self.pngPage()
        let text = try #require(await cache.text(book: "b", page: 0, source: "en", rightToLeft: false) { page })
        let calls = Calls()
        let partial: ComicTranslationCache.Translate = { texts, _, target in
            calls.add(texts)
            // Первый раз переводчик возвращает только одно.
            return calls.all.count == 1 ? ["Hello there": "Привет"] : Dictionary(uniqueKeysWithValues: texts.map { ($0, "[\(target)] \($0)") })
        }
        let first = try await cache.translation(book: "b", page: 0, text: text, source: "en", target: "ru", translate: partial)
        #expect(first.texts == [0: "Привет"])
        let second = try await cache.translation(book: "b", page: 0, text: text, source: "en", target: "ru", translate: partial)
        #expect(second.texts == [0: "Привет", 1: "[ru] Goodbye"])
        #expect(calls.all.last == ["Goodbye"])
        _ = try await cache.translation(book: "b", page: 0, text: text, source: "en", target: "ru", translate: partial)
        #expect(calls.all.count == 2)

        // С диска — без переводчика.
        let fresh = ComicTranslationCache(root: root, recognizer: recognizer, available: { nil })
        let cached = await fresh.cachedTranslation(book: "b", page: 0, source: "en", target: "ru")
        #expect(cached?.texts.count == 2)
        // Другой язык перевода: распознанное то же.
        let german = try await fresh.translation(book: "b", page: 0, text: text, source: "en", target: "de", translate: partial)
        #expect(german.texts[1] == "[de] Goodbye")
        #expect(recognizer.calls == 1)
    }

    @Test("в памяти — не больше лимита, сброс памяти оставляет диск")
    func memoryLimit() async throws {
        let root = Self.tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let recognizer = CountingRecognizer(lines: Self.twoBubbles)
        let cache = ComicTranslationCache(root: root, recognizer: recognizer, memoryLimit: 3, available: { nil })
        let page = Self.pngPage()
        for index in 0..<6 {
            _ = await cache.text(book: "b", page: index, source: "en", rightToLeft: false) { page }
        }
        #expect(await cache.memoryCount == 3)
        await cache.purgeMemory()
        #expect(await cache.memoryCount == 0)
        #expect(await cache.cachedText(book: "b", page: 0, source: "en", rightToLeft: false) != nil)
        #expect(recognizer.calls == 6)
    }

    // MARK: - Контроллер

    @MainActor
    static func controller(root: URL, recognizer: CountingRecognizer, language: String? = "en", calls: Calls = Calls(),
                           defaults: UserDefaults) -> ComicTranslationController {
        let page = pngPage()
        let cache = ComicTranslationCache(root: root, recognizer: recognizer, available: { nil })
        return ComicTranslationController(
            bookKey: "book", bookLanguage: language, pageCount: 5, rightToLeft: false, load: { _ in page }, cache: cache,
            defaults: defaults,
            translate: { texts, _, target in
                calls.add(texts)
                return Dictionary(uniqueKeysWithValues: texts.map { ($0, "\(target):\($0)") })
            }
        )
    }

    @MainActor
    static func waitUntil(_ condition: () -> Bool) async {
        for _ in 0..<200 where !condition() {
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    @Test("включили — страница распознана и переведена, тап возвращает оригинал, долгое нажатие — оба текста")
    @MainActor
    func controllerTranslates() async throws {
        guard ComicTranslationController.isSupported else { return }
        let root = Self.tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = try #require(UserDefaults(suiteName: "comic-translate-\(UUID().uuidString)"))
        defaults.set("ru", forKey: ComicTranslationController.targetKey)
        let calls = Calls()
        let controller = Self.controller(root: root, recognizer: CountingRecognizer(lines: Self.twoBubbles), calls: calls,
                                         defaults: defaults)
        controller.focus(2)
        #expect(controller.status == .off)
        controller.setEnabled(true)
        await Self.waitUntil { controller.shown(page: 2).count == 2 && controller.pages[4]?.translation != nil }
        #expect(controller.status == .ready)
        #expect(controller.shown(page: 2).map(\.text) == ["ru:Hello there", "ru:Goodbye"])
        // Соседние — тоже, в порядке работы.
        #expect(controller.pages.keys.sorted() == [1, 2, 3, 4])

        // Тап по первой реплике (в её рамке) — оригинал, ещё раз — перевод.
        let block = controller.shown(page: 2)[0].block
        let point = CGPoint(x: block.rect.midX, y: block.rect.midY)
        #expect(controller.tap(at: point, page: 2))
        #expect(controller.shown(page: 2)[0].isOriginal)
        #expect(controller.shown(page: 2)[0].text == "Hello there")
        controller.toggle(page: 2, block: 0)
        #expect(!controller.shown(page: 2)[0].isOriginal)
        #expect(!controller.tap(at: CGPoint(x: 0.95, y: 0.02), page: 2))

        #expect(controller.inspect(at: point, page: 2))
        #expect(controller.inspected?.original == "Hello there")
        #expect(controller.inspected?.translation == "ru:Hello there")

        // Выключили — ничего не показывается; выбор помнится у книги.
        controller.setEnabled(false)
        #expect(controller.shown(page: 2).isEmpty)
        #expect(defaults.bool(forKey: ComicTranslationController.enabledKey("book")) == false)
    }

    @Test("другой язык перевода — заново переводится, но не распознаётся")
    @MainActor
    func controllerChangesTarget() async throws {
        guard ComicTranslationController.isSupported else { return }
        let root = Self.tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = try #require(UserDefaults(suiteName: "comic-translate-\(UUID().uuidString)"))
        defaults.set("ru", forKey: ComicTranslationController.targetKey)
        let recognizer = CountingRecognizer(lines: Self.twoBubbles)
        let controller = Self.controller(root: root, recognizer: recognizer, defaults: defaults)
        controller.setEnabled(true)
        controller.focus(0)
        await Self.waitUntil { controller.pages.count == 3 && controller.pages.values.allSatisfy { $0.translation != nil } }
        let recognized = recognizer.calls
        controller.setTarget("de")
        await Self.waitUntil { controller.shown(page: 0).first?.text.hasPrefix("de:") == true }
        #expect(controller.shown(page: 0).first?.text == "de:Hello there")
        #expect(recognizer.calls == recognized)
        #expect(defaults.string(forKey: ComicTranslationController.targetKey) == "de")
    }

    @Test("языки не скачаны или пара не поддерживается — понятное состояние, переводчик не зовётся")
    @MainActor
    func controllerReportsLanguages() async throws {
        guard ComicTranslationController.isSupported else { return }
        let root = Self.tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = try #require(UserDefaults(suiteName: "comic-translate-\(UUID().uuidString)"))
        defaults.set("ru", forKey: ComicTranslationController.targetKey)
        let calls = Calls()
        let controller = Self.controller(root: root, recognizer: CountingRecognizer(lines: Self.twoBubbles), calls: calls,
                                         defaults: defaults)
        controller.checkAvailability = { _, _ in .downloadable }
        controller.setEnabled(true)
        controller.focus(0)
        await Self.waitUntil { controller.status == .needsLanguages(source: "en", target: "ru") }
        #expect(controller.status == .needsLanguages(source: "en", target: "ru"))
        #expect(calls.all.isEmpty)
        #expect(controller.shown(page: 0).isEmpty)

        let other = Self.controller(root: Self.tempRoot(), recognizer: CountingRecognizer(lines: Self.twoBubbles), language: "en",
                                    calls: calls, defaults: defaults)
        other.checkAvailability = { _, _ in .unsupported }
        other.setEnabled(true)
        other.focus(0)
        await Self.waitUntil { other.status == .unsupportedPair(source: "en", target: "ru") }
        #expect(other.status == .unsupportedPair(source: "en", target: "ru"))
        #expect(calls.all.isEmpty)
    }

    @Test("комикс уже на языке перевода и страница без текста")
    @MainActor
    func controllerSameLanguageAndEmpty() async throws {
        guard ComicTranslationController.isSupported else { return }
        let root = Self.tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = try #require(UserDefaults(suiteName: "comic-translate-\(UUID().uuidString)"))
        defaults.set("en", forKey: ComicTranslationController.targetKey)
        let calls = Calls()
        let same = Self.controller(root: root, recognizer: CountingRecognizer(lines: Self.twoBubbles), language: "eng",
                                   calls: calls, defaults: defaults)
        same.setEnabled(true)
        same.focus(0)
        await Self.waitUntil { same.status == .sameLanguage }
        #expect(same.status == .sameLanguage)

        let empty = Self.controller(root: Self.tempRoot(), recognizer: CountingRecognizer(lines: []), calls: calls, defaults: defaults)
        empty.setEnabled(true)
        empty.focus(0)
        await Self.waitUntil { empty.status == .noText }
        #expect(empty.status == .noText)
        #expect(calls.all.isEmpty)
    }

    @Test("ушли далеко — страницы забываются, остаются у экрана")
    @MainActor
    func controllerPrunes() async throws {
        guard ComicTranslationController.isSupported else { return }
        let root = Self.tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = try #require(UserDefaults(suiteName: "comic-translate-\(UUID().uuidString)"))
        defaults.set("ru", forKey: ComicTranslationController.targetKey)
        let page = Self.pngPage()
        let cache = ComicTranslationCache(root: root, recognizer: CountingRecognizer(lines: Self.twoBubbles), available: { nil })
        let controller = ComicTranslationController(
            bookKey: "book", bookLanguage: "en", pageCount: 30, rightToLeft: false, load: { _ in page }, cache: cache,
            defaults: defaults, translate: { texts, _, _ in Dictionary(uniqueKeysWithValues: texts.map { ($0, $0) }) }
        )
        controller.setEnabled(true)
        controller.focus(0)
        await Self.waitUntil { controller.pages.count == 3 }
        controller.focus(20)
        await Self.waitUntil { controller.pages[22]?.translation != nil }
        #expect(controller.pages.keys.allSatisfy { (17...23).contains($0) })
    }

    // MARK: - Синтетическая страница через Vision

    /// Страница с облачками: белые овалы на сером, текст Core Text — горизонтальный
    /// английский и вертикальный японский столбцами.
    static func syntheticPage() -> CGImage {
        let width = 1000, height = 1400
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(gray: 0.78, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        // Core Graphics — начало внизу: верхнее облачко у y ≈ 1000…1300.
        context.fillEllipse(in: CGRect(x: 520, y: 820, width: 400, height: 520))
        context.fillEllipse(in: CGRect(x: 60, y: 120, width: 520, height: 300))

        func draw(_ text: String, in rect: CGRect, fontName: String, size: CGFloat, vertical: Bool) {
            let font = CTFontCreateWithName(fontName as CFString, size, nil)
            var attributes: [NSAttributedString.Key: Any] = [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0, alpha: 1),
            ]
            if vertical { attributes[NSAttributedString.Key(kCTVerticalFormsAttributeName as String)] = true }
            let framesetter = CTFramesetterCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
            let options: CFDictionary? = vertical
                ? [kCTFrameProgressionAttributeName: CTFrameProgression.rightToLeft.rawValue] as CFDictionary : nil
            let frame = CTFramesetterCreateFrame(framesetter, CFRange(), CGPath(rect: rect, transform: nil), options)
            CTFrameDraw(frame, context)
        }
        draw("どうしてここに\nいるんですか", in: CGRect(x: 640, y: 900, width: 180, height: 380),
             fontName: "HiraginoSans-W6", size: 44, vertical: true)
        draw("Where have you\nbeen all night?", in: CGRect(x: 140, y: 190, width: 380, height: 160),
             fontName: "Helvetica-Bold", size: 40, vertical: false)
        return context.makeImage()!
    }

    @Test("синтетическая страница: Vision находит обе реплики, японскую — столбцами; фон белый")
    func syntheticPipeline() async throws {
        guard #available(macOS 15.0, iOS 18.0, *) else { return }
        let image = Self.syntheticPage()
        let page = try #require(await ComicPageReader.read(image: image, source: "ja", rightToLeft: true,
                                                           recognizer: VisionComicRecognizer()))
        #expect(page.blocks.count == 2)
        let japanese = try #require(page.blocks.first { $0.vertical })
        #expect(japanese.text.contains("どうして"))
        #expect(japanese.text.hasSuffix("ですか"))
        #expect(japanese.id == 0)
        #expect(japanese.background.luminance > 0.9)
        #expect(japanese.uniform)
        // Нутро облачка найдено и шире столбцов: перевод встанет по центру облачка.
        let area = try #require(japanese.area)
        #expect(area.width > japanese.rect.width * 1.5)
        let english = try #require(page.blocks.first { !$0.vertical })
        #expect(english.text.lowercased().contains("where have you"))
        #expect(english.text.lowercased().contains("night"))
        #expect(english.background.luminance > 0.9)

        // Язык неизвестен — распознаватель и определение языка справляются сами.
        let auto = try #require(await ComicPageReader.read(image: image, source: nil, rightToLeft: true,
                                                           recognizer: VisionComicRecognizer()))
        #expect(!auto.blocks.isEmpty)
    }
}
