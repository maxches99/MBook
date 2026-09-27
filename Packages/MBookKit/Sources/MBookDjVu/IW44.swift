import Foundation

/// Один канал IW44 (яркость или цветность): коэффициенты вейвлета блоками
/// 32×32 и состояние прогрессивного декодирования между кусками (BG44/FG44
/// идут несколькими chunk'ами, каждый добавляет «срезы» точности).
final class IW44Channel {
    let width: Int
    let height: Int
    let blocksWide: Int
    let blocksHigh: Int
    /// Коэффициенты блока подряд: 64 «ведра» по 16. Номер внутри блока —
    /// перемежение битов строки и столбца (см. `IW44Layout`).
    var coefficients: [Int32]

    private var quantLo: [Int32] = [0x004000, 0x008000, 0x008000, 0x010000,
                                    0x010000, 0x010000, 0x010000, 0x010000,
                                    0x010000, 0x010000, 0x010000, 0x010000,
                                    0x020000, 0x020000, 0x020000, 0x020000]
    private var quantHi: [Int32] = [0, 0x020000, 0x020000, 0x040000, 0x040000, 0x040000, 0x080000, 0x040000, 0x040000, 0x080000]
    private var currentBand = 0
    private var finished = false

    // Контексты ZP — живут между кусками.
    private var startContexts = [UInt8](repeating: 0, count: 32)
    private var bucketContexts = [UInt8](repeating: 0, count: 10 * 8)
    private var mantissaContext: UInt8 = 0
    private var rootContext: UInt8 = 0

    // Состояния коэффициентов и вёдер текущего блока.
    private static let zero: UInt8 = 1, active: UInt8 = 2, new: UInt8 = 4, unknown: UInt8 = 8
    private var coefficientState = [UInt8](repeating: 0, count: 256)
    private var bucketState = [UInt8](repeating: 0, count: 16)

    /// Полосы частот: первое ведро и число вёдер.
    static let bands: [(start: Int, count: Int)] = [(0, 1), (1, 1), (2, 1), (3, 1), (4, 4), (8, 4), (12, 4), (16, 16), (32, 16), (48, 16)]

    init(width: Int, height: Int) {
        self.width = width
        self.height = height
        blocksWide = (width + 31) / 32
        blocksHigh = (height + 31) / 32
        coefficients = [Int32](repeating: 0, count: blocksWide * blocksHigh * 1024)
    }

    /// Следующий срез: одна полоса во всех блоках. false — точность исчерпана.
    func decodeSlice(_ zp: inout ZPDecoder) -> Bool {
        guard !finished else { return false }
        if !isNullSlice() {
            let band = Self.bands[currentBand]
            let blocks = blocksWide * blocksHigh
            let threshold = quantHi[currentBand]
            let lo = quantLo
            var states = coefficientState
            var buckets = bucketState
            coefficients.withUnsafeMutableBufferPointer { coefficients in
                states.withUnsafeMutableBufferPointer { states in
                    buckets.withUnsafeMutableBufferPointer { buckets in
                        lo.withUnsafeBufferPointer { lo in
                            let work = Work(states: states.baseAddress!, buckets: buckets.baseAddress!,
                                            quantLo: lo.baseAddress!, threshold: threshold)
                            for block in 0..<blocks {
                                decodeBuckets(&zp, band: currentBand, block: coefficients.baseAddress! + block * 1024,
                                              first: band.start, count: band.count, work)
                            }
                        }
                    }
                }
            }
            coefficientState = states
        }
        // Порог полосы — вдвое меньше; после десятой полосы — следующий бит.
        quantHi[currentBand] >>= 1
        if currentBand == 0 { for index in 0..<16 { quantLo[index] >>= 1 } }
        currentBand += 1
        if currentBand == Self.bands.count {
            currentBand = 0
            if quantHi[Self.bands.count - 1] == 0 {
                finished = true
                return false
            }
        }
        return true
    }

    private func isNullSlice() -> Bool {
        if currentBand == 0 {
            var isNull = true
            for index in 0..<16 {
                let threshold = quantLo[index]
                coefficientState[index] = Self.zero
                if threshold > 0, threshold < 0x8000 {
                    coefficientState[index] = Self.unknown
                    isNull = false
                }
            }
            return isNull
        }
        let threshold = quantHi[currentBand]
        return !(threshold > 0 && threshold < 0x8000)
    }

