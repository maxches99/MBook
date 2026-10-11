import CoreGraphics
import Foundation
import ImageIO
import MBookDomain
@testable import MBookReader
import Testing
import UniformTypeIdentifiers

@Suite("Комиксы: обрезка полей, развороты, лента, улучшение сканов")
struct ComicViewingTests {
    // MARK: - Синтетические страницы

    /// Повторяемый «шум скана».
    struct Noise {
        var state: UInt64
        mutating func next(_ range: ClosedRange<Int>) -> Int {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return range.lowerBound + Int((state >> 33) % UInt64(range.count))
        }
    }

    /// Страница: поле цвета `paper` с шумом ±`noise`, внутри — рисунок в прямоугольнике
    /// `art` (пиксели): серый фон, тёмные фигуры, рамка. Плюс пылинки на поле.
    static func page(width: Int = 400, height: Int = 600, art: CGRect, paper: UInt8 = 250, noise: Int = 10,
                     specks: Int = 12, seed: UInt64 = 7) -> GrayImage {
        var random = Noise(state: seed)
        var image = GrayImage(width: width, height: height, fill: paper)
        for index in image.pixels.indices {
            image.pixels[index] = UInt8(clamping: Int(paper) + random.next(-noise...noise))
        }
        let x = Int(art.minX), y = Int(art.minY), w = Int(art.width), h = Int(art.height)
        image.fill(x: x, y: y, width: w, height: h, value: 20)
        image.fill(x: x + 3, y: y + 3, width: w - 6, height: h - 6, value: 140)
        image.fill(x: x + w / 4, y: y + h / 3, width: w / 3, height: h / 4, value: 30)
        image.fill(x: x + w / 2, y: y + h / 6, width: w / 4, height: h / 2, value: 200)
        // Пылинки сканера на полях — по одному-два пикселя.
        for _ in 0..<specks {
            let sx = random.next(0...(width - 2)), sy = random.next(0...(height - 2))
            if !art.insetBy(dx: -4, dy: -4).contains(CGPoint(x: sx, y: sy)) {
                image.fill(x: sx, y: sy, width: 2, height: 1, value: paper > 128 ? 30 : 220)
            }
        }
        return image
    }

    /// Найденная обрезка (доли) совпадает с рисунком (пиксели) с точностью `tolerance` пикселей.
    static func close(_ crop: CGRect?, _ art: CGRect, width: Int = 400, height: Int = 600, tolerance: Double = 6) -> Bool {
        guard let crop else { return false }
        let pixels = CGRect(x: crop.minX * Double(width), y: crop.minY * Double(height),
                            width: crop.width * Double(width), height: crop.height * Double(height))
        return abs(pixels.minX - art.minX) <= tolerance && abs(pixels.minY - art.minY) <= tolerance
            && abs(pixels.maxX - art.maxX) <= tolerance && abs(pixels.maxY - art.maxY) <= tolerance
    }

