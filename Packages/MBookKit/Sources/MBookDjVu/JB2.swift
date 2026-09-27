import Foundation

/// Символ JB2: двухцветная картинка, строки сверху вниз, байт на пиксель (0/1).
public final class JB2Shape: @unchecked Sendable {
    public let width: Int
    public let height: Int
    public let pixels: [UInt8]
    /// Рамка чёрных пикселей в координатах JB2 (строки снизу вверх, края
    /// включительно). У пустого символа right = top = −1. Совпавшие символы
    /// совмещаются, меряются и ставятся по этой рамке, а не по всей картинке.
    let box: (left: Int, right: Int, bottom: Int, top: Int)

    init(width: Int, height: Int, pixels: [UInt8]) {
        self.width = width
        self.height = height
        self.pixels = pixels
        // Рамка по строкам: первая/последняя строка с чернилами и крайние столбцы.
        var top = -1, bottom = 0, left = width, right = -1
        pixels.withUnsafeBufferPointer { raw in
            var lowest = -1
            for row in 0..<height {
                let line = raw.baseAddress! + row * width
                var first = -1, last = -1
                for x in 0..<width where line[x] != 0 {
                    if first < 0 { first = x }
                    last = x
                }
                guard first >= 0 else { continue }
                if top < 0 { top = height - 1 - row }
                lowest = row
                left = min(left, first)
                right = max(right, last)
            }
            if lowest >= 0 { bottom = height - 1 - lowest }
        }
        if right < 0 { left = 0 }
        box = (left, right, bottom, top)
    }

    var boxWidth: Int { box.right - box.left + 1 }
    var boxHeight: Int { box.top - box.bottom + 1 }
}

/// Словарь символов (Djbz) — общий для нескольких страниц.
public final class JB2Dictionary: @unchecked Sendable {
    public let shapes: [JB2Shape]

    init(shapes: [JB2Shape]) {
        self.shapes = shapes
    }
}

/// Маска страницы (Sjbz): размер и символы, расставленные по местам.
/// `left` и `bottom` — в координатах JB2: от левого нижнего угла, с нуля.
public struct JB2Image: Sendable {
    public struct Blit: Sendable {
        public let shape: JB2Shape
        public let left: Int
        public let bottom: Int
    }

    public let width: Int
    public let height: Int
    public let blits: [Blit]
}

/// Декодер JB2 (DjVu3 Spec, приложение «JB2 coding»): поток записей, все поля
/// закодированы ZP-кодером; числа — «многозначным расширением» (дерево
/// двоичных решений со своими контекстами), картинки символов — по шаблону
/// соседей (прямо) или по соседям и совпавшему символу из библиотеки (уточнение).
struct JB2Decoder {
    private enum Record: Int {
        case startOfData = 0, newMark, newMarkLibraryOnly, newMarkImageOnly
        case matchedRefine, matchedRefineLibraryOnly, matchedRefineImageOnly, matchedCopy
        case nonMarkData, requiredDictOrReset, comment, endOfData
    }

    static let bigPositive = 262_142
    static let bigNegative = -262_143

    private var zp: ZPDecoder
    // Дерево контекстов для чисел: у ячейки два потомка (решение 0/1).
    // Ячейки 1…holders — «держатели» корней именованных контекстов.
    private var cellBits: [UInt8] = []
    private var cellChildren: [Int32] = []
    private var bitContexts = [UInt8](repeating: 0, count: 1024)
    private var crossContexts = [UInt8](repeating: 0, count: 2048)
    private var offsetTypeContext: UInt8 = 0
    private var refinementContext: UInt8 = 0

    // Именованные контексты чисел.
    private enum Num: Int, CaseIterable {
        case recordType = 1, imageSize, matchIndex, sizeX, sizeY, relSizeX, relSizeY
        case absLocX, absLocY, relLocXCurrent, relLocYCurrent, relLocXLast, relLocYLast
        case commentLength, commentByte, inheritedCount
    }

    // Состояние раскладки строк.
    private var lastLeft = 0
    private var lastRight = 0
    private var lastBottom = 0
    private var lastRowLeft = 0
    private var lastRowBottom = 0
    private var shortList = [0, 0, 0]
    private var shortListPosition = 0

    init(data: some Collection<UInt8>) {
        zp = ZPDecoder(data)
        resetNumbers()
    }

    private mutating func resetNumbers() {
        let holders = Num.allCases.count + 1
        cellBits = [UInt8](repeating: 0, count: holders)
        cellChildren = [Int32](repeating: 0, count: holders * 2)
    }

