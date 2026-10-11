import CoreGraphics
import Foundation

// MARK: - Перевод манги и комиксов на лету (ADR-091)
//
// Распознанные строки страницы → реплики (облачка и подписи) → перевод по реплике →
// заливка поверх реплики с подогнанным текстом. Здесь — чистые решения без Vision и
// системного перевода: группировка строк, порядок чтения, текст реплики, цвет фона.

/// Строка, которую нашёл распознаватель: текст и рамка в долях страницы (начало —
/// левый верхний угол, как у кадров ADR-071).
public struct ComicTextLine: Sendable, Equatable {
    public var text: String
    public var rect: CGRect
    public var confidence: Float

    public init(text: String, rect: CGRect, confidence: Float = 1) {
        self.text = text
        self.rect = rect
        self.confidence = confidence
    }
}

/// Цвет без платформенных типов — лежит в кэше.
public struct ComicColor: Codable, Sendable, Equatable, Hashable {
    public var red: Double
    public var green: Double
    public var blue: Double

    public init(red: Double, green: Double, blue: Double) {
        self.red = red
        self.green = green
        self.blue = blue
    }

    public init(gray: Double) { self.init(red: gray, green: gray, blue: gray) }

    public static let white = ComicColor(gray: 1)
    public static let black = ComicColor(gray: 0)

    /// Яркость по Rec. 709.
    public var luminance: Double { 0.2126 * red + 0.7152 * green + 0.0722 * blue }

    /// Чем писать по этому фону: тёмным по светлому, светлым по тёмному.
    public var ink: ComicColor { luminance > 0.5 ? ComicColor(gray: 0.08) : ComicColor(gray: 0.97) }
}

/// Реплика страницы: облачко, подпись, надпись — строки, стоящие вместе.
public struct ComicTextBlock: Codable, Sendable, Equatable, Identifiable {
    /// Номер в порядке чтения страницы.
    public var id: Int
    /// Рамка всех строк реплики (доли страницы, начало — левый верхний угол).
    public var rect: CGRect
    /// Рамки строк — по ним видно, где текст, а где фон облачка.
    public var lines: [CGRect]
    /// Текст реплики в порядке чтения строк.
    public var text: String
    /// Столбцы сверху вниз (японский, китайский): перевод встаёт в более широкую рамку.
    public var vertical: Bool
    /// Размер знака оригинала, доля высоты страницы: потолок кегля перевода.
    public var glyphSize: Double
    /// Фон вокруг строк — им заливается реплика.
    public var background: ComicColor
    /// Фон ровный (облачко, плашка); неровный — надпись по рисунку, заливка с мягким краем.
    public var uniform: Bool
    /// Ровное место вокруг строк того же цвета (внутренность облачка), доли страницы;
    /// nil — не искали или фон неровный.
    public var area: CGRect?

    public init(id: Int, rect: CGRect, lines: [CGRect], text: String, vertical: Bool, glyphSize: Double,
                background: ComicColor = .white, uniform: Bool = true, area: CGRect? = nil) {
        self.id = id
        self.rect = rect
        self.lines = lines
        self.text = text
        self.vertical = vertical
        self.glyphSize = glyphSize
        self.background = background
        self.uniform = uniform
        self.area = area
    }