    /// Указатели на рабочие массивы среза — горячий цикл без проверок границ.
    private struct Work {
        let states: UnsafeMutablePointer<UInt8>
        let buckets: UnsafeMutablePointer<UInt8>
        let quantLo: UnsafePointer<Int32>
        let threshold: Int32
    }

    private func decodeBuckets(_ zp: inout ZPDecoder, band: Int, block: UnsafeMutablePointer<Int32>, first: Int, count: Int,
                               _ work: Work) {
        let coefficientState = work.states
        let bucketState = work.buckets
        let quantLo = work.quantLo
        let zero = Self.zero, active = Self.active, new = Self.new, unknown = Self.unknown
        // Состояние коэффициентов: активен (уже ненулевой), неизвестен, вне игры.
        var blockState: UInt8 = 0
        if first > 0 {
            for bucket in 0..<count {
                var state: UInt8 = 0
                let values = block + (first + bucket) * 16
                let states = coefficientState + bucket * 16
                for index in 0..<16 {
                    let value: UInt8 = values[index] != 0 ? active : unknown
                    states[index] = value
                    state |= value
                }
                bucketState[bucket] = state
                blockState |= state
            }
        } else {
            for index in 0..<16 {
                var value = coefficientState[index]
                if value != zero {
                    value = block[index] != 0 ? active : unknown
                }
                coefficientState[index] = value
                blockState |= value
            }
            bucketState[0] = blockState
        }

        // Корневой бит: есть ли в полосе этого блока новые коэффициенты.
        if count < 16 || blockState & active != 0 {
            blockState |= new
        } else if blockState & unknown != 0 {
            if zp.decode(&rootContext) != 0 { blockState |= new }
        }

        if blockState & new != 0 {
            // Биты вёдер: контекст — сколько «родителей» уже ненулевые.
            for bucket in 0..<count where bucketState[bucket] & unknown != 0 {
                var context = 0
                if band > 0 {
                    let parent = block + (first + bucket) * 4
                    if parent[0] != 0 { context += 1 }
                    if parent[1] != 0 { context += 1 }
                    if parent[2] != 0 { context += 1 }
                    if context < 3, parent[3] != 0 { context += 1 }
                }
                if blockState & active != 0 { context |= 4 }
                if zp.decode(&bucketContexts[band * 8 + context]) != 0 { bucketState[bucket] |= new }
            }
            // Новые ненулевые коэффициенты и их знаки.
            var threshold = work.threshold
            for bucket in 0..<count where bucketState[bucket] & new != 0 {
                let values = block + (first + bucket) * 16
                let states = coefficientState + bucket * 16
                var gotcha = 0
                for index in 0..<16 where states[index] & unknown != 0 { gotcha += 1 }
                let activeBucket = bucketState[bucket] & active != 0
                for index in 0..<16 where states[index] & unknown != 0 {
                    if band == 0 { threshold = quantLo[index] }
                    var context = min(gotcha, 7)
                    if activeBucket { context |= 8 }
                    if zp.decode(&startContexts[context]) != 0 {
                        states[index] |= new
                        let half = threshold >> 1
                        let value = threshold + half - (half >> 2)
                        values[index] = zp.decodeIW() != 0 ? -value : value
                        gotcha = 0
                    } else if gotcha > 0 {
                        gotcha -= 1
                    }
                }
            }
        }

        // Уточнение уже активных коэффициентов — по биту на срез.
        if blockState & active != 0 {
            var threshold = work.threshold
            for bucket in 0..<count where bucketState[bucket] & active != 0 {
                let values = block + (first + bucket) * 16
                let states = coefficientState + bucket * 16
                for index in 0..<16 where states[index] & active != 0 {
                    let signed = values[index]
                    var value = abs(signed)
                    if band == 0 { threshold = quantLo[index] }
                    let small = value <= 3 * threshold
                    let bit = small ? zp.decode(&mantissaContext) : zp.decodeIW()
                    if small { value += threshold >> 2 }
                    value = bit != 0 ? value + (threshold >> 1) : value - threshold + (threshold >> 1)
                    values[index] = signed > 0 ? value : -value
                }
            }
        }
    }