    /// Многозначное число из [low, high].
    private mutating func number(_ context: Num, _ lowBound: Int, _ highBound: Int) throws -> Int {
        guard lowBound <= highBound else { throw DjVuError.corrupted("JB2: пустой диапазон") }
        var low = lowBound
        var high = highBound
        var negative = false
        var cutoff = 0
        var phase = 1
        var range = Int.max
        var slot = context.rawValue * 2 + 1
        while range != 1 {
            var cell = Int(cellChildren[slot])
            if cell == 0 {
                cell = cellBits.count
                guard cell < 4_000_000 else { throw DjVuError.corrupted("JB2: переполнение контекстов") }
                cellBits.append(0)
                cellChildren.append(0)
                cellChildren.append(0)
                cellChildren[slot] = Int32(cell)
            }
            let decision = low >= cutoff || (high >= cutoff && zp.decode(&cellBits[cell]) != 0)
            slot = cell * 2 + (decision ? 1 : 0)
            switch phase {
            case 1:
                negative = !decision
                if negative {
                    let temp = -low - 1
                    low = -high - 1
                    high = temp
                }
                phase = 2
                cutoff = 1
            case 2:
                if !decision {
                    phase = 3
                    range = (cutoff + 1) / 2
                    if range == 1 { cutoff = 0 } else { cutoff -= range / 2 }
                } else {
                    cutoff += cutoff + 1
                }
            default:
                range /= 2
                if range != 1 {
                    if !decision { cutoff -= range / 2 } else { cutoff += range / 2 }
                } else if !decision {
                    cutoff -= 1
                }
            }
        }
        return negative ? -cutoff - 1 : cutoff
    }

    // MARK: - Картинки символов

    /// Прямое кодирование: контекст — 10 уже известных соседей (3 пикселя
    /// через строку выше, 5 — строкой выше, 2 — слева в текущей строке).
    private mutating func directBitmap(width: Int, height: Int) throws -> JB2Shape {
        guard width >= 0, height >= 0, width * height <= 64_000_000 else { throw DjVuError.corrupted("JB2: символ \(width)×\(height)") }
        if width == 0 || height == 0 { return JB2Shape(width: width, height: height, pixels: []) }
        let stride = width + 5
        var buffer = [UInt8](repeating: 0, count: (height + 3) * stride)
        buffer.withUnsafeMutableBufferPointer { raw in
            let buf = raw.baseAddress!
            bitContexts.withUnsafeMutableBufferPointer { contexts in
                let ctx = contexts.baseAddress!
                for row in 0..<height {
                    let up2 = buf + row * stride + 2
                    let up1 = up2 + stride
                    let cur = up1 + stride
                    var context = (Int(up2[-1]) << 9) | (Int(up2[0]) << 8) | (Int(up2[1]) << 7)
                        | (Int(up1[-2]) << 6) | (Int(up1[-1]) << 5) | (Int(up1[0]) << 4) | (Int(up1[1]) << 3) | (Int(up1[2]) << 2)
                        | (Int(cur[-2]) << 1) | Int(cur[-1])
                    for x in 0..<width {
                        let bit = zp.decode(&ctx[context])
                        cur[x] = UInt8(bit)
                        context = ((context << 1) & 0x37A) | (Int(up1[x + 3]) << 2) | (Int(up2[x + 2]) << 7) | bit
                    }
                }
            }
        }
        var pixels = [UInt8](repeating: 0, count: width * height)
        for row in 0..<height {
            let source = (row + 2) * stride + 2
            pixels.withUnsafeMutableBufferPointer { out in
                buffer.withUnsafeBufferPointer { src in
                    (out.baseAddress! + row * width).update(from: src.baseAddress! + source, count: width)
                }
            }
        }
        return JB2Shape(width: width, height: height, pixels: pixels)
    }