    /// Где рисовать перевод (доли страницы): рамка строк с запасом в пол-знака; узкий
    /// столбец вертикального текста — шире, иначе перевод строкой в него не влезет.
    /// `aspect` — ширина страницы к высоте.
    public func textBox(aspect: Double) -> CGRect {
        // Облачко известно — всё его ровное нутро: перевод встаёт по его центру, а заливка
        // не вылезает за контур.
        let aspect = max(aspect, 0.05)
        if let area, uniform, area.contains(rect) {
            // Рамка распознавателя бывает уже знаков (дакутэн, ударение над буквой) —
            // заливка с запасом в четверть знака вокруг строк.
            let pad = glyphSize * 0.25
            return area.union(rect.insetBy(dx: -pad / aspect, dy: -pad)).intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        let padY = glyphSize * 0.35
        let padX = glyphSize * 0.35 / aspect
        var box = rect.insetBy(dx: -padX, dy: -padY)
        // В точках страницы: ширина и высота рамки в одной мере.
        let widthUnits = box.width * aspect
        if vertical || widthUnits < box.height * 0.45 {
            let wanted = min(box.height * 0.7, widthUnits * 2.2) / aspect
            if wanted > box.width {
                box = box.insetBy(dx: -(wanted - box.width) / 2, dy: 0)
            }
        }
        return box.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
    }
}

/// Распознанный текст страницы — то, что лежит в кэше (не зависит от языка перевода).
public struct ComicPageText: Codable, Sendable, Equatable {
    /// Размер страницы, на которой распознавали (пиксели): пропорция для рамок.
    public var imageSize: CGSize
    public var blocks: [ComicTextBlock]
    /// Язык текста по самому тексту (если язык книги неизвестен), BCP 47.
    public var language: String?

    public init(imageSize: CGSize, blocks: [ComicTextBlock], language: String? = nil) {
        self.imageSize = imageSize
        self.blocks = blocks
        self.language = language
    }

    public var aspect: Double { imageSize.height > 0 ? imageSize.width / imageSize.height : 0.7 }
}

/// Перевод страницы на один язык: по реплике, в том же порядке, что `ComicPageText.blocks`.
public struct ComicPageTranslation: Codable, Sendable, Equatable {
    public var source: String?
    public var target: String
    /// Перевод реплики по её `id`; нет ключа — переводчик ничего не вернул.
    public var texts: [Int: String]

    public init(source: String?, target: String, texts: [Int: String]) {
        self.source = source
        self.target = target
        self.texts = texts
    }
}

// MARK: - Группировка строк в реплики

/// Строки → реплики. Строки одной реплики стоят близко: просвет между ними меньше
/// знака, кегль похожий, направление одно. Горизонтальные строки сливаются, когда
/// одна под другой и перекрываются по ширине; столбцы вертикального текста — когда
/// стоят рядом и перекрываются по высоте. Порядок реплик — полосами сверху вниз,
/// в полосе слева направо, у манги — справа налево.
public enum ComicBubbleGrouper {
    public struct Options: Sendable {
        /// Просвет между строками одной реплики — в долях знака.
        public var lineGap: Double = 0.9
        /// Сдвиг вбок, при котором строки ещё одна реплика (строки не перекрываются).
        public var sideGap: Double = 0.5
        /// Во сколько раз может отличаться кегль строк одной реплики.
        public var sizeRatio: Double = 1.8
        /// Строже — шум распознавателя.
        public var minimumConfidence: Float = 0.3

        public init() {}
    }

    enum Direction: Equatable { case horizontal, vertical, either }

    struct Item {
        var line: ComicTextLine
        /// В пикселях-точках страницы (ширина страницы — `aspect`, высота — 1).
        var box: CGRect
        var direction: Direction
        /// Размер знака в тех же точках.
        var glyph: Double
    }

    /// Реплики страницы в порядке чтения. `aspect` — ширина страницы к высоте.
    public static func group(_ lines: [ComicTextLine], aspect: Double, rightToLeft: Bool,
                             options: Options = Options()) -> [ComicTextBlock] {
        let aspect = max(aspect, 0.05)
        let items: [Item] = lines.compactMap { line in
            let text = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, line.confidence >= options.minimumConfidence,
                  line.rect.width > 0, line.rect.height > 0 else { return nil }
            var line = line
            line.text = text
            let box = CGRect(x: line.rect.minX * aspect, y: line.rect.minY, width: line.rect.width * aspect, height: line.rect.height)
            let direction = direction(text: text, box: box)
            let glyph: Double = switch direction {
            case .horizontal: box.height
            case .vertical: box.width
            case .either: min(box.width, box.height)
            }
            return Item(line: line, box: box, direction: direction, glyph: glyph)
        }
        guard !items.isEmpty else { return [] }

        // Объединение по близости: каждая пара — один раз; строк на странице — десятки.
        var parent = Array(items.indices)
        func find(_ i: Int) -> Int {
            var i = i
            while parent[i] != i {
                parent[i] = parent[parent[i]]
                i = parent[i]
            }
            return i
        }
        for i in items.indices {
            for j in items.indices where j > i && belong(items[i], items[j], options: options) {
                let a = find(i), b = find(j)
                if a != b { parent[b] = a }
            }
        }
        var groups: [Int: [Item]] = [:]
        for i in items.indices { groups[find(i), default: []].append(items[i]) }

        let blocks: [ComicTextBlock] = groups.values.compactMap { members in
            makeBlock(members, aspect: aspect)
        }
        return readingOrder(blocks, rightToLeft: rightToLeft)
    }