    /// Восстановление картинки с шагом `subsample` (1, 2, 4, 8, 16): обратное
    /// преобразование останавливается на этом масштабе, берутся узлы сетки.
    /// Строки результата — сверху вниз; значения со знаком, −128…127.
    func reconstruct(subsample: Int) -> (width: Int, height: Int, pixels: [Int8]) {
        let step = max(1, min(subsample, 16))
        let stride = blocksWide * 32
        var plane = [Int32](repeating: 0, count: stride * blocksHigh * 32)
        let outWidth = (width + step - 1) / step
        let outHeight = (height + step - 1) / step
        var pixels = [Int8](repeating: 0, count: outWidth * outHeight)
        // Смещение каждого номера коэффициента внутри блока на плоскости.
        let offsets = IW44Layout.positions.map { Int($0.row) * stride + Int($0.column) }
        plane.withUnsafeMutableBufferPointer { buffer in
            let plane = buffer.baseAddress!
            coefficients.withUnsafeBufferPointer { coefficients in
                offsets.withUnsafeBufferPointer { offsets in
                    for blockRow in 0..<blocksHigh {
                        for blockColumn in 0..<blocksWide {
                            let block = coefficients.baseAddress! + (blockRow * blocksWide + blockColumn) * 1024
                            let origin = plane + blockRow * 32 * stride + blockColumn * 32
                            for index in 0..<1024 where block[index] != 0 { origin[offsets[index]] = block[index] }
                        }
                    }
                }
            }
            IW44Transform.backward(plane, width: width, height: height, stride: stride, downTo: step)
            pixels.withUnsafeMutableBufferPointer { output in
                for y in 0..<outHeight {
                    // Плоскость IW44 хранится снизу вверх.
                    let source = plane + (y * step) * stride
                    let target = output.baseAddress! + (outHeight - 1 - y) * outWidth
                    for x in 0..<outWidth {
                        let value = (source[x * step] + 32) >> 6
                        target[x] = Int8(max(-128, min(127, value)))
                    }
                }
            }
        }
        return (outWidth, outHeight, pixels)
    }
}

/// Место коэффициента в блоке 32×32: биты номера попеременно дают столбец и
/// строку от старших к младшим — номер 1 это (0, 16), 2 — (16, 0), 4 — (0, 8)…
enum IW44Layout {
    static let positions: [(row: UInt8, column: UInt8)] = (0..<1024).map { index in
        var row = 0
        var column = 0
        for level in 0..<5 {
            let weight = 16 >> level
            if index & (1 << (2 * level)) != 0 { column += weight }
            if index & (1 << (2 * level + 1)) != 0 { row += weight }
        }
        return (UInt8(row), UInt8(column))
    }
}

/// Вейвлет IW44 — лифтинг с интерполяцией Деслорье — Дюбюка на четыре точки:
/// прямое преобразование: нечётные −= прогноз по чётным, чётные += поправка по
/// нечётным. Обратное — в обратном порядке. На краях — линейная интерполяция,
/// за краем — повтор последнего чётного; в поправке отсутствующие соседи — 0.
enum IW44Transform {
    static func backward(_ plane: UnsafeMutablePointer<Int32>, width: Int, height: Int, stride: Int, downTo step: Int) {
        var scale = 16
        while scale >= step {
            // Сначала столбцы, затем строки — обратный порядок к кодированию.
            vertical(plane, width: width, height: height, stride: stride, scale: scale, inverse: true)
            var y = 0
            while y < height {
                inverse(plane + y * stride, count: (width - 1) / scale + 1, step: scale)
                y += scale
            }
            scale >>= 1
        }
    }

    static func forward(_ plane: UnsafeMutablePointer<Int32>, width: Int, height: Int, stride: Int) {
        var scale = 1
        while scale <= 16 {
            var y = 0
            while y < height {
                direct(plane + y * stride, count: (width - 1) / scale + 1, step: scale)
                y += scale
            }
            vertical(plane, width: width, height: height, stride: stride, scale: scale, inverse: false)
            scale <<= 1
        }
    }