    /// Уточнение по совпавшему символу: 4 соседа в новом символе и 7 пикселей
    /// совпавшего, совмещённого по центрам (при чётном размере — левый из двух
    /// центральных столбцов и нижняя из двух центральных строк).
    private mutating func refinedBitmap(width: Int, height: Int, matching: JB2Shape) throws -> JB2Shape {
        guard width >= 0, height >= 0, width * height <= 64_000_000 else { throw DjVuError.corrupted("JB2: символ \(width)×\(height)") }
        if width == 0 || height == 0 { return JB2Shape(width: width, height: height, pixels: []) }
        // Центры: у нового символа — вся картинка, у совпавшего — рамка чернил.
        // Строки JB2 идут снизу вверх; dy пересчитан на строки сверху вниз.
        let box = matching.box
        let dx = (box.right - matching.boxWidth / 2) - (width - 1) / 2
        let bottomUpShift = (box.top - matching.boxHeight / 2) - (height - 1) / 2
        let dy = matching.height - height - bottomUpShift
        // Окно совпавшего символа под новый: строки dy−1…dy+height, столбцы
        // dx−1…dx+width+1, за краями — белое. Индекс окна (строка + 1, столбец + 1).
        let windowStride = width + 4
        var window = [UInt8](repeating: 0, count: (height + 2) * windowStride)
        for row in 0..<(height + 2) {
            let sourceRow = row - 1 + dy
            guard sourceRow >= 0, sourceRow < matching.height else { continue }
            let first = max(0, 1 - dx), last = min(windowStride, matching.width + 1 - dx)
            guard first < last else { continue }
            for index in first..<last { window[row * windowStride + index] = matching.pixels[sourceRow * matching.width + index - 1 + dx] }
        }
        let stride = width + 4
        var buffer = [UInt8](repeating: 0, count: (height + 1) * stride)
        buffer.withUnsafeMutableBufferPointer { raw in
            window.withUnsafeBufferPointer { matched in
                crossContexts.withUnsafeMutableBufferPointer { contexts in
                    let ctx = contexts.baseAddress!
                    for row in 0..<height {
                        let up1 = raw.baseAddress! + row * stride + 1
                        let cur = up1 + stride
                        let xu = matched.baseAddress! + row * windowStride + 1
                        let xm = xu + windowStride
                        let xd = xm + windowStride
                        var context = (Int(up1[-1]) << 10) | (Int(up1[0]) << 9) | (Int(up1[1]) << 8)
                            | (Int(cur[-1]) << 7) | (Int(xu[0]) << 6)
                            | (Int(xm[-1]) << 5) | (Int(xm[0]) << 4) | (Int(xm[1]) << 3)
                            | (Int(xd[-1]) << 2) | (Int(xd[0]) << 1) | Int(xd[1])
                        for x in 0..<width {
                            let bit = zp.decode(&ctx[context])
                            cur[x] = UInt8(bit)
                            context = ((context << 1) & 0x636) | (Int(up1[x + 2]) << 8) | (Int(xu[x + 1]) << 6)
                                | (Int(xm[x + 2]) << 3) | Int(xd[x + 2]) | (bit << 7)
                        }
                    }
                }
            }
        }
        var pixels = [UInt8](repeating: 0, count: width * height)
        pixels.withUnsafeMutableBufferPointer { out in
            buffer.withUnsafeBufferPointer { source in
                for row in 0..<height {
                    (out.baseAddress! + row * width).update(from: source.baseAddress! + (row + 1) * stride + 1, count: width)
                }
            }
        }
        return JB2Shape(width: width, height: height, pixels: pixels)
    }

    // MARK: - Раскладка

    private mutating func startLayout(width: Int, height: Int) {
        lastLeft = width + 1
        lastRowLeft = 0
        lastRowBottom = height
        lastRight = 0
        lastBottom = height
        fillShortList(height)
    }

    private mutating func fillShortList(_ value: Int) {
        shortList = [value, value, value]
        shortListPosition = 0
    }

    /// Базовая линия — медиана трёх последних низов символов строки.
    private mutating func updateShortList(_ value: Int) -> Int {
        shortListPosition = (shortListPosition + 1) % 3
        shortList[shortListPosition] = value
        let a = shortList[0], b = shortList[1], c = shortList[2]
        return max(min(a, b), min(max(a, b), c))
    }

    /// Место символа относительно предыдущего: новая строка — от первого
    /// символа прошлой строки, та же строка — от правого края предыдущего.
    private mutating func relativeLocation(width: Int, height: Int) throws -> (left: Int, bottom: Int) {
        let newRow = zp.decode(&offsetTypeContext) != 0
        var left: Int
        var bottom: Int
        if newRow {
            let dx = try number(.relLocXLast, Self.bigNegative, Self.bigPositive)
            let dy = try number(.relLocYLast, Self.bigNegative, Self.bigPositive)
            left = lastRowLeft + dx
            let top = lastRowBottom + dy
            bottom = top - height + 1
            lastLeft = left
            lastRowLeft = left
            lastRight = left + width - 1
            lastBottom = bottom
            lastRowBottom = bottom
            fillShortList(bottom)
        } else {
            let dx = try number(.relLocXCurrent, Self.bigNegative, Self.bigPositive)
            let dy = try number(.relLocYCurrent, Self.bigNegative, Self.bigPositive)
            left = lastRight + dx
            bottom = lastBottom + dy
            lastLeft = left
            lastRight = left + width - 1
            lastBottom = updateShortList(bottom)
        }
        return (left - 1, bottom - 1)
    }

    // MARK: - Поток записей

    struct Result {
        var width = 0
        var height = 0
        var library: [JB2Shape] = []
        var blits: [JB2Image.Blit] = []
    }