    /// Направление строки по её форме: высокая и узкая — столбец; один знак — любое.
    static func direction(text: String, box: CGRect) -> Direction {
        let count = text.count
        if box.height > box.width * 1.6 && (count >= 2 || isCJK(text)) { return .vertical }
        if box.width > box.height * 1.6 { return .horizontal }
        return count <= 2 ? .either : (box.height > box.width ? .vertical : .horizontal)
    }

    static func belong(_ a: Item, _ b: Item, options: Options) -> Bool {
        let small = min(a.glyph, b.glyph), large = max(a.glyph, b.glyph)
        guard small > 0, large / small <= options.sizeRatio else { return false }
        let glyph = (a.glyph + b.glyph) / 2
        let gapX = max(0, max(a.box.minX, b.box.minX) - min(a.box.maxX, b.box.maxX))
        let gapY = max(0, max(a.box.minY, b.box.minY) - min(a.box.maxY, b.box.maxY))
        let horizontal = a.direction != .vertical && b.direction != .vertical
        let vertical = a.direction != .horizontal && b.direction != .horizontal
        // Строки одна под другой.
        if horizontal, gapY <= glyph * options.lineGap, gapX <= glyph * options.sideGap { return true }
        // Столбцы рядом.
        if vertical, gapX <= glyph * options.lineGap, gapY <= glyph * options.sideGap { return true }
        return false
    }

    static func makeBlock(_ members: [Item], aspect: Double) -> ComicTextBlock? {
        let directions = Set(members.map(\.direction))
        let union = members.dropFirst().reduce(members[0].box) { $0.union($1.box) }
        let text = members.map(\.line.text).joined()
        let vertical = directions.contains(.vertical)
            || (directions == [.either] && isCJK(text) && union.height > union.width * 1.3)
        let ordered = vertical ? columnOrder(members) : rowOrder(members)
        let joined = join(ordered.map(\.line.text), vertical: vertical)
        guard isMeaningful(joined) else { return nil }
        let glyph = members.map(\.glyph).sorted()[members.count / 2]
        let rect = CGRect(x: union.minX / aspect, y: union.minY, width: union.width / aspect, height: union.height)
        return ComicTextBlock(id: 0, rect: rect, lines: ordered.map(\.line.rect), text: joined,
                              vertical: vertical, glyphSize: glyph)
    }

    /// Горизонтальные строки: сверху вниз, в одной строке — слева направо.
    static func rowOrder(_ items: [Item]) -> [Item] {
        bands(items.sorted { $0.box.minY < $1.box.minY }, key: { $0.box }).flatMap { band in
            band.sorted { $0.box.minX < $1.box.minX }
        }
    }

    /// Столбцы: справа налево, в столбце — сверху вниз.
    static func columnOrder(_ items: [Item]) -> [Item] {
        var columns: [[Item]] = []
        for item in items.sorted(by: { $0.box.maxX > $1.box.maxX }) {
            if let index = columns.firstIndex(where: { column in
                column.contains { other in
                    let overlap = min(item.box.maxX, other.box.maxX) - max(item.box.minX, other.box.minX)
                    return overlap > min(item.box.width, other.box.width) * 0.5
                }
            }) {
                columns[index].append(item)
            } else {
                columns.append([item])
            }
        }
        return columns.flatMap { $0.sorted { $0.box.minY < $1.box.minY } }
    }