    /// Лифтинг по столбцам, но строками целиком: те же формулы, что в
    /// `inverse`/`direct`, только память читается подряд, а не через строку.
    private static func vertical(_ plane: UnsafeMutablePointer<Int32>, width: Int, height: Int, stride: Int, scale: Int, inverse: Bool) {
        let n = (height - 1) / scale + 1
        guard n > 1 else { return }
        let zeros = UnsafeMutablePointer<Int32>.allocate(capacity: width)
        zeros.initialize(repeating: 0, count: width)
        defer { zeros.deallocate() }
        func row(_ k: Int) -> UnsafeMutablePointer<Int32> { plane + k * scale * stride }
        func updateRows() {
            var k = 0
            while k < n {
                let target = row(k)
                let m1 = k >= 1 ? row(k - 1) : zeros, p1 = k + 1 < n ? row(k + 1) : zeros
                let m3 = k >= 3 ? row(k - 3) : zeros, p3 = k + 3 < n ? row(k + 3) : zeros
                var x = 0
                while x < width {
                    let delta = (9 * (m1[x] + p1[x]) - m3[x] - p3[x] + 16) >> 5
                    target[x] += inverse ? -delta : delta
                    x += scale
                }
                k += 2
            }
        }
        func predictRows() {
            var k = 1
            while k < n {
                let target = row(k)
                var x = 0
                if k >= 3, k + 3 < n {
                    let m1 = row(k - 1), p1 = row(k + 1), m3 = row(k - 3), p3 = row(k + 3)
                    while x < width {
                        let delta = (9 * (m1[x] + p1[x]) - m3[x] - p3[x] + 8) >> 4
                        target[x] += inverse ? delta : -delta
                        x += scale
                    }
                } else {
                    let m1 = row(k - 1), p1 = k + 1 < n ? row(k + 1) : m1
                    while x < width {
                        let delta = (m1[x] + p1[x] + 1) >> 1
                        target[x] += inverse ? delta : -delta
                        x += scale
                    }
                }
                k += 2
            }
        }
        if inverse {
            updateRows()
            predictRows()
        } else {
            predictRows()
            updateRows()
        }
    }

    @inline(__always)
    private static func update(_ v: UnsafeMutablePointer<Int32>, _ k: Int, count n: Int, step: Int) -> Int32 {
        @inline(__always) func d(_ j: Int) -> Int32 { j >= 0 && j < n ? v[j * step] : 0 }
        return (9 * (d(k - 1) + d(k + 1)) - d(k - 3) - d(k + 3) + 16) >> 5
    }

    @inline(__always)
    private static func predict(_ v: UnsafeMutablePointer<Int32>, _ k: Int, count n: Int, step: Int) -> Int32 {
        if k >= 3, k + 3 < n {
            return (9 * (v[(k - 1) * step] + v[(k + 1) * step]) - v[(k - 3) * step] - v[(k + 3) * step] + 8) >> 4
        }
        let left = v[(k - 1) * step]
        let right = k + 1 < n ? v[(k + 1) * step] : left
        return (left + right + 1) >> 1
    }

    static func inverse(_ v: UnsafeMutablePointer<Int32>, count n: Int, step: Int) {
        guard n > 1 else { return }
        // Края — общими формулами, середина — без проверок соседей.
        var k = 0
        while k < n {
            if k >= 4, k + 3 < n {
                let s = step
                var p = v + k * s
                while k + 3 < n {
                    p[0] -= (9 * (p[-s] + p[s]) - p[-3 * s] - p[3 * s] + 16) >> 5
                    p += 2 * s
                    k += 2
                }
                continue
            }
            v[k * step] -= update(v, k, count: n, step: step)
            k += 2
        }
        k = 1
        while k < n {
            if k >= 3, k + 3 < n {
                let s = step
                var p = v + k * s
                while k + 3 < n {
                    p[0] += (9 * (p[-s] + p[s]) - p[-3 * s] - p[3 * s] + 8) >> 4
                    p += 2 * s
                    k += 2
                }
                continue
            }
            v[k * step] += predict(v, k, count: n, step: step)
            k += 2
        }
    }

    static func direct(_ v: UnsafeMutablePointer<Int32>, count n: Int, step: Int) {
        guard n > 1 else { return }
        var k = 1
        while k < n {
            v[k * step] -= predict(v, k, count: n, step: step)
            k += 2
        }
        k = 0
        while k < n {
            v[k * step] += update(v, k, count: n, step: step)
            k += 2
        }
    }
}

/// Картинка IW44 (BG44, FG44): яркость и, если есть, цветность; куски
/// добавляются по мере чтения страницы.
final class IW44Image {
    private(set) var luma: IW44Channel?
    private var cb: IW44Channel?
    private var cr: IW44Channel?
    private var chromaDelay = 0
    private var chromaHalf = false
    private var serial = 0
    private var slice = 0