    /// Разбор потока. `inherited` — общий словарь (INCL → Djbz): его символы
    /// идут в библиотеке первыми, если поток начинается с записи «нужен словарь».
    mutating func decode(inherited: (Int) throws -> [JB2Shape]) throws -> Result {
        var result = Result()
        var started = false
        var records = 0
        while true {
            records += 1
            guard records < 10_000_000 else { throw DjVuError.corrupted("JB2: бесконечный поток") }
            guard let record = Record(rawValue: try number(.recordType, 0, 11)) else { throw DjVuError.corrupted("JB2: тип записи") }
            if !started, record != .startOfData, record != .requiredDictOrReset, record != .comment {
                throw DjVuError.corrupted("JB2: нет начала")
            }
            switch record {
            case .startOfData:
                result.width = try number(.imageSize, 0, Self.bigPositive)
                result.height = try number(.imageSize, 0, Self.bigPositive)
                _ = zp.decode(&refinementContext)
                startLayout(width: result.width, height: result.height)
                started = true
            case .newMark, .newMarkLibraryOnly, .newMarkImageOnly:
                let width = try number(.sizeX, 0, Self.bigPositive)
                let height = try number(.sizeY, 0, Self.bigPositive)
                let shape = try directBitmap(width: width, height: height)
                if record != .newMarkLibraryOnly {
                    let place = try relativeLocation(width: width, height: height)
                    result.blits.append(.init(shape: shape, left: place.left, bottom: place.bottom))
                }
                if record != .newMarkImageOnly { result.library.append(shape) }
            case .matchedRefine, .matchedRefineLibraryOnly, .matchedRefineImageOnly:
                let matching = try matched(result.library)
                let width = matching.boxWidth + (try number(.relSizeX, Self.bigNegative, Self.bigPositive))
                let height = matching.boxHeight + (try number(.relSizeY, Self.bigNegative, Self.bigPositive))
                let shape = try refinedBitmap(width: width, height: height, matching: matching)
                if record != .matchedRefineLibraryOnly {
                    let place = try relativeLocation(width: width, height: height)
                    result.blits.append(.init(shape: shape, left: place.left, bottom: place.bottom))
                }
                if record != .matchedRefineImageOnly { result.library.append(shape) }
            case .matchedCopy:
                // Копия ставится по рамке чернил, картинка — со сдвигом рамки.
                let shape = try matched(result.library)
                let place = try relativeLocation(width: shape.boxWidth, height: shape.boxHeight)
                result.blits.append(.init(shape: shape, left: place.left - shape.box.left, bottom: place.bottom - shape.box.bottom))
            case .nonMarkData:
                let width = try number(.sizeX, 0, Self.bigPositive)
                let height = try number(.sizeY, 0, Self.bigPositive)
                let shape = try directBitmap(width: width, height: height)
                let left = try number(.absLocX, 1, max(result.width, 1))
                let top = try number(.absLocY, 1, max(result.height, 1))
                result.blits.append(.init(shape: shape, left: left - 1, bottom: top - height))
            case .requiredDictOrReset:
                if !started {
                    let count = try number(.inheritedCount, 0, Self.bigPositive)
                    result.library = try inherited(count)
                } else {
                    resetNumbers()
                }
            case .comment:
                let length = try number(.commentLength, 0, Self.bigPositive)
                for _ in 0..<length { _ = try number(.commentByte, 0, 255) }
            case .endOfData:
                return result
            }
        }
    }

    private mutating func matched(_ library: [JB2Shape]) throws -> JB2Shape {
        guard !library.isEmpty else { throw DjVuError.corrupted("JB2: пустая библиотека") }
        let index = try number(.matchIndex, 0, library.count - 1)
        return library[index]
    }
}

extension JB2Image {
    /// Маска страницы из Sjbz; `dictionary` отдаёт общий словарь по INCL.
    static func decode(_ data: some Collection<UInt8>, dictionary: () throws -> JB2Dictionary?) throws -> JB2Image {
        var decoder = JB2Decoder(data: data)
        let result = try decoder.decode { count in
            guard let shared = try dictionary(), shared.shapes.count >= count else {
                throw DjVuError.corrupted("JB2: нет общего словаря символов")
            }
            return Array(shared.shapes.prefix(count))
        }
        guard result.width > 0, result.height > 0 else { throw DjVuError.corrupted("JB2: пустая маска") }
        return JB2Image(width: result.width, height: result.height, blits: result.blits)
    }
}

extension JB2Dictionary {
    static func decode(_ data: some Collection<UInt8>, parent: () throws -> JB2Dictionary?) throws -> JB2Dictionary {
        var decoder = JB2Decoder(data: data)
        let result = try decoder.decode { count in
            guard let shared = try parent(), shared.shapes.count >= count else {
                throw DjVuError.corrupted("JB2: нет вложенного словаря")
            }
            return Array(shared.shapes.prefix(count))
        }
        return JB2Dictionary(shapes: result.library)
    }
}