    static func cgImage(_ image: GrayImage) -> CGImage? {
        guard let provider = CGDataProvider(data: Data(image.pixels) as CFData) else { return nil }
        return CGImage(width: image.width, height: image.height, bitsPerComponent: 8, bitsPerPixel: 8,
                       bytesPerRow: image.width, space: CGColorSpaceCreateDeviceGray(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue), provider: provider,
                       decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    static func jpeg(_ image: GrayImage, quality: Double) -> Data? {
        let data = NSMutableData()
        guard let cgImage = cgImage(image),
              let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, cgImage, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }

    // MARK: - Обрезка полей

    @Test("Белые поля разной ширины с шумом и пылью — обрезаются по рисунку")
    func whiteMargins() {
        for art in [CGRect(x: 30, y: 40, width: 340, height: 520), CGRect(x: 12, y: 60, width: 360, height: 500),
                    CGRect(x: 50, y: 20, width: 330, height: 550)] {
            let image = Self.page(art: art)
            let crop = MarginDetector.detect(image)
            #expect(Self.close(crop, art), "\(String(describing: crop)) ≠ \(art)")
        }
    }

    @Test("Чёрная рамка цифрового издания — тоже поле")
    func blackMargins() {
        let art = CGRect(x: 24, y: 36, width: 352, height: 528)
        let image = Self.page(art: art, paper: 8, noise: 6)
        #expect(Self.close(MarginDetector.detect(image), art))
    }

    @Test("Поле с одной стороны (небо у верхнего края) — часть рисунка, не обрезается")
    func oneSidedMargin() {
        // Рисунок в обрез слева, справа и снизу; сверху белое «небо».
        let art = CGRect(x: 0, y: 80, width: 400, height: 520)
        #expect(MarginDetector.detect(Self.page(art: art, noise: 4)) == nil)
    }

    @Test("Узкие поля не обрезаются; почти пустая страница с маленькой картинкой — тоже")
    func narrowAndHugeMargins() {
        let narrow = CGRect(x: 3, y: 4, width: 394, height: 592)
        #expect(MarginDetector.detect(Self.page(art: narrow, specks: 0)) == nil)
        let small = CGRect(x: 140, y: 200, width: 120, height: 160)
        #expect(MarginDetector.detect(Self.page(art: small)) == nil)
    }

    @Test("Картинка в обрез (серые края) — без обрезки")
    func fullBleed() {
        var image = GrayImage(width: 400, height: 600, fill: 128)
        image.fill(x: 100, y: 100, width: 200, height: 300, value: 30)
        #expect(MarginDetector.detect(image) == nil)
    }

    @Test("Через JPEG с сильным сжатием и уменьшение — поля те же")
    func jpegArtifacts() throws {
        let art = CGRect(x: 40, y: 50, width: 320, height: 500)
        let data = try #require(Self.jpeg(Self.page(art: art), quality: 0.3))
        let margins = try #require(MarginDetector.detect(data: data))
        #expect(Self.close(margins.crop, art, tolerance: 8), "\(String(describing: margins.crop))")
    }

    @Test("Кадр на обрезанной странице — в долях обрезки, выходящее прижато")
    func panelMapping() {
        let crop = CGRect(x: 0.1, y: 0.1, width: 0.8, height: 0.8)
        let panel = ComicCrop.map(CGRect(x: 0.1, y: 0.5, width: 0.4, height: 0.4), into: crop)
        #expect(abs(panel.minX - 0) < 1e-9 && abs(panel.minY - 0.5) < 1e-9)
        #expect(abs(panel.width - 0.5) < 1e-9 && abs(panel.height - 0.5) < 1e-9)
        // Кадр с рамкой чуть за обрезкой — по её краю.
        let edge = ComicCrop.map(CGRect(x: 0.05, y: 0.05, width: 0.2, height: 0.2), into: crop)
        #expect(edge.minX >= 0 && edge.minY >= 0)
        #expect(ComicCrop.map(panel, into: nil) == panel)
        #expect(ComicCrop.pixels(CGRect(x: 0.25, y: 0, width: 0.5, height: 1), in: CGSize(width: 400, height: 600))
            == CGRect(x: 100, y: 0, width: 200, height: 600))
    }

    @Test("Кэш полей: разбор один раз, повтор — с диска")
    func marginCache() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("margins-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let art = CGRect(x: 30, y: 40, width: 340, height: 520)
        let data = try #require(ComicPanelsTests.png(Self.page(art: art)))
        let loads = ComicPanelsTests.Counter()
        let make = { ComicPageInfoCache<PageMargins>(name: "M", version: 1, root: root, available: { nil }) { MarginDetector.detect(data: $0) } }
        let cache = make()
        let first = await cache.value(book: "abc", page: 0) { await loads.add(); return data }
        #expect(Self.close(first?.crop, art))
        let reopened = make()
        #expect(await reopened.value(book: "abc", page: 0) { await loads.add(); return data } == first)
        #expect(await reopened.cached(book: "abc", page: 0) == first)
        #expect(await loads.value == 1)
        let starving = ComicPageInfoCache<PageMargins>(name: "M", version: 1, root: root, minimumFreeMemory: 100,
                                                        available: { 10 }) { MarginDetector.detect(data: $0) }
        #expect(await starving.value(book: "abc", page: 1) { await loads.add(); return data } == nil)
        #expect(await loads.value == 1)
    }

    // MARK: - Развороты

    static let tall = CGSize(width: 800, height: 1200)
    static let wide = CGSize(width: 1600, height: 1200)

    @Test("Склеенный разворот на iPhone — половинами, у манги сначала правая")
    func splitWide() {
        let sizes: [CGSize?] = [Self.tall, Self.wide, Self.tall]
        let ltr = ComicSpreads.screens(sizes: sizes, options: .init(splitWide: true))
        #expect(ltr == [[ComicSlot(page: 0)], [ComicSlot(page: 1, half: .left)], [ComicSlot(page: 1, half: .right)],
                        [ComicSlot(page: 2)]])
        let rtl = ComicSpreads.screens(sizes: sizes, options: .init(splitWide: true, rightToLeft: true))
        #expect(rtl[1] == [ComicSlot(page: 1, half: .right)] && rtl[2] == [ComicSlot(page: 1, half: .left)])
        // Выключено — разворот целиком.
        #expect(ComicSpreads.screens(sizes: sizes, options: .init()).count == 3)
        // В режиме двух страниц разворот не делится, даже если просили.
        let spread = ComicSpreads.screens(sizes: sizes, options: .init(spread: true, splitWide: true))
        #expect(spread == [[ComicSlot(page: 0)], [ComicSlot(page: 1)], [ComicSlot(page: 2)]])
        #expect(ComicSpreads.screen(containing: 1, half: .right, in: rtl) == 1)
        #expect(ComicSpreads.screen(containing: 1, in: rtl) == 1)
        #expect(ComicSpreads.screen(containing: 2, in: ltr) == 3)
        #expect(ComicSpreads.wantsSplit(in: CGSize(width: 390, height: 844)))
        #expect(!ComicSpreads.wantsSplit(in: CGSize(width: 844, height: 390)))
        #expect(!ComicSpreads.wantsSplit(in: CGSize(width: 820, height: 1180)))
    }

    @Test("Половина разворота — от обрезанной картинки")
    func slotSource() {
        let crop = CGRect(x: 0.1, y: 0.05, width: 0.8, height: 0.9)
        #expect(ComicSlot(page: 0).sourceRect(crop: nil) == CGRect(x: 0, y: 0, width: 1, height: 1))
        #expect(ComicSlot(page: 0).sourceRect(crop: crop) == crop)
        let left = ComicSlot(page: 0, half: .left).sourceRect(crop: crop)
        let right = ComicSlot(page: 0, half: .right).sourceRect(crop: crop)
        #expect(abs(left.minX - 0.1) < 1e-9 && abs(left.width - 0.4) < 1e-9)
        #expect(abs(right.minX - 0.5) < 1e-9 && abs(right.maxX - 0.9) < 1e-9)
        #expect(left.minY == crop.minY && right.height == crop.height)
    }

    @Test("Пары: одиночная обложка, без неё, сдвиг; разворот на своём месте")
    func pairs() {
        let t = Self.tall, w = Self.wide
        func pages(_ sizes: [CGSize?], _ options: ComicSpreads.Options) -> [[Int]] {
            ComicSpreads.screens(sizes: sizes, options: options).map { $0.map(\.page) }
        }
        let six: [CGSize?] = [t, t, t, t, t, t]
        #expect(pages(six, .init(spread: true)) == [[0], [1, 2], [3, 4], [5]])
        #expect(pages(six, .init(spread: true, coverAlone: false)) == [[0, 1], [2, 3], [4, 5]])
        #expect(pages(six, .init(spread: true, shift: true)) == [[0], [1], [2, 3], [4, 5]])
        #expect(pages(six, .init(spread: true, coverAlone: false, shift: true)) == [[0], [1, 2], [3, 4], [5]])
        // Разворот 4 — один на экране; перед ним неполная пара, после — пары заново.
        let book: [CGSize?] = [t, t, t, t, w, t, t, t]
        #expect(pages(book, .init(spread: true)) == [[0], [1, 2], [3], [4], [5, 6], [7]])
        // Сдвиг ставит пару 2–3 прямо перед разворотом, без одинокой страницы.
        #expect(pages(book, .init(spread: true, shift: true)) == [[0], [1], [2, 3], [4], [5, 6], [7]])
        // Манга: порядок пар тот же, справа налево их расставляет экран.
        #expect(pages(book, .init(spread: true, rightToLeft: true)) == pages(book, .init(spread: true)))
        // Старый вызов (EPUB, ADR-042) не изменился.
        #expect(PageSpreads.screens(sizes: book, spread: true) == [[0], [1, 2], [3], [4], [5, 6], [7]])
    }

    // MARK: - Лента

    @Test("Вебтун узнаётся по большинству высоких узких страниц")
    func webtoonDetection() {
        let strip = CGSize(width: 800, height: 6000)
        #expect(ComicStrip.looksLikeWebtoon([Self.tall, strip, strip, strip]))
        #expect(!ComicStrip.looksLikeWebtoon([Self.tall, Self.tall, strip]))
        #expect(!ComicStrip.looksLikeWebtoon([nil, nil]))
        #expect(!ComicStrip.looksLikeWebtoon([CGSize(width: 800, height: 1500)]))
        #expect(ComicStrip.height(of: strip, width: 400) == 3000)
        #expect(ComicStrip.height(of: nil, width: 400) == 600)
    }

    @Test("Место в ленте: страница у верхнего края и доля; раскладка; в закладке")
    func stripLocation() throws {
        // Ширина 400: страницы 400×400, 400×1200 (неизвестная — 2:3 → 600), 400×400.
        let layout = StripLayout(sizes: [CGSize(width: 800, height: 800), nil, CGSize(width: 1000, height: 1000)], width: 400)
        #expect(layout.tops == [0, 400, 1000, 1400] && layout.height == 1400)
        #expect(layout.location(top: 700) == StripLocation(page: 1, fraction: 0.5))
        #expect(layout.location(top: 0) == StripLocation(page: 0))
        #expect(layout.location(top: 400) == StripLocation(page: 1))
        #expect(layout.location(top: 5000).page == 2)
        #expect(layout.top(of: StripLocation(page: 1, fraction: 0.5)) == 700)
        #expect(layout.top(of: StripLocation(page: 99)) == 1000)
        #expect(layout.pages(in: 350...1000) == 0...1)
        #expect(layout.pages(in: 350...1001) == 0...2)
        #expect(layout.pages(in: -500 ... -1) == nil)
        #expect(StripLayout(sizes: [], width: 400).pages(in: 0...100) == nil)
        // Размер стал известен: всё ниже сдвигается, место по доле не меняется.
        var grown = layout
        grown.setSize(CGSize(width: 400, height: 2000), of: 1)
        #expect(grown.tops == [0, 400, 2400, 2800])
        #expect(grown.location(top: grown.top(of: StripLocation(page: 1, fraction: 0.25))) == StripLocation(page: 1, fraction: 0.25))

        let locator = StripLocation(page: 3, fraction: 0.25).locator(pageCount: 10)
        #expect(locator.spineIndex == 3 && locator.characterOffset == 2500)
        #expect(abs(locator.progression - 0.325) < 1e-9)
        #expect(StripLocation(locator: locator, pageCount: 10) == StripLocation(page: 3, fraction: 0.25))
        #expect(StripLocation(locator: ReadingLocator(spineIndex: 40, characterOffset: 99_999), pageCount: 10)
            == StripLocation(page: 9, fraction: 1))
    }

    @Test("Приближение ленты: точка под пальцами, место при любом приближении, шаги")
    func stripZoomGeometry() {
        let layout = StripLayout(sizes: [CGSize(width: 800, height: 4000), CGSize(width: 800, height: 4000)], width: 400)
        let viewport = CGSize(width: 400, height: 800)
        let content = CGSize(width: layout.width, height: layout.height)
        // Сейчас 1×, экран с 1000 по высоте; тап в точке экрана (100, 200) → точка ленты (100, 1200).
        let point = CGPoint(x: 100, y: 1200)
        let anchor = CGPoint(x: 100, y: 200)
        let rect = StripZoom.visibleRect(keeping: point, at: anchor, zoom: 2, viewport: viewport, content: content)
        #expect(rect.size == CGSize(width: 200, height: 400))
        // Точка ленты осталась под тем же местом экрана.
        #expect(abs((point.x - rect.minX) * 2 - anchor.x) < 1e-9 && abs((point.y - rect.minY) * 2 - anchor.y) < 1e-9)
        let offset = StripZoom.contentOffset(showing: rect, zoom: 2)
        #expect(offset == CGPoint(x: 100, y: 2200))
        // Место от приближения не зависит: верх экрана — сдвиг / приближение.
        #expect(StripZoom.location(offsetY: offset.y, zoom: 2, layout: layout) == layout.location(top: rect.minY))
        #expect(StripZoom.location(offsetY: 3000, zoom: 3, layout: layout) == StripLocation(page: 0, fraction: 0.5))
        #expect(StripZoom.location(offsetY: 2000, zoom: 1, layout: layout) == StripLocation(page: 1))
        // Край ленты не отходит от края экрана: тап у левого верхнего угла.
        let corner = StripZoom.visibleRect(keeping: CGPoint(x: 10, y: 10), at: CGPoint(x: 300, y: 600), zoom: 4,
                                           viewport: viewport, content: content)
        #expect(corner.origin == .zero)
        let end = StripZoom.visibleRect(keeping: CGPoint(x: 400, y: 4000), at: .zero, zoom: 2, viewport: viewport, content: content)
        #expect(end.maxX == 400 && end.maxY == 4000)
        // Шаги и двойной тап.
        #expect(StripZoom.toggled(1) == 2 && StripZoom.toggled(2.7) == 1 && StripZoom.toggled(1.005) == 2)
        #expect(StripZoom.stepped(1, in: true) == 1.5)
        #expect(StripZoom.stepped(3.5, in: true) == StripZoom.maxZoom)
        #expect(StripZoom.stepped(1.4, in: false) == 1)
        #expect(StripZoom.clamp(0.6) == 1 && StripZoom.clamp(9) == 4)
    }

    @Test("Приближение ленты: подробность раскодирования с потолком по стороне и памяти")
    func stripZoomDecode() {
        #expect(StripZoom.detail(for: 1) == 1 && StripZoom.detail(for: 1.005) == 1)
        #expect(StripZoom.detail(for: 1.3) == 2 && StripZoom.detail(for: 2) == 2 && StripZoom.detail(for: 2.2) == 3)
        #expect(StripZoom.detail(for: 4) == 4 && StripZoom.detail(for: 4.8) == 4)
        let page = CGSize(width: 2000, height: 3000)
        // 1× — под ширину ленты (1170 пикселей), как было без приближения.
        #expect(StripZoom.decodeWidth(pixelSize: page, stripWidth: 1170, detail: 1) == 1170)
        // 2× — вдвое подробнее, но не больше самой страницы.
        #expect(StripZoom.decodeWidth(pixelSize: page, stripWidth: 1170, detail: 2) == 2000)
        #expect(StripZoom.decodeWidth(pixelSize: page, stripWidth: 600, detail: 2) == 1200)
        // Страница мельче ленты: подробнее не бывает (увеличивает улучшение, а не раскодирование).
        #expect(StripZoom.decodeWidth(pixelSize: CGSize(width: 400, height: 600), stripWidth: 1170, detail: 4) == 400)
        // Предел по памяти: большая страница 8000×12000 при 4× — не больше 48 МБ.
        let huge = CGSize(width: 8000, height: 12000)
        let width = StripZoom.decodeWidth(pixelSize: huge, stripWidth: 1170, detail: 4)
        #expect(width < 1170 * 4 && width > 1170)
        #expect(width * width * 1.5 * 4 <= StripZoom.maxDetailBytes + width * 8)
        // Вебтун 800×12000 под ширину 1170: длинная сторона не больше 16 384 уже при 1×,
        // и приближение не делает хуже (предел памяти — только для добавки).
        let strip = CGSize(width: 800, height: 12000)
        let base = StripZoom.decodeWidth(pixelSize: strip, stripWidth: 1170, detail: 1)
        #expect(base == 800)
        #expect(StripZoom.decodeWidth(pixelSize: strip, stripWidth: 1170, detail: 3) == base)
        let tall = CGSize(width: 2000, height: 40000)
        let tallBase = StripZoom.decodeWidth(pixelSize: tall, stripWidth: 1170, detail: 1)
        let tallSide = StripZoom.decodeSide(pixelSize: tall, width: tallBase)
        #expect(tallSide <= 16384 && tallSide > 16300)
        #expect(StripZoom.decodeWidth(pixelSize: tall, stripWidth: 1170, detail: 4) == tallBase)
        // Улучшение при приближении: область шире, но в пределах памяти.
        let small = CGSize(width: 400, height: 600)
        #expect(StripZoom.enhanceViewport(pixelSize: small, stripWidth: 1170, detail: 1).width == 1170)
        #expect(StripZoom.enhanceViewport(pixelSize: small, stripWidth: 1170, detail: 2).width == 2340)
        let bounded = StripZoom.enhanceViewport(pixelSize: small, stripWidth: 1170, detail: 4).width
        #expect(bounded < 4680 && bounded * bounded * 1.5 * 4 <= StripZoom.maxDetailBytes + bounded * 8)
        #expect(StripZoom.enhanceViewport(pixelSize: small, stripWidth: 1170, detail: 2).height == .infinity)
    }

    @Test("Настройки комикса: у книги, у серии, общие — без ленты и сдвига")
    func settingsStore() throws {
        let suite = "comic-settings-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = ComicSettingsStore(defaults: defaults)
        #expect(store.settings(book: "a", series: "Соло") == ComicViewSettings())

        store.save(ComicViewSettings(strip: true, cropMargins: true, shiftPairs: true, enhance: true), book: "a", series: "Соло ")
        #expect(store.settings(book: "a", series: nil).strip == true)
        // Следующий выпуск серии — лентой, как предыдущий.
        let next = store.settings(book: "b", series: "соло")
        #expect(next.strip == true && next.shiftPairs)
        // Другая книга — общие: обрезка и улучшение остались, лента и сдвиг — нет.
        let other = store.settings(book: "c", series: "Другая")
        #expect(other.strip == nil && !other.shiftPairs && other.cropMargins && other.enhance)
        // Старая запись без новых полей читается со значениями по умолчанию.
        defaults.set(Data(#"{"strip":false}"#.utf8), forKey: ComicSettingsStore.prefix + "book:d")
        #expect(store.settings(book: "d", series: nil) == ComicViewSettings(strip: false))
    }

    // MARK: - Улучшение сканов

    @Test("Улучшать — только если страница заметно меньше экрана")
    func enhanceTarget() throws {
        let phone = CGSize(width: 1179, height: 2556)
        #expect(ScanEnhancer.target(for: CGSize(width: 1600, height: 2400), viewport: phone) == nil)
        #expect(ScanEnhancer.target(for: CGSize(width: 1000, height: 1500), viewport: phone) == nil)
        let small = try #require(ScanEnhancer.target(for: CGSize(width: 500, height: 750), viewport: phone))
        #expect(abs(small.width - 1179) <= 1 && abs(small.height / small.width - 1.5) < 0.01)
        // Совсем мелкая — не больше чем втрое.
        #expect(ScanEnhancer.target(for: CGSize(width: 200, height: 300), viewport: phone) == CGSize(width: 600, height: 900))
        // Лента: по ширине, высота экрана не ограничивает; длинная сторона — не больше предела.
        let strip = try #require(ScanEnhancer.target(for: CGSize(width: 400, height: 4000),
                                                     viewport: CGSize(width: 1179, height: CGFloat.infinity)))
        #expect(strip.height <= ScanEnhancer.maxSide && strip.width / 400 >= ScanEnhancer.threshold)
        #expect(ScanEnhancer.target(for: CGSize(width: 400, height: 8000), viewport: CGSize(width: 1179, height: CGFloat.infinity)) == nil)
    }

    @Test("Core Image и MetalFX (если есть) дают картинку нужного размера и не портят цвет")
    func enhanceImage() throws {
        let art = CGRect(x: 20, y: 30, width: 160, height: 240)
        let image = try #require(Self.cgImage(Self.page(width: 200, height: 300, art: art, noise: 3, specks: 0)))
        let size = CGSize(width: 500, height: 750)
        var methods: [ScanEnhancer.Method] = [.coreImage]
        if ScanEnhancer.preferredMethod == .metalFX { methods.append(.metalFX) }
        for method in methods {
            let result = try #require(ScanEnhancer.enhance(image, to: size, method: method), "\(method)")
            #expect(result.width == 500 && result.height == 750, "\(method)")
            // Поле осталось светлым, рисунок — тёмным (картинка не перевёрнута и не пустая).
            let rgba = try #require(ScanEnhancer.rgbaBytes(result))
            func level(_ x: Int, _ y: Int) -> Int { Int(rgba[(y * 500 + x) * 4]) }
            #expect(level(10, 10) > 200, "\(method): поле")
            #expect(level(250, 740) > 200, "\(method): нижнее поле")
            #expect(level(52, 77) < 80, "\(method): рамка рисунка")
            // Тёмная фигура в верхней половине рисунка — значит, верх не стал низом.
            let figure = (x: Int((art.minX + art.width / 4 + 10) * 2.5), y: Int((art.minY + art.height / 3 + 10) * 2.5))
            #expect(level(figure.x, figure.y) < 80, "\(method): фигура")
        }
    }

    @Test("Кэш улучшенных страниц: по хешу и размеру, второй раз — с диска; крупная страница — не трогается")
    func enhanceCache() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("enhanced-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let art = CGRect(x: 20, y: 30, width: 160, height: 240)
        let data = try #require(ComicPanelsTests.png(Self.page(width: 200, height: 300, art: art)))
        let cache = EnhancedPageCache(root: root, method: .coreImage, available: { nil })
        let viewport = CGSize(width: 600, height: 900)
        let first = try #require(await cache.image(data: data, viewport: viewport))
        #expect(first.width == 600 && first.height == 900)
        let again = try #require(await cache.image(data: data, viewport: viewport))
        #expect(again.width == 600)
        #expect(await cache.computed == 1)
        let files = try FileManager.default.contentsOfDirectory(atPath: cache.root.path)
        #expect(files.count == 1 && files[0].hasSuffix("-600x900.jpg"))
        // Экран не больше страницы — улучшать нечего, ничего не пишется.
        #expect(await cache.image(data: data, viewport: CGSize(width: 220, height: 330)) == nil)
        #expect(await cache.computed == 1)
        // Мало памяти — без улучшения.
        let starving = EnhancedPageCache(root: root, method: .coreImage, minimumFreeMemory: 100, available: { 10 })
        #expect(await starving.image(data: data, viewport: CGSize(width: 500, height: 750)) == nil)
        // Лимит: старые файлы уходят.
        EnhancedPageCache.trim(root: cache.root, limit: 0)
        #expect((try? FileManager.default.contentsOfDirectory(atPath: cache.root.path))?.isEmpty ?? true)
    }
}