    var width: Int { luma?.width ?? 0 }
    var height: Int { luma?.height ?? 0 }
    var isColor: Bool { cb != nil }

    func append(_ chunk: some Collection<UInt8>) throws {
        let bytes = Array(chunk)
        guard bytes.count >= 2 else { throw DjVuError.corrupted("IW44: короткий кусок") }
        guard Int(bytes[0]) == serial else { throw DjVuError.corrupted("IW44: куски не по порядку") }
        let slices = Int(bytes[1])
        var offset = 2
        if serial == 0 {
            guard bytes.count >= 9 else { throw DjVuError.corrupted("IW44: короткий заголовок") }
            let major = bytes[2]
            let minor = bytes[3]
            guard major & 0x7F == 1 else { throw DjVuError.unsupported("IW44 версии \(major & 0x7F)") }
            let width = Int(bytes[4]) << 8 | Int(bytes[5])
            let height = Int(bytes[6]) << 8 | Int(bytes[7])
            offset = 8
            if minor >= 2 {
                chromaDelay = Int(bytes[8] & 0x7F)
                chromaHalf = bytes[8] & 0x80 == 0
                offset = 9
            }
            guard width > 0, height > 0 else { throw DjVuError.corrupted("IW44: пустая картинка") }
            luma = IW44Channel(width: width, height: height)
            if major & 0x80 == 0 {
                cb = IW44Channel(width: width, height: height)
                cr = IW44Channel(width: width, height: height)
            }
        }
        guard let luma else { throw DjVuError.corrupted("IW44: нет первого куска") }
        var zp = ZPDecoder(bytes[offset...])
        let last = slice + slices
        var more = true
        while more, slice < last {
            more = luma.decodeSlice(&zp)
            if let cb, let cr, chromaDelay <= slice {
                more = cb.decodeSlice(&zp) || more
                more = cr.decodeSlice(&zp) || more
            }
            slice += 1
        }
        serial += 1
    }

    /// Пиксели RGB (или серые, повторённые в три канала) с шагом `subsample`.
    func rgb(subsample: Int) -> (width: Int, height: Int, pixels: [UInt8])? {
        guard let luma else { return nil }
        let y = luma.reconstruct(subsample: subsample)
        var pixels = [UInt8](repeating: 0, count: y.width * y.height * 3)
        guard let cb, let cr else {
            for index in 0..<(y.width * y.height) {
                let value = UInt8(Int(y.pixels[index]) + 128)
                pixels[index * 3] = value
                pixels[index * 3 + 1] = value
                pixels[index * 3 + 2] = value
            }
            return (y.width, y.height, pixels)
        }
        // Цветность «вполовину» восстанавливается на шаг грубее и тиражируется.
        let chromaStep = chromaHalf ? max(subsample, 2) : subsample
        let factor = chromaStep / max(subsample, 1)
        let b = cb.reconstruct(subsample: chromaStep)
        let r = cr.reconstruct(subsample: chromaStep)
        let chromaColumns = (0..<y.width).map { min($0 / factor, b.width - 1) }
        pixels.withUnsafeMutableBufferPointer { output in
            y.pixels.withUnsafeBufferPointer { luma in
                b.pixels.withUnsafeBufferPointer { blueChannel in
                    r.pixels.withUnsafeBufferPointer { redChannel in
                        for row in 0..<y.height {
                            // Тиражирование — в координатах IW44 (снизу вверх).
                            let bottomUp = y.height - 1 - row
                            let chromaRow = (b.height - 1 - min(bottomUp / factor, b.height - 1)) * b.width
                            var target = output.baseAddress! + row * y.width * 3
                            let source = luma.baseAddress! + row * y.width
                            for column in 0..<y.width {
                                let chroma = chromaRow + chromaColumns[column]
                                let luminance = Int(source[column])
                                let blue = Int(blueChannel[chroma])
                                let red = Int(redChannel[chroma])
                                // Преобразование YCbCr → RGB из спецификации IW44.
                                let t2 = red + (red >> 1)
                                let t3 = luminance + 128 - (blue >> 2)
                                target[0] = UInt8(max(0, min(255, luminance + 128 + t2)))
                                target[1] = UInt8(max(0, min(255, t3 - (t2 >> 1))))
                                target[2] = UInt8(max(0, min(255, t3 + (blue << 1))))
                                target += 3
                            }
                        }
                    }
                }
            }
        }
        return (y.width, y.height, pixels)
    }
}