    /// Полосы: следующий входит в полосу, пока его верх выше середины первого в ней.
    static func bands<T>(_ sorted: [T], key: (T) -> CGRect) -> [[T]] {
        var result: [[T]] = []
        var limit = -Double.infinity
        for item in sorted {
            let rect = key(item)
            if !result.isEmpty, rect.minY < limit {
                result[result.count - 1].append(item)
            } else {
                result.append([item])
                limit = rect.midY
            }
        }
        return result
    }

    /// Порядок чтения реплик: полосами сверху вниз, в полосе — по направлению листания.
    public static func readingOrder(_ blocks: [ComicTextBlock], rightToLeft: Bool) -> [ComicTextBlock] {
        let sorted = blocks.sorted { $0.rect.minY < $1.rect.minY }
        let ordered = bands(sorted, key: \.rect).flatMap { band in
            band.sorted { rightToLeft ? $0.rect.maxX > $1.rect.maxX : $0.rect.minX < $1.rect.minX }
        }
        return ordered.enumerated().map { index, block in
            var block = block
            block.id = index
            return block
        }
    }

    /// Текст реплики из строк: у японского, китайского — без пробелов; перенос слова
    /// через дефис склеивается.
    public static func join(_ lines: [String], vertical: Bool) -> String {
        var result = ""
        for line in lines {
            guard !result.isEmpty else {
                result = line
                continue
            }
            if vertical || isCJK(String(result.suffix(1))) && isCJK(String(line.prefix(1))) {
                result += line
            } else if result.hasSuffix("-"), !result.hasSuffix(" -"), let first = line.first, first.isLowercase {
                result.removeLast()
                result += line
            } else {
                result += " " + line
            }
        }
        return result
    }

    /// Есть что переводить: хотя бы две буквы (или один иероглиф). Номер страницы,
    /// «!!», одиночная буква — шум.
    static func isMeaningful(_ text: String) -> Bool {
        let letters = text.unicodeScalars.filter { CharacterSet.letters.contains($0) }
        if letters.contains(where: { isCJKScalar($0) }) { return true }
        return letters.count >= 2
    }

    static func isCJK(_ text: String) -> Bool {
        text.unicodeScalars.contains(where: isCJKScalar)
    }

    static func isCJKScalar(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x3040...0x30FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0xFF66...0xFF9F, 0xAC00...0xD7AF, 0x1100...0x11FF:
            true
        default:
            false
        }
    }
}

// MARK: - Фон реплики

/// Цвет фона реплики по пикселям страницы: медиана того, что вокруг строк и между
/// ними (рамка строк с запасом минус сами строки). Ровный ли фон — по разбросу.
public enum ComicBubblePainter {
    /// Картинка RGBA, 8 бит на канал, строки сверху вниз.
    public struct Pixels: Sendable {
        public let width: Int
        public let height: Int
        public let bytes: [UInt8]

        public init(width: Int, height: Int, bytes: [UInt8]) {
            precondition(bytes.count == width * height * 4, "размер буфера не совпадает с картинкой")
            self.width = width
            self.height = height
            self.bytes = bytes
        }

        public init(_ image: CGImage, maxSide: Int = 1200) {
            let scale = min(1, Double(maxSide) / Double(max(image.width, image.height, 1)))
            let width = max(1, Int(Double(image.width) * scale)), height = max(1, Int(Double(image.height) * scale))
            var bytes = [UInt8](repeating: 255, count: width * height * 4)
            bytes.withUnsafeMutableBytes { buffer in
                guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                              bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
                context.setFillColor(CGColor(gray: 1, alpha: 1))
                context.fill(CGRect(x: 0, y: 0, width: width, height: height))
                context.interpolationQuality = .medium
                context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            }
            self.init(width: width, height: height, bytes: bytes)
        }
    }

