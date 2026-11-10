import CoreGraphics
import CoreText
import Foundation
import Testing
@testable import MBookLibrary
@testable import MBookOCR

/// Снимок шкафа и штрихкод через настоящий Vision — на нарисованных картинках: камеры
/// в тестах нет, а поворот рамок обратно в координаты снимка проверить надо.
@Suite("Снимок шкафа: Vision на синтетическом снимке")
struct ShelfPhotoTests {
    static let width = 1600, height = 1200

    /// Строка текста, повёрнутая на `angle` (радианы, против часовой) вокруг начала строки.
    static func draw(_ text: String, at point: CGPoint, angle: CGFloat, size: CGFloat, in context: CGContext) {
        let font = CTFontCreateWithName("Arial-BoldMT" as CFString, size, nil)
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0.05, alpha: 1),
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
        context.saveGState()
        context.translateBy(x: point.x, y: point.y)
        context.rotate(by: angle)
        context.textPosition = .zero
        CTLineDraw(line, context)
        context.restoreGState()
    }

    /// Полка: корешок снизу вверх (русский), корешок сверху вниз (английский), лежащая книга.
    /// Координаты Core Graphics — начало внизу слева.
    static func shelf() -> CGImage {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(gray: 0.55, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        // Корешки — светлые полосы.
        context.setFillColor(CGColor(red: 0.95, green: 0.92, blue: 0.85, alpha: 1))
        context.fill(CGRect(x: 200, y: 150, width: 110, height: 950))
        context.fill(CGRect(x: 500, y: 150, width: 110, height: 950))
        context.fill(CGRect(x: 800, y: 150, width: 700, height: 110))
        // Снизу вверх: строка повёрнута на +90°, начало — внизу.
        draw("ЛАБИРИНТ ОТРАЖЕНИЙ", at: CGPoint(x: 275, y: 250), angle: .pi / 2, size: 54, in: context)
        // Сверху вниз: на −90°, начало — вверху.
        draw("THE LEFT HAND OF DARKNESS", at: CGPoint(x: 535, y: 1050), angle: -.pi / 2, size: 50, in: context)
        draw("ВОЙНА И МИР", at: CGPoint(x: 900, y: 185), angle: 0, size: 54, in: context)
        return context.makeImage()!
    }

    @Test("Три положения: строки находятся, направление верное, рамки — там, где нарисованы")
    func orientations() throws {
        let image = Self.shelf()
        let lines = try ShelfPhotoReader.lines(in: image, languages: ["ru-RU", "en-US"])
        let russian = try #require(lines.first { $0.orientation == .up && $0.text.uppercased().contains("ЛАБИРИНТ") },
                                   "строка снизу вверх: \(lines.map { "\($0.orientation): \($0.text)" })")
        // Нарисовано в полосе x 200…310 (доли 0.125…0.19), снизу (y CG 250 → сверху 950).
        #expect(russian.box.midX > 0.125 && russian.box.midX < 0.2)
        #expect(russian.box.height > russian.box.width * 4, "вертикальная строка — высокая и узкая")
        #expect(russian.box.maxY > 0.7 && russian.box.minY < 0.4)

        let english = try #require(lines.first { $0.orientation == .down && $0.text.uppercased().contains("DARKNESS") })
        #expect(english.box.midX > 0.31 && english.box.midX < 0.39)
        #expect(english.box.height > english.box.width * 4)

        let flat = try #require(lines.first { $0.orientation == .horizontal && $0.text.uppercased().contains("ВОЙНА") })
        #expect(flat.box.minY > 0.75, "лежащая книга — внизу снимка")
        #expect(flat.box.width > flat.box.height * 3)

        let spines = ShelfSpines.group(lines, imageSize: CGSize(width: image.width, height: image.height))
        let texts = spines.map { $0.text.uppercased() }
        #expect(texts.contains { $0.contains("ЛАБИРИНТ") })
        #expect(texts.contains { $0.contains("DARKNESS") })
        #expect(texts.contains { $0.contains("ВОЙНА") })
        #expect(!texts.contains { $0.contains("ЛАБИРИНТ") && $0.contains("DARKNESS") }, "соседние книги — разные корешки")
    }

    @Test("Поворот рамки обратно: угол повёрнутого снимка — в нужный угол исходного")
    func mapBack() {
        // Vision: начало слева снизу. Левый верхний угол повёрнутого по часовой снимка —
        // левый нижний исходного.
        let corner = CGRect(x: 0, y: 0.9, width: 0.1, height: 0.1)
        let up = ShelfPhotoReader.mapBack(corner, from: .up)
        #expect(abs(up.minX) < 1e-9 && abs(up.maxY - 1) < 1e-9 && abs(up.width - 0.1) < 1e-9)
        // Против часовой — правый верхний исходного.
        let down = ShelfPhotoReader.mapBack(corner, from: .down)
        #expect(abs(down.maxX - 1) < 1e-9 && abs(down.minY) < 1e-9)
        let flat = ShelfPhotoReader.mapBack(corner, from: .horizontal)
        #expect(abs(flat.minX) < 1e-9 && abs(flat.minY) < 1e-9)
    }

    // MARK: Штрихкод

    static let lCodes = ["0001101", "0011001", "0010011", "0111101", "0100011", "0110001", "0101111", "0111011", "0110111", "0001011"]
    static let gCodes = ["0100111", "0110011", "0011011", "0100001", "0011101", "0111001", "0000101", "0010001", "0001001", "0010111"]
    static let rCodes = ["1110010", "1100110", "1101100", "1000010", "1011100", "1001110", "1010000", "1000100", "1001000", "1110100"]
    static let parity = ["LLLLLL", "LLGLGG", "LLGGLG", "LLGGGL", "LGLLGG", "LGGLLG", "LGGGLL", "LGLGLG", "LGLGGL", "LGGLGL"]

    /// EAN-13 по таблицам стандарта: первая цифра задаёт чётность левой половины.
    static func ean13(_ code: String) -> CGImage {
        let digits = code.compactMap(\.wholeNumberValue)
        var bits = "101"
        let pattern = Array(parity[digits[0]])
        for (index, digit) in digits[1...6].enumerated() { bits += pattern[index] == "L" ? lCodes[digit] : gCodes[digit] }
        bits += "01010"
        for digit in digits[7...12] { bits += rCodes[digit] }
        bits += "101"
        let module = 6, quiet = 12, barHeight = 320
        let width = (bits.count + 2 * quiet) * module, height = barHeight + 80
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(CGColor(gray: 0, alpha: 1))
        for (index, bit) in bits.enumerated() where bit == "1" {
            context.fill(CGRect(x: (quiet + index) * module, y: 40, width: module, height: barHeight))
        }
        return context.makeImage()!
    }

    @Test("Штрихкод ISBN со снимка; товарный штрихкод — не книга")
    func barcode() throws {
        #expect(try ShelfPhotoReader.isbns(in: Self.ean13("9780547928227")) == ["9780547928227"])
        #expect(try ShelfPhotoReader.isbns(in: Self.ean13("4607001234562")).isEmpty)
    }
}
