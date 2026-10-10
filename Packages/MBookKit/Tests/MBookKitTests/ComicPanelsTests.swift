import CoreGraphics
import Foundation
import ImageIO
@testable import MBookReader
import Testing
import UniformTypeIdentifiers

@Suite("Комиксы по кадрам: разбиение страницы, порядок, кэш")
struct ComicPanelsTests {
    // MARK: - Синтетические страницы

    /// Кадр: рамка и «рисунок» внутри, на светлом или тёмном фоне.
    static func drawPanel(_ image: inout GrayImage, x: Int, y: Int, width: Int, height: Int, ink: UInt8 = 20, paper: UInt8 = 255) {
        image.fill(x: x, y: y, width: width, height: height, value: ink)
        image.fill(x: x + 3, y: y + 3, width: width - 6, height: height - 6, value: paper)
        // Фигура и «облачко» внутри кадра — чтобы внутри были и пустые, и закрашенные места.
        image.fill(x: x + width / 4, y: y + height / 3, width: width / 3, height: height / 3, value: ink)
        image.fill(x: x + width / 2, y: y + 8, width: width / 3, height: 6, value: 120)
    }

    /// Сетка `columns × rows` кадров с просветами `gutter` и полями `margin`.
    static func grid(columns: Int, rows: Int, width: Int = 300, height: Int = 450, margin: Int = 15, gutter: Int = 12,
                     background: UInt8 = 255, ink: UInt8 = 20, paper: UInt8 = 255) -> (GrayImage, [CGRect]) {
        var image = GrayImage(width: width, height: height, fill: background)
        let panelWidth = (width - 2 * margin - (columns - 1) * gutter) / columns
        let panelHeight = (height - 2 * margin - (rows - 1) * gutter) / rows
        var rects: [CGRect] = []
        for row in 0..<rows {
            for column in 0..<columns {
                let x = margin + column * (panelWidth + gutter)
                let y = margin + row * (panelHeight + gutter)
                drawPanel(&image, x: x, y: y, width: panelWidth, height: panelHeight, ink: ink, paper: paper)
                rects.append(CGRect(x: x, y: y, width: panelWidth, height: panelHeight))
            }
        }
        // Номер страницы внизу — мелочь, не кадр.
        image.fill(x: width / 2 - 4, y: height - 10, width: 8, height: 6, value: ink)
        return (image, rects)
    }

    /// Найденный кадр (доли) накрывает нарисованный (пиксели) с точностью до полей.
    static func matches(_ found: CGRect, _ drawn: CGRect, width: Int, height: Int) -> Bool {
        let pixels = CGRect(x: found.minX * Double(width), y: found.minY * Double(height),
                            width: found.width * Double(width), height: found.height * Double(height))
        let tolerance = 6.0
        return abs(pixels.minX - drawn.minX) <= tolerance && abs(pixels.minY - drawn.minY) <= tolerance
            && abs(pixels.maxX - drawn.maxX) <= tolerance && abs(pixels.maxY - drawn.maxY) <= tolerance
    }

    // MARK: - Разбиение

    @Test("Сетка 2×3: шесть кадров, по рядам сверху вниз, в ряду слева направо")
    func gridTwoByThree() throws {
        let (image, drawn) = Self.grid(columns: 2, rows: 3)
        let layout = try #require(PanelDetector.detect(image))
        let panels = layout.ordered(rightToLeft: false)
        #expect(panels.count == 6)
        for (found, expected) in zip(panels, drawn) {
            #expect(Self.matches(found, expected, width: image.width, height: image.height), "\(found) ≠ \(expected)")
        }
        // Кадр с полем не выходит за страницу.
        #expect(panels.allSatisfy { CGRect(x: 0, y: 0, width: 1, height: 1).contains($0) })
    }

    @Test("Манга: ряды те же, в ряду — справа налево")
    func mangaOrder() throws {
        let (image, drawn) = Self.grid(columns: 2, rows: 3)
        let panels = try #require(PanelDetector.detect(image)).ordered(rightToLeft: true)
        #expect(panels.count == 6)
        let expected = [drawn[1], drawn[0], drawn[3], drawn[2], drawn[5], drawn[4]]
        for (found, rect) in zip(panels, expected) {
            #expect(Self.matches(found, rect, width: image.width, height: image.height), "\(found) ≠ \(rect)")
        }
    }