    /// Фон и ровность для реплики.
    public static func paint(_ block: ComicTextBlock, aspect: Double, pixels: Pixels) -> (ComicColor, Bool) {
        let w = Double(pixels.width), h = Double(pixels.height)
        let pad = block.glyphSize * 0.4
        let outer = block.rect.insetBy(dx: -pad / max(aspect, 0.05), dy: -pad)
        let x0 = max(0, Int(outer.minX * w)), x1 = min(pixels.width, Int((outer.maxX * w).rounded(.up)))
        let y0 = max(0, Int(outer.minY * h)), y1 = min(pixels.height, Int((outer.maxY * h).rounded(.up)))
        guard x0 < x1, y0 < y1 else { return (.white, false) }
        let lines = block.lines.map { line in
            CGRect(x: line.minX * w - 1, y: line.minY * h - 1, width: line.width * w + 2, height: line.height * h + 2)
        }
        // Не больше ~4000 точек: шаг по сетке.
        let area = (x1 - x0) * (y1 - y0)
        let step = max(1, Int(Double(area / 4000).squareRoot()))
        var reds: [UInt8] = [], greens: [UInt8] = [], blues: [UInt8] = []
        var y = y0
        while y < y1 {
            var x = x0
            while x < x1 {
                let point = CGPoint(x: Double(x) + 0.5, y: Double(y) + 0.5)
                if !lines.contains(where: { $0.contains(point) }) {
                    let offset = (y * pixels.width + x) * 4
                    reds.append(pixels.bytes[offset])
                    greens.append(pixels.bytes[offset + 1])
                    blues.append(pixels.bytes[offset + 2])
                }
                x += step
            }
            y += step
        }
        guard !reds.isEmpty else { return (.white, false) }
        let red = median(reds), green = median(greens), blue = median(blues)
        // Ровный — если почти все точки рядом с медианой (облачко), а не рисунок.
        var close = 0
        for index in reds.indices {
            let distance = abs(Int(reds[index]) - Int(red)) + abs(Int(greens[index]) - Int(green)) + abs(Int(blues[index]) - Int(blue))
            if distance <= 60 { close += 1 }
        }
        let uniform = Double(close) / Double(reds.count) >= 0.85
        return (ComicColor(red: Double(red) / 255, green: Double(green) / 255, blue: Double(blue) / 255), uniform)
    }

    /// Ровное нутро облачка вокруг строк: рамка строк раздвигается по точке в каждую
    /// сторону, пока новая кромка почти вся (97%) цвета фона; не дальше трёх знаков
    /// в сторону. На эллипсе останавливается, когда углы упираются в контур, — выходит
    /// вписанный прямоугольник. Немного отступает от найденного края.
    public static func area(of block: ComicTextBlock, background: ComicColor, aspect: Double, pixels: Pixels) -> CGRect? {
        let w = Double(pixels.width), h = Double(pixels.height)
        var x0 = Int((block.rect.minX * w).rounded(.down)), x1 = Int((block.rect.maxX * w).rounded(.up))
        var y0 = Int((block.rect.minY * h).rounded(.down)), y1 = Int((block.rect.maxY * h).rounded(.up))
        x0 = max(0, x0); y0 = max(0, y0); x1 = min(pixels.width - 1, x1); y1 = min(pixels.height - 1, y1)
        guard x0 < x1, y0 < y1 else { return nil }
        let glyph = max(block.glyphSize * h, 2)
        let limit = Int(glyph * 3)
        let target = (Int(background.red * 255), Int(background.green * 255), Int(background.blue * 255))
        func matches(_ x: Int, _ y: Int) -> Bool {
            let offset = (y * pixels.width + x) * 4
            let distance = abs(Int(pixels.bytes[offset]) - target.0) + abs(Int(pixels.bytes[offset + 1]) - target.1)
                + abs(Int(pixels.bytes[offset + 2]) - target.2)
            return distance <= 48
        }
        func clean(row y: Int) -> Bool {
            guard (0..<pixels.height).contains(y) else { return false }
            let good = (x0...x1).filter { matches($0, y) }.count
            return Double(good) >= Double(x1 - x0 + 1) * 0.97
        }
        func clean(column x: Int) -> Bool {
            guard (0..<pixels.width).contains(x) else { return false }
            let good = (y0...y1).filter { matches(x, $0) }.count
            return Double(good) >= Double(y1 - y0 + 1) * 0.97
        }
        var grown = (left: 0, right: 0, top: 0, bottom: 0)
        var open = (left: true, right: true, top: true, bottom: true)
        while open.left || open.right || open.top || open.bottom {
            if open.top { if grown.top < limit, clean(row: y0 - 1) { y0 -= 1; grown.top += 1 } else { open.top = false } }
            if open.bottom { if grown.bottom < limit, clean(row: y1 + 1) { y1 += 1; grown.bottom += 1 } else { open.bottom = false } }
            if open.left { if grown.left < limit, clean(column: x0 - 1) { x0 -= 1; grown.left += 1 } else { open.left = false } }
            if open.right { if grown.right < limit, clean(column: x1 + 1) { x1 += 1; grown.right += 1 } else { open.right = false } }
        }
        // Отступ от края, но не внутрь строк.
        let inset = glyph * 0.15
        var area = CGRect(x: Double(x0) + inset, y: Double(y0) + inset,
                          width: Double(x1 - x0 + 1) - inset * 2, height: Double(y1 - y0 + 1) - inset * 2)
        area = CGRect(x: area.minX / w, y: area.minY / h, width: area.width / w, height: area.height / h).union(block.rect)
        return area
    }