    @Test("Высокий кадр слева и два справа: порядок по дереву разрезов, у манги — правая колонка первой")
    func tallPanelBesideStack() throws {
        var image = GrayImage(width: 300, height: 450, fill: 255)
        let wide = CGRect(x: 15, y: 15, width: 270, height: 120)
        let tall = CGRect(x: 15, y: 147, width: 120, height: 288)
        let top = CGRect(x: 147, y: 147, width: 138, height: 138)
        let bottom = CGRect(x: 147, y: 297, width: 138, height: 138)
        for rect in [wide, tall, top, bottom] {
            Self.drawPanel(&image, x: Int(rect.minX), y: Int(rect.minY), width: Int(rect.width), height: Int(rect.height))
        }
        let layout = try #require(PanelDetector.detect(image))
        let western = layout.ordered(rightToLeft: false)
        let manga = layout.ordered(rightToLeft: true)
        #expect(western.count == 4)
        for (found, rect) in zip(western, [wide, tall, top, bottom]) {
            #expect(Self.matches(found, rect, width: 300, height: 450))
        }
        for (found, rect) in zip(manga, [wide, top, bottom, tall]) {
            #expect(Self.matches(found, rect, width: 300, height: 450))
        }
    }

    @Test("Страница без просветов (рисунок в обрез) — кадров нет, страница целиком")
    func fullBleedPage() {
        var image = GrayImage(width: 300, height: 450, fill: 0)
        for y in 0..<450 {
            for x in 0..<300 { image[x, y] = UInt8((x * 7 + y * 13 + (x * y) % 97) % 256) }
        }
        #expect(PanelDetector.detect(image) == nil)
    }

    @Test("Одна картинка на белом поле (разворот) и наклонный просвет — страница целиком")
    func singleImageAndSlantedGutter() {
        var single = GrayImage(width: 450, height: 300, fill: 255)
        Self.drawPanel(&single, x: 10, y: 10, width: 430, height: 280)
        #expect(PanelDetector.detect(single) == nil)

        // Два кадра, разделённые наклонной белой полосой: прямого просвета через страницу нет.
        var slanted = GrayImage(width: 300, height: 450, fill: 255)
        slanted.fill(x: 10, y: 10, width: 280, height: 430, value: 30)
        for x in 10..<290 {
            let center = 180 + (x - 10) * 90 / 280
            slanted.fill(x: x, y: center - 6, width: 1, height: 12, value: 255)
        }
        #expect(PanelDetector.detect(slanted) == nil)
    }

    @Test("Чёрный фон: светлые кадры на чёрных полях находятся так же")
    func blackBackground() throws {
        let (image, drawn) = Self.grid(columns: 2, rows: 2, background: 0, ink: 230, paper: 90)
        let panels = try #require(PanelDetector.detect(image)).ordered(rightToLeft: false)
        #expect(panels.count == 4)
        for (found, rect) in zip(panels, drawn) {
            #expect(Self.matches(found, rect, width: image.width, height: image.height))
        }
    }

    @Test("Из файла PNG: уменьшение, серое, размер разобранной картинки")
    func fromPNG() throws {
        let (image, _) = Self.grid(columns: 2, rows: 3, width: 600, height: 900, margin: 30, gutter: 24)
        let data = try #require(Self.png(image))
        var options = PanelDetector.Options()
        options.maxSide = 450
        let result = try #require(PanelDetector.detect(data: data, options: options))
        #expect(result.imageSize == CGSize(width: 300, height: 450))
        #expect(result.panels(rightToLeft: false).count == 6)
        #expect(PanelDetector.detect(data: Data("не картинка".utf8)) == nil)
    }

    // MARK: - Листание