    static func median(_ values: [UInt8]) -> UInt8 {
        var counts = [Int](repeating: 0, count: 256)
        for value in values { counts[Int(value)] += 1 }
        var seen = 0
        for (value, count) in counts.enumerated() {
            seen += count
            if seen * 2 >= values.count { return UInt8(value) }
        }
        return 255
    }
}

// MARK: - Языки

/// Языки распознавания и перевода для комикса.
public enum ComicTranslationLanguages {
    /// Код языка книги (ComicInfo `LanguageISO`, OPDS, «jpn», «ja-JP») → BCP 47 для перевода.
    public static func source(of language: String?) -> String? {
        guard let raw = language?.trimmingCharacters(in: .whitespaces).lowercased(), !raw.isEmpty else { return nil }
        let parts = raw.split(whereSeparator: { $0 == "-" || $0 == "_" }).map(String.init)
        guard let head = parts.first else { return nil }
        let threeLetter: [String: String] = [
            "jpn": "ja", "kor": "ko", "zho": "zh", "chi": "zh", "eng": "en", "rus": "ru", "ukr": "uk", "fra": "fr", "fre": "fr",
            "deu": "de", "ger": "de", "spa": "es", "ita": "it", "por": "pt", "tha": "th", "vie": "vi",
        ]
        let code = threeLetter[head] ?? head
        guard code.count == 2 else { return nil }
        if code == "zh" {
            // Без письменности — упрощённый; «zh-TW», «zh-HK», «zh-Hant» — традиционный.
            let rest = parts.dropFirst().joined(separator: "-")
            return ["tw", "hk", "mo", "hant"].contains(where: { rest.contains($0) }) ? "zh-Hant" : "zh-Hans"
        }
        return code
    }

    /// Языки для распознавателя: язык книги первым и английский (вывески, звуки);
    /// неизвестен — пусто: распознаватель определит сам.
    public static func recognition(for source: String?) -> [String] {
        guard let source else { return [] }
        let codes: [String: String] = [
            "ja": "ja-JP", "ko": "ko-KR", "zh-Hans": "zh-Hans", "zh-Hant": "zh-Hant", "en": "en-US", "ru": "ru-RU",
            "uk": "uk-UA", "fr": "fr-FR", "de": "de-DE", "es": "es-ES", "it": "it-IT", "pt": "pt-BR", "th": "th-TH",
            "vi": "vi-VT",
        ]
        guard let code = codes[source] else { return [] }
        return code == "en-US" ? [code] : [code, "en-US"]
    }

    /// Ключ для папки кэша: только буквы, цифры и дефис.
    public static func key(_ code: String?) -> String {
        let safe = (code ?? "auto").filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
        return safe.isEmpty ? "auto" : safe
    }
}