    @Test("По кадрам: страница целиком, кадры, следующая страница; назад — на последний кадр")
    func navigation() {
        let counts: [Int: Int] = [0: 2, 1: 0, 2: 3]
        let count: (Int) -> Int? = { counts[$0] }
        var step = GuidedStep(page: 0)
        var path: [GuidedStep] = [step]
        while let next = GuidedNavigation.next(from: step, pageCount: 3, panelCount: count) {
            step = next
            path.append(step)
        }
        #expect(path == [
            GuidedStep(page: 0), GuidedStep(page: 0, panel: 0), GuidedStep(page: 0, panel: 1),
            GuidedStep(page: 1),
            GuidedStep(page: 2), GuidedStep(page: 2, panel: 0), GuidedStep(page: 2, panel: 1), GuidedStep(page: 2, panel: 2),
        ])
        #expect(GuidedNavigation.previous(from: GuidedStep(page: 2), pageCount: 3, panelCount: count) == GuidedStep(page: 1))
        #expect(GuidedNavigation.previous(from: GuidedStep(page: 1), pageCount: 3, panelCount: count) == GuidedStep(page: 0, panel: 1))
        #expect(GuidedNavigation.previous(from: GuidedStep(page: 0, panel: 0), pageCount: 3, panelCount: count) == GuidedStep(page: 0))
        #expect(GuidedNavigation.previous(from: GuidedStep(page: 0), pageCount: 3, panelCount: count) == nil)
        // Кадры ещё не найдены — страница одним шагом.
        #expect(GuidedNavigation.next(from: GuidedStep(page: 0), pageCount: 3, panelCount: { _ in nil }) == GuidedStep(page: 1))
    }

    @Test("Приближение: кадр — в центре области, не больше предела")
    func focusMath() {
        // Страница 100×200 в области 200×200: показана 100×200 с полями по 50 слева и справа.
        let panel = CGRect(x: 0.5, y: 0.5, width: 0.5, height: 0.25)
        let (zoom, offset) = GuidedNavigation.focus(on: panel, imageSize: CGSize(width: 100, height: 200),
                                                   in: CGSize(width: 200, height: 200), margin: 1)
        // Кадр на экране 50×50 с центром (125, 125): вписать — ×4.
        #expect(abs(zoom - 4) < 0.001)
        #expect(abs(offset.width + 100) < 0.001 && abs(offset.height + 100) < 0.001)
        let tiny = GuidedNavigation.focus(on: CGRect(x: 0, y: 0, width: 0.01, height: 0.01), imageSize: CGSize(width: 100, height: 100),
                                          in: CGSize(width: 100, height: 100))
        #expect(tiny.zoom == 5)
    }

    // MARK: - Кэш

    @Test("Кэш: разбор один раз, страница без кадров тоже помнится, ключ не выводит за папку")
    func cache() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("panels-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let (image, _) = Self.grid(columns: 2, rows: 2)
        let page = try #require(Self.png(image))
        var single = GrayImage(width: 200, height: 300, fill: 255)
        Self.drawPanel(&single, x: 10, y: 10, width: 180, height: 280)
        let whole = try #require(Self.png(single))
        let loads = Counter()

        let cache = ComicPanelCache(root: root, available: { nil })
        let first = await cache.panels(book: "abc", page: 0) { await loads.add(); return page }
        #expect(first?.panels(rightToLeft: false).count == 4)
        let empty = await cache.panels(book: "abc", page: 1) { await loads.add(); return whole }
        #expect(empty != nil && empty?.layout == nil)
        #expect(await loads.value == 2)

        // Новый экземпляр — с диска, без чтения картинок.
        let reopened = ComicPanelCache(root: root, available: { nil })
        #expect(await reopened.panels(book: "abc", page: 0) { await loads.add(); return page } == first)
        #expect(await reopened.panels(book: "abc", page: 1) { await loads.add(); return whole } == empty)
        #expect(await loads.value == 2)
        #expect(await reopened.cached(book: "abc", page: 0) == first)
        #expect(await reopened.cached(book: "abc", page: 5) == nil)

        // Памяти мало — страница не разбирается и не запоминается.
        let starving = ComicPanelCache(root: root, minimumFreeMemory: 100 << 20, available: { 10 << 20 })
        #expect(await starving.panels(book: "abc", page: 2) { await loads.add(); return page } == nil)
        #expect(await loads.value == 2)

        #expect(ComicPanelCache.safe("../../etc") != "../../etc")
        #expect(!ComicPanelCache.safe("../../etc").contains("/"))
        #expect(ComicPanelCache.safe("pse-0a1b2c") == "pse-0a1b2c")
        #expect(cache.directory(book: "../x").deletingLastPathComponent() == cache.root)
    }

    // MARK: -

    static func png(_ image: GrayImage) -> Data? {
        let data = NSMutableData()
        guard let provider = CGDataProvider(data: Data(image.pixels) as CFData),
              let cgImage = CGImage(width: image.width, height: image.height, bitsPerComponent: 8, bitsPerPixel: 8,
                                    bytesPerRow: image.width, space: CGColorSpaceCreateDeviceGray(),
                                    bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue), provider: provider,
                                    decode: nil, shouldInterpolate: false, intent: .defaultIntent),
              let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, cgImage, nil)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }

    actor Counter {
        var value = 0
        func add() { value += 1 }
    }
}
