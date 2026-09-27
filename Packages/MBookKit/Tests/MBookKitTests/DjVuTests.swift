import CoreGraphics
import Foundation
import MBookDomain
import Testing
@testable import MBookDjVu
@testable import MBookFormats
@testable import MBookLibrary

// Образцов DjVu в системе нет (c44/cjb2 не установлены), поэтому файлы
// собираются здесь же: кодировщики ZP, BZZ, JB2 и IW44 ниже — зеркала
// декодеров, написанные по тем же правилам формата.

// MARK: - Кодировщик ZP

/// Кодировщик ZP для тестов. Держит нижнюю границу интервала `low` точным
/// двоичным числом (бит j весит 2^(15−j)): MPS поднимает её на `z − a` в
/// текущем масштабе, LPS оставляет, перенормировка лишь меняет масштаб.
/// В конце — число чуть выше `low`; хвост из единиц (им декодер добивает
/// поток) остаётся внутри интервала.
struct ZPEncoder {
    private var a: UInt32 = 0
    private var shifts = 0
    private var low: [UInt8] = []
    private let table = ZPTable.pointers

    private mutating func addOne(at position: Int) {
        if low.count <= position { low += [UInt8](repeating: 0, count: position + 1 - low.count) }
        var index = position
        while low[index] == 1 {
            low[index] = 0
            index -= 1
        }
        low[index] = 1
    }

    private mutating func raise(by value: UInt32) {
        var rest = value
        var bit = 0
        while rest != 0 {
            if rest & 1 != 0 { addOne(at: 15 + shifts - bit) }
            rest >>= 1
            bit += 1
        }
    }

    private mutating func renormalize() {
        while a >= 0x8000 {
            a = (a << 1) & 0xFFFF
            shifts += 1
        }
    }

    mutating func encode(_ bit: Int, _ context: inout UInt8) {
        let state = Int(context)
        var z = a + table.p[state]
        if z >= 0x8000 { z = min(z, 0x6000 + ((z + a) >> 2)) }
        if bit == state & 1 {
            if z >= 0x8000, a >= table.m[state] { context = table.up[state] }
            raise(by: z - a)
            a = z
        } else {
            context = table.dn[state]
            a += 0x10000 - z
        }
        renormalize()
    }

    mutating func encodeRaw(_ bit: Int) { simple(bit, z: 0x8000 + (a >> 1)) }
    mutating func encodeIW(_ bit: Int) { simple(bit, z: 0x8000 + ((a + a + a) >> 3)) }

    private mutating func simple(_ bit: Int, z: UInt32) {
        if bit == 0 {
            raise(by: z - a)
            a = z
        } else {
            a += 0x10000 - z
        }
        renormalize()
    }

    func finish() -> [UInt8] {
        var copy = self
        let last = 15 + shifts + 1
        if copy.low.count > last + 1, copy.low[(last + 1)...].contains(1) {
            copy.low = Array(copy.low.prefix(last + 1))
            copy.addOne(at: last)
        }
        var bits = Array(copy.low.prefix(last + 1))
        bits += [UInt8](repeating: 0, count: max(0, last + 1 - bits.count))
        while bits.count % 8 != 0 { bits.append(1) }
        return stride(from: 0, to: bits.count, by: 8).map { start in
            bits[start..<(start + 8)].reduce(UInt8(0)) { ($0 << 1) | $1 }
        }
    }
}

// MARK: - Кодировщик BZZ

enum BZZEncoder {
    static func encode(_ data: [UInt8], blockSize: Int = 5000) -> [UInt8] {
        var zp = ZPEncoder()
        var contexts = [UInt8](repeating: 0, count: 262)
        var start = 0
        while start < data.count {
            let block = Array(data[start..<min(start + blockSize, data.count)])
            encodeBlock(block, zp: &zp, contexts: &contexts)
            start += blockSize
        }
        for _ in 0..<24 { zp.encodeRaw(0) }
        return zp.finish()
    }

    private static func encodeBlock(_ block: [UInt8], zp: inout ZPEncoder, contexts: inout [UInt8]) {
        // BWT с маркером — наименьшим символом в конце строки.
        let size = block.count + 1
        func symbol(_ index: Int) -> Int { index == block.count ? -1 : Int(block[index]) }
        let rows = (0..<size).sorted { lhs, rhs in
            for offset in 0..<size {
                let a = symbol((lhs + offset) % size), b = symbol((rhs + offset) % size)
                if a != b { return a < b }
            }
            return false
        }
        var last: [Int] = rows.map { symbol(($0 + size - 1) % size) }
        let marker = last.firstIndex(of: -1)!
        last[marker] = 0
        for bit in (0..<24).reversed() { zp.encodeRaw((size >> bit) & 1) }
        zp.encodeRaw(0)  // fshift = 0

        var mtf = Array(0..<256)
        var freq = [UInt32](repeating: 0, count: 4)
        var fadd: UInt32 = 4
        var mtfno = 3
        for index in 0..<size {
            let ctxid = min(2, mtfno)
            if index == marker {
                zp.encode(0, &contexts[ctxid])
                zp.encode(0, &contexts[3 + ctxid])
                var base = 6
                for bits in 1...7 {
                    zp.encode(0, &contexts[base])
                    base += 1 << bits
                }
                mtfno = 256
                continue
            }
            let value = last[index]
            let rank = mtf.firstIndex(of: value)!
            if rank == 0 {
                zp.encode(1, &contexts[ctxid])
            } else {
                zp.encode(0, &contexts[ctxid])
                if rank == 1 {
                    zp.encode(1, &contexts[3 + ctxid])
                } else {
                    zp.encode(0, &contexts[3 + ctxid])
                    var base = 6
                    for bits in 1...7 {
                        if rank < 1 << (bits + 1) {
                            zp.encode(1, &contexts[base])
                            let rest = rank - (1 << bits)
                            var n = 1
                            for position in (0..<bits).reversed() {
                                let bit = (rest >> position) & 1
                                zp.encode(bit, &contexts[base + n])
                                n = (n << 1) | bit
                            }
                            break
                        }
                        zp.encode(0, &contexts[base])
                        base += 1 << bits
                    }
                }
            }
            mtfno = rank
            fadd = fadd &+ (fadd >> 0)
            if fadd > 0x1000_0000 {
                fadd >>= 24
                for k in 0..<4 { freq[k] >>= 24 }
            }
            var fc = fadd
            if rank < 4 { fc = fc &+ freq[rank] }
            var k = rank
            while k >= 4 {
                mtf[k] = mtf[k - 1]
                k -= 1
            }
            while k > 0, fc >= freq[k - 1] {
                mtf[k] = mtf[k - 1]
                freq[k] = freq[k - 1]
                k -= 1
            }
            mtf[k] = value
            freq[k] = fc
        }
    }
}

// MARK: - Кодировщик JB2

struct JB2Encoder {
    private var zp = ZPEncoder()
    private var cellBits: [UInt8] = []
    private var cellChildren: [Int32] = []
    private var bitContexts = [UInt8](repeating: 0, count: 1024)
    private var crossContexts = [UInt8](repeating: 0, count: 2048)
    private var offsetType: UInt8 = 0
    private var refinement: UInt8 = 0
    private(set) var library: [JB2Shape] = []
    private var width = 0
    private var height = 0
    private var lastLeft = 0, lastRight = 0, lastBottom = 0, lastRowLeft = 0, lastRowBottom = 0
    private var shortList = [0, 0, 0]
    private var shortPosition = 0

    enum Num: Int, CaseIterable {
        case recordType = 1, imageSize, matchIndex, sizeX, sizeY, relSizeX, relSizeY
        case absLocX, absLocY, relLocXCurrent, relLocYCurrent, relLocXLast, relLocYLast
        case commentLength, commentByte, inheritedCount
    }

    init(inherited: [JB2Shape] = []) {
        library = inherited
        resetNumbers()
    }

    mutating func resetNumbers() {
        cellBits = [UInt8](repeating: 0, count: Num.allCases.count + 1)
        cellChildren = [Int32](repeating: 0, count: cellBits.count * 2)
    }

    mutating func number(_ context: Num, _ value: Int, _ lowBound: Int, _ highBound: Int) {
        precondition(value >= lowBound && value <= highBound)
        var low = lowBound, high = highBound, v = value
        var cutoff = 0, phase = 1, range = Int.max
        var slot = context.rawValue * 2 + 1
        while range != 1 {
            var cell = Int(cellChildren[slot])
            if cell == 0 {
                cell = cellBits.count
                cellBits.append(0)
                cellChildren += [0, 0]
                cellChildren[slot] = Int32(cell)
            }
            let decision: Bool
            if low < cutoff, high >= cutoff {
                decision = v >= cutoff
                zp.encode(decision ? 1 : 0, &cellBits[cell])
            } else {
                decision = v >= cutoff
            }
            slot = cell * 2 + (decision ? 1 : 0)
            switch phase {
            case 1:
                if !decision {
                    v = -v - 1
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
    }

    private mutating func record(_ type: Int) { number(.recordType, type, 0, 11) }

    mutating func start(width: Int, height: Int) {
        record(0)
        number(.imageSize, width, 0, 262_142)
        number(.imageSize, height, 0, 262_142)
        zp.encode(0, &refinement)
        self.width = width
        self.height = height
        lastLeft = width + 1
        lastRowLeft = 0
        lastRowBottom = height
        lastRight = 0
        lastBottom = height
        shortList = [height, height, height]
        shortPosition = 0
    }

    mutating func requiredDictionary(_ count: Int) {
        record(9)
        number(.inheritedCount, count, 0, 262_142)
    }

    mutating func reset() {
        record(9)
        resetNumbers()
    }

    mutating func comment(_ text: String) {
        record(10)
        let bytes = Array(text.utf8)
        number(.commentLength, bytes.count, 0, 262_142)
        for byte in bytes { number(.commentByte, Int(byte), 0, 255) }
    }

    mutating func end() -> [UInt8] {
        record(11)
        return zp.finish()
    }

    /// 1 — в картинку и библиотеку, 2 — только в библиотеку, 3 — только в картинку.
    mutating func newMark(_ shape: JB2Shape, type: Int = 1, left: Int = 0, bottom: Int = 0) {
        record(type)
        number(.sizeX, shape.width, 0, 262_142)
        number(.sizeY, shape.height, 0, 262_142)
        direct(shape)
        if type != 2 { location(left: left, bottom: bottom, width: shape.width, height: shape.height) }
        if type != 3 { library.append(shape) }
    }

    mutating func copy(_ index: Int, left: Int, bottom: Int) {
        record(7)
        number(.matchIndex, index, 0, library.count - 1)
        let shape = library[index]
        location(left: left + shape.box.left, bottom: bottom + shape.box.bottom, width: shape.boxWidth, height: shape.boxHeight)
    }

    /// 4 — в картинку и библиотеку, 5 — только в библиотеку, 6 — только в картинку.
    mutating func refine(_ index: Int, to shape: JB2Shape, type: Int = 4, left: Int = 0, bottom: Int = 0) {
        record(type)
        number(.matchIndex, index, 0, library.count - 1)
        let matching = library[index]
        number(.relSizeX, shape.width - matching.boxWidth, -262_143, 262_142)
        number(.relSizeY, shape.height - matching.boxHeight, -262_143, 262_142)
        cross(shape, matching)
        if type != 5 { location(left: left, bottom: bottom, width: shape.width, height: shape.height) }
        if type != 6 { library.append(shape) }
    }

    mutating func nonMark(_ shape: JB2Shape, left: Int, bottom: Int) {
        record(8)
        number(.sizeX, shape.width, 0, 262_142)
        number(.sizeY, shape.height, 0, 262_142)
        direct(shape)
        number(.absLocX, left + 1, 1, width)
        number(.absLocY, bottom + shape.height, 1, height)
    }

    private mutating func location(left: Int, bottom: Int, width: Int, height: Int) {
        let left1 = left + 1, bottom1 = bottom + 1
        let newRow = left1 < lastLeft
        zp.encode(newRow ? 1 : 0, &offsetType)
        if newRow {
            let top = bottom1 + height - 1
            number(.relLocXLast, left1 - lastRowLeft, -262_143, 262_142)
            number(.relLocYLast, top - lastRowBottom, -262_143, 262_142)
            lastLeft = left1
            lastRowLeft = left1
            lastRight = left1 + width - 1
            lastBottom = bottom1
            lastRowBottom = bottom1
            shortList = [bottom1, bottom1, bottom1]
            shortPosition = 0
        } else {
            number(.relLocXCurrent, left1 - lastRight, -262_143, 262_142)
            number(.relLocYCurrent, bottom1 - lastBottom, -262_143, 262_142)
            lastLeft = left1
            lastRight = left1 + width - 1
            shortPosition = (shortPosition + 1) % 3
            shortList[shortPosition] = bottom1
            let a = shortList[0], b = shortList[1], c = shortList[2]
            lastBottom = max(min(a, b), min(max(a, b), c))
        }
    }

    private static func pixel(_ shape: JB2Shape, _ row: Int, _ column: Int) -> Int {
        row >= 0 && row < shape.height && column >= 0 && column < shape.width ? Int(shape.pixels[row * shape.width + column]) : 0
    }

    private mutating func direct(_ shape: JB2Shape) {
        for row in 0..<shape.height {
            for x in 0..<shape.width {
                let p = { (r: Int, c: Int) in Self.pixel(shape, r, c) }
                let context = (p(row - 2, x - 1) << 9) | (p(row - 2, x) << 8) | (p(row - 2, x + 1) << 7)
                    | (p(row - 1, x - 2) << 6) | (p(row - 1, x - 1) << 5) | (p(row - 1, x) << 4) | (p(row - 1, x + 1) << 3) | (p(row - 1, x + 2) << 2)
                    | (p(row, x - 2) << 1) | p(row, x - 1)
                zp.encode(p(row, x), &bitContexts[context])
            }
        }
    }

    private mutating func cross(_ shape: JB2Shape, _ matching: JB2Shape) {
        let box = matching.box
        let dx = (box.right - matching.boxWidth / 2) - (shape.width - 1) / 2
        let shift = (box.top - matching.boxHeight / 2) - (shape.height - 1) / 2
        let dy = matching.height - shape.height - shift
        for row in 0..<shape.height {
            for x in 0..<shape.width {
                let p = { (r: Int, c: Int) in Self.pixel(shape, r, c) }
                let m = { (r: Int, c: Int) in Self.pixel(matching, r + dy, c + dx) }
                let context = (p(row - 1, x - 1) << 10) | (p(row - 1, x) << 9) | (p(row - 1, x + 1) << 8)
                    | (p(row, x - 1) << 7) | (m(row - 1, x) << 6)
                    | (m(row, x - 1) << 5) | (m(row, x) << 4) | (m(row, x + 1) << 3)
                    | (m(row + 1, x - 1) << 2) | (m(row + 1, x) << 1) | m(row + 1, x + 1)
                zp.encode(p(row, x), &crossContexts[context])
            }
        }
    }
}

// MARK: - Кодировщик IW44 (канал)

/// Зеркало `IW44Channel`: те же состояния и контексты, но биты выбираются
/// по настоящим коэффициентам, а «восстановленные» ведутся как у декодера.
final class IW44ChannelEncoder {
    let truth: [Int32]
    var coefficients: [Int32]
    let blocks: Int
    private var quantLo: [Int32] = [0x004000, 0x008000, 0x008000, 0x010000, 0x010000, 0x010000, 0x010000, 0x010000,
                                    0x010000, 0x010000, 0x010000, 0x010000, 0x020000, 0x020000, 0x020000, 0x020000]
    private var quantHi: [Int32] = [0, 0x020000, 0x020000, 0x040000, 0x040000, 0x040000, 0x080000, 0x040000, 0x040000, 0x080000]
    private var band = 0
    private var finished = false
    private var startContexts = [UInt8](repeating: 0, count: 32)
    private var bucketContexts = [UInt8](repeating: 0, count: 80)
    private var mantissa: UInt8 = 0
    private var root: UInt8 = 0
    private var state = [UInt8](repeating: 0, count: 256)
    private var bucketState = [UInt8](repeating: 0, count: 16)
    private let zero: UInt8 = 1, active: UInt8 = 2, new: UInt8 = 4, unknown: UInt8 = 8

    /// Картинка сверху вниз, значения со знаком (−128…127).
    init(image: [Int], width: Int, height: Int) {
        let blocksWide = (width + 31) / 32, blocksHigh = (height + 31) / 32
        let stride = blocksWide * 32
        var plane = [Int32](repeating: 0, count: stride * blocksHigh * 32)
        for y in 0..<height {
            for x in 0..<width { plane[(height - 1 - y) * stride + x] = Int32(image[y * width + x] << 6) }
        }
        plane.withUnsafeMutableBufferPointer { IW44Transform.forward($0.baseAddress!, width: width, height: height, stride: stride) }
        var truth = [Int32](repeating: 0, count: blocksWide * blocksHigh * 1024)
        for by in 0..<blocksHigh {
            for bx in 0..<blocksWide {
                for index in 0..<1024 {
                    let position = IW44Layout.positions[index]
                    truth[(by * blocksWide + bx) * 1024 + index] = plane[(by * 32 + Int(position.row)) * stride + bx * 32 + Int(position.column)]
                }
            }
        }
        self.truth = truth
        coefficients = [Int32](repeating: 0, count: truth.count)
        blocks = blocksWide * blocksHigh
    }

    func encodeSlice(_ zp: inout ZPEncoder) -> Bool {
        guard !finished else { return false }
        var isNull: Bool
        if band == 0 {
            isNull = true
            for index in 0..<16 {
                state[index] = zero
                if quantLo[index] > 0, quantLo[index] < 0x8000 {
                    state[index] = unknown
                    isNull = false
                }
            }
        } else {
            isNull = !(quantHi[band] > 0 && quantHi[band] < 0x8000)
        }
        if !isNull {
            let range = IW44Channel.bands[band]
            for block in 0..<blocks { encodeBuckets(&zp, block: block * 1024, first: range.start, count: range.count) }
        }
        quantHi[band] >>= 1
        if band == 0 { for index in 0..<16 { quantLo[index] >>= 1 } }
        band += 1
        if band == 10 {
            band = 0
            if quantHi[9] == 0 {
                finished = true
                return false
            }
        }
        return true
    }

    private func threshold(_ index: Int) -> Int32 { band == 0 ? quantLo[index] : quantHi[band] }

    private func encodeBuckets(_ zp: inout ZPEncoder, block: Int, first: Int, count: Int) {
        var blockState: UInt8 = 0
        if first > 0 {
            for bucket in 0..<count {
                var bstate: UInt8 = 0
                for index in 0..<16 {
                    let value: UInt8 = coefficients[block + (first + bucket) * 16 + index] != 0 ? active : unknown
                    state[bucket * 16 + index] = value
                    bstate |= value
                }
                bucketState[bucket] = bstate
                blockState |= bstate
            }
        } else {
            for index in 0..<16 {
                var value = state[index]
                if value != zero { value = coefficients[block + index] != 0 ? active : unknown }
                state[index] = value
                blockState |= value
            }
            bucketState[0] = blockState
        }
        func becomesActive(_ bucket: Int) -> Bool {
            (0..<16).contains { index in
                state[bucket * 16 + index] & unknown != 0 && abs(truth[block + (first + bucket) * 16 + index]) >= threshold(index)
            }
        }
        if count < 16 || blockState & active != 0 {
            blockState |= new
        } else if blockState & unknown != 0 {
            let bit = (0..<count).contains { bucketState[$0] & unknown != 0 && becomesActive($0) }
            zp.encode(bit ? 1 : 0, &root)
            if bit { blockState |= new }
        }
        if blockState & new != 0 {
            for bucket in 0..<count where bucketState[bucket] & unknown != 0 {
                var context = 0
                if band > 0 {
                    let parent = block + (first + bucket) * 4
                    if coefficients[parent] != 0 { context += 1 }
                    if coefficients[parent + 1] != 0 { context += 1 }
                    if coefficients[parent + 2] != 0 { context += 1 }
                    if context < 3, coefficients[parent + 3] != 0 { context += 1 }
                }
                if blockState & active != 0 { context |= 4 }
                let bit = becomesActive(bucket)
                zp.encode(bit ? 1 : 0, &bucketContexts[band * 8 + context])
                if bit { bucketState[bucket] |= new }
            }
            for bucket in 0..<count where bucketState[bucket] & new != 0 {
                let base = block + (first + bucket) * 16
                var gotcha = (0..<16).filter { state[bucket * 16 + $0] & unknown != 0 }.count
                for index in 0..<16 where state[bucket * 16 + index] & unknown != 0 {
                    let limit = threshold(index)
                    var context = min(gotcha, 7)
                    if bucketState[bucket] & active != 0 { context |= 8 }
                    let bit = abs(truth[base + index]) >= limit
                    zp.encode(bit ? 1 : 0, &startContexts[context])
                    if bit {
                        state[bucket * 16 + index] |= new
                        let half = limit >> 1
                        let value = limit + half - (half >> 2)
                        let negative = truth[base + index] < 0
                        zp.encodeIW(negative ? 1 : 0)
                        coefficients[base + index] = negative ? -value : value
                        gotcha = 0
                    } else if gotcha > 0 {
                        gotcha -= 1
                    }
                }
            }
        }
        if blockState & active != 0 {
            for bucket in 0..<count where bucketState[bucket] & active != 0 {
                let base = block + (first + bucket) * 16
                for index in 0..<16 where state[bucket * 16 + index] & active != 0 {
                    let limit = threshold(index)
                    let signed = coefficients[base + index]
                    var value = abs(signed)
                    let small = value <= 3 * limit
                    if small { value += limit >> 2 }
                    let bit = abs(truth[base + index]) >= value ? 1 : 0
                    if small { zp.encode(bit, &mantissa) } else { zp.encodeIW(bit) }
                    value = bit != 0 ? value + (limit >> 1) : value - limit + (limit >> 1)
                    coefficients[base + index] = signed > 0 ? value : -value
                }
            }
        }
    }
}

/// Куски BG44 для картинки: серой (`chroma == nil`) или цветной (Y, Cb, Cr).
func iw44Chunks(width: Int, height: Int, luma: [Int], chroma: (cb: [Int], cr: [Int])? = nil, slices: [Int],
                delay: Int = 0, halfChroma: Bool = false) -> (chunks: [[UInt8]], encoders: [IW44ChannelEncoder]) {
    let y = IW44ChannelEncoder(image: luma, width: width, height: height)
    let cb = chroma.map { IW44ChannelEncoder(image: $0.cb, width: width, height: height) }
    let cr = chroma.map { IW44ChannelEncoder(image: $0.cr, width: width, height: height) }
    var chunks: [[UInt8]] = []
    var slice = 0
    for (serial, count) in slices.enumerated() {
        var zp = ZPEncoder()
        var more = true
        let last = slice + count
        while more, slice < last {
            more = y.encodeSlice(&zp)
            if let cb, let cr, delay <= slice {
                more = cb.encodeSlice(&zp) || more
                more = cr.encodeSlice(&zp) || more
            }
            slice += 1
        }
        var header: [UInt8] = [UInt8(serial), UInt8(count)]
        if serial == 0 {
            header += [chroma == nil ? 0x81 : 0x01, 2, UInt8(width >> 8), UInt8(width & 0xFF), UInt8(height >> 8), UInt8(height & 0xFF),
                       UInt8(delay) | (halfChroma ? 0 : 0x80)]
        }
        chunks.append(header + zp.finish())
    }
    return (chunks, [y] + [cb, cr].compactMap { $0 })
}

// MARK: - Сборка файла

enum DjVuBuilder {
    static func be16(_ value: Int) -> [UInt8] { [UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF)] }
    static func be24(_ value: Int) -> [UInt8] { [UInt8((value >> 16) & 0xFF)] + be16(value) }
    static func be32(_ value: Int) -> [UInt8] { be16(value >> 16) + be16(value) }

    static func chunk(_ id: String, _ payload: [UInt8]) -> [UInt8] {
        Array(id.utf8) + be32(payload.count) + payload + (payload.count % 2 == 1 ? [0] : [])
    }

    static func form(_ type: String, _ children: [[UInt8]]) -> [UInt8] {
        chunk("FORM", Array(type.utf8) + children.flatMap { $0 })
    }

    static func info(width: Int, height: Int, dpi: Int = 300, rotation: UInt8 = 1) -> [UInt8] {
        chunk("INFO", be16(width) + be16(height) + [26, 0, UInt8(dpi & 0xFF), UInt8(dpi >> 8), 22, rotation])
    }

    static func file(_ form: [UInt8]) -> Data { Data(Array("AT&T".utf8) + form) }

    /// Бандл FORM:DJVM: DIRM (+ NAVM) и компоненты — (id, FORM, страница ли).
    static func bundle(_ components: [(id: String, form: [UInt8], isPage: Bool)], navm: [UInt8]? = nil) -> Data {
        func dirm(_ offsets: [Int]) -> [UInt8] {
            var meta: [UInt8] = []
            for component in components { meta += be24(component.form.count) }
            for component in components { meta += [component.isPage ? 1 : 0] }
            for component in components { meta += Array(component.id.utf8) + [0] }
            return chunk("DIRM", [0x81] + be16(components.count) + offsets.flatMap { be32($0) } + BZZEncoder.encode(meta))
        }
        let navmChunk = navm.map { chunk("NAVM", BZZEncoder.encode($0)) } ?? []
        var offsets: [Int] = []
        var position = 4 + 12 + dirm(components.map { _ in 0 }).count + navmChunk.count
        for component in components {
            offsets.append(position)
            position += component.form.count
        }
        return file(form("DJVM", [dirm(offsets), navmChunk] + components.map(\.form)))
    }
}

/// Детерминированный генератор для тестовых картинок.
struct SeededRandom {
    var state: UInt64

    mutating func next(_ bound: Int) -> Int {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return Int((state >> 33) % UInt64(bound))
    }
}

/// «Буква»: эллипс с дыркой или штрихами и белыми полями — поля проверяют рамку чернил.
func glyph(_ random: inout SeededRandom, width: Int, height: Int, margin: Int = 0) -> JB2Shape {
    var pixels = [UInt8](repeating: 0, count: width * height)
    let kind = random.next(3)
    let cx = Double(width - 1) / 2, cy = Double(height - 1) / 2
    let rx = Double(width - 2 * margin) / 2, ry = Double(height - 2 * margin) / 2
    for y in margin..<(height - margin) {
        for x in margin..<(width - margin) {
            let dx = (Double(x) - cx) / rx, dy = (Double(y) - cy) / ry
            let r = dx * dx + dy * dy
            let ink: Bool
            switch kind {
            case 0: ink = r <= 1 && r >= 0.45
            case 1: ink = abs(dx + dy * 0.3) < 0.3 || (y - margin) < 3
            default: ink = r <= 1 && (x + y) % 5 != 0
            }
            if ink { pixels[y * width + x] = 1 }
        }
    }
    return JB2Shape(width: width, height: height, pixels: pixels)
}

// MARK: - Тесты

@Suite("DjVu")
struct DjVuTests {
    @Test("ZP: круговая проверка на адаптивных и проходных битах")
    func zpRoundTrip() {
        var random = SeededRandom(state: 42)
        var bits: [(Int, Int)] = []  // (бит, режим: контекст 0…3, 4 — raw, 5 — IW)
        for index in 0..<40_000 {
            let mode = index % 7 == 0 ? 4 + random.next(2) : random.next(4)
            // Контексты с разной вероятностью единицы: 2 %, 30 %, 50 %, 95 %.
            let chance = [2, 30, 50, 95, 50, 50][mode]
            bits.append((random.next(100) < chance ? 1 : 0, mode))
        }
        var encoder = ZPEncoder()
        var contexts = [UInt8](repeating: 0, count: 4)
        for (bit, mode) in bits {
            switch mode {
            case 4: encoder.encodeRaw(bit)
            case 5: encoder.encodeIW(bit)
            default: encoder.encode(bit, &contexts[mode])
            }
        }
        let stream = encoder.finish()
        var decoder = ZPDecoder(stream)
        contexts = [UInt8](repeating: 0, count: 4)
        var decoded: [Int] = []
        for (_, mode) in bits {
            switch mode {
            case 4: decoded.append(decoder.decodeRaw())
            case 5: decoded.append(decoder.decodeIW())
            default: decoded.append(decoder.decode(&contexts[mode]))
            }
        }
        #expect(decoded == bits.map(\.0))
        // Сжатие работает: редкие и частые события дешевле бита.
        #expect(stream.count < bits.count / 8)
    }

    @Test("ZP: таблица адаптации согласована")
    func zpTable() {
        #expect(ZPTable.rows.count == 256)
        for (state, row) in ZPTable.rows.enumerated() where state > 0 && state <= 250 {
            // После MPS знак MPS не меняется: чётность следующего состояния та же.
            #expect(Int(row.2) % 2 == state % 2, "up[\(state)]")
            #expect(row.0 > 0)
        }
        // Установившиеся состояния — пары с одинаковыми Δ и θ.
        for state in stride(from: 1, to: 83, by: 2) {
            #expect(ZPTable.rows[state].0 == ZPTable.rows[state + 1].0)
            #expect(ZPTable.rows[state].1 == ZPTable.rows[state + 1].1)
        }
    }

    @Test("BZZ: круговая проверка, несколько блоков")
    func bzzRoundTrip() throws {
        let text = Array(String(repeating: "DjVu — формат сканов. Кошка сидит на окне. ", count: 25).utf8)
        var random = SeededRandom(state: 7)
        let noise = (0..<1500).map { _ in UInt8(random.next(256)) }
        for sample in [[UInt8]("a".utf8), text, noise, text + noise] {
            let packed = BZZEncoder.encode(sample, blockSize: 1200)
            #expect(try BZZ.decode(packed) == sample)
        }
        let packed = BZZEncoder.encode(text)
        #expect(packed.count < text.count / 4)
    }

    @Test("IFF: куски, выравнивание и сигнатура")
    func iff() throws {
        let page = DjVuBuilder.form("DJVU", [DjVuBuilder.info(width: 100, height: 50, dpi: 600, rotation: 5),
                                             DjVuBuilder.chunk("ANTa", Array("abc".utf8)),  // нечётная длина
                                             DjVuBuilder.chunk("TXTa", DjVuBuilder.be24(3) + Array("xyz".utf8))])
        let data = DjVuBuilder.file(page)
        #expect(try BookFormatDetector.detect(url: URL(fileURLWithPath: "/tmp/book.bin"), data: data) == .djvu)
        #expect(BookFormat.isBookFile(URL(fileURLWithPath: "/tmp/Книга.DJVU")))
        #expect(BookFormat.isBookFile(URL(fileURLWithPath: "/tmp/scan.djv")))
        let document = try DjVuDocument(data: data)
        #expect(document.pageCount == 1)
        #expect(document.info(ofPage: 0) == DjVuPageInfo(width: 100, height: 50, dpi: 600, rotation: 90))
        #expect(document.info(ofPage: 0).displaySize == CGSize(width: 50, height: 100))
        #expect(document.text(ofPage: 0)?.text == "xyz")
        #expect(throws: (any Error).self) { try DjVuDocument(data: Data("AT&TFORM".utf8)) }
        // Многофайловый DjVu — честная ошибка.
        let indirect = DjVuBuilder.file(DjVuBuilder.form("DJVM", [DjVuBuilder.chunk("DIRM", [0x01] + DjVuBuilder.be16(1) + BZZEncoder.encode([0, 0, 1, 1] + Array("p1.djvu".utf8) + [0]))]))
        do {
            _ = try DjVuDocument(data: indirect)
            Issue.record("indirect открылся")
        } catch let error as DjVuError {
            #expect(error.localizedDescription.contains("indirect"))
        }
    }

    /// Страница из символов: новые, копии, уточнения, «не символы», сброс контекстов.
    static func textPage(width: Int, height: Int, seed: UInt64, reset: Bool = true) -> (sjbz: [UInt8], reference: [UInt8]) {
        var random = SeededRandom(state: seed)
        var encoder = JB2Encoder()
        var reference = [UInt8](repeating: 0, count: width * height)
        func blit(_ shape: JB2Shape, left: Int, bottom: Int) {
            let top = height - bottom - shape.height
            for row in 0..<shape.height {
                for x in 0..<shape.width where shape.pixels[row * shape.width + x] != 0 {
                    let px = left + x, py = top + row
                    if px >= 0, px < width, py >= 0, py < height { reference[py * width + px] = 1 }
                }
            }
        }
        encoder.comment("MBook test")
        encoder.start(width: width, height: height)
        let alphabet = (0..<12).map { index in glyph(&random, width: 14 + random.next(12), height: 18 + random.next(10), margin: index % 3) }
        var used = [Int: Int]()  // буква → номер в библиотеке
        var y = height - 30
        var records = 0
        while y > 30 {
            var x = 10 + random.next(8)
            while x < width - 50 {
                let letter = random.next(alphabet.count)
                let shape = alphabet[letter]
                let bottom = y - random.next(3)
                if let index = used[letter] {
                    if records % 9 == 4 {
                        // Уточнение: та же буква с лишним столбцом справа.
                        var pixels = [UInt8](repeating: 0, count: (shape.width + 1) * shape.height)
                        for row in 0..<shape.height {
                            for column in 0..<shape.width { pixels[row * (shape.width + 1) + column] = shape.pixels[row * shape.width + column] }
                            pixels[row * (shape.width + 1) + shape.width] = UInt8(row % 2)
                        }
                        let variant = JB2Shape(width: shape.width + 1, height: shape.height, pixels: pixels)
                        encoder.refine(index, to: variant, type: records % 2 == 0 ? 4 : 6, left: x, bottom: bottom)
                        blit(variant, left: x, bottom: bottom)
                    } else {
                        encoder.copy(index, left: x, bottom: bottom)
                        blit(shape, left: x, bottom: bottom)
                    }
                } else {
                    used[letter] = encoder.library.count
                    encoder.newMark(shape, type: 1, left: x, bottom: bottom)
                    blit(shape, left: x, bottom: bottom)
                }
                records += 1
                if reset, records == 40 { encoder.reset() }
                x += shape.width + 2 + random.next(6)
            }
            y -= 40
        }
        // Картинка вне потока символов и символ «только в картинку».
        let picture = glyph(&random, width: 60, height: 40)
        encoder.nonMark(picture, left: width - 70, bottom: 5)
        blit(picture, left: width - 70, bottom: 5)
        let lonely = glyph(&random, width: 20, height: 20, margin: 2)
        encoder.newMark(lonely, type: 3, left: 5, bottom: 3)
        blit(lonely, left: 5, bottom: 3)
        encoder.newMark(glyph(&random, width: 9, height: 9), type: 2)
        return (encoder.end(), reference)
    }

    static func pixels(of image: CGImage) -> [UInt8] {
        var gray = [UInt8](repeating: 0, count: image.width * image.height)
        gray.withUnsafeMutableBytes { buffer in
            let context = CGContext(data: buffer.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8,
                                    bytesPerRow: image.width, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        return gray
    }

    @Test("JB2: страница символов совпадает до пикселя, уменьшение — по покрытию")
    func jb2RoundTrip() throws {
        let width = 420, height = 300
        let page = Self.textPage(width: width, height: height, seed: 3)
        let data = DjVuBuilder.file(DjVuBuilder.form("DJVU", [DjVuBuilder.info(width: width, height: height),
                                                              DjVuBuilder.chunk("Sjbz", page.sjbz)]))
        let document = try DjVuDocument(data: data)
        let image = try document.render(page: 0, width: width)
        #expect(image.width == width && image.height == height)
        let gray = Self.pixels(of: image)
        let mismatches = zip(gray, page.reference).filter { ($0 < 128) != ($1 == 1) }.count
        #expect(mismatches == 0)
        #expect(page.reference.contains(1))

        // Вдвое меньше: точка — доля чёрного в квадрате 2×2.
        let half = try document.render(page: 0, width: width / 2)
        #expect(half.width == width / 2 && half.height == height / 2)
        let small = Self.pixels(of: half)
        for (oy, ox) in [(10, 10), (40, 100), (140, 200), (75, 150)] {
            let count = [(0, 0), (0, 1), (1, 0), (1, 1)].filter { page.reference[(oy * 2 + $0.0) * width + ox * 2 + $0.1] == 1 }.count
            #expect(abs(Int(small[oy * (width / 2) + ox]) - (255 - 255 * count / 4)) <= 2)
        }
    }

    @Test("IW44: вейвлет обратим, серая картинка восстанавливается")
    func iw44Gray() throws {
        let width = 77, height = 45
        // Обратимость лифтинга — бит в бит.
        var random = SeededRandom(state: 11)
        let stride = 96
        var plane = (0..<(stride * 64)).map { _ in Int32(random.next(20000)) - 10000 }
        let original = plane
        plane.withUnsafeMutableBufferPointer {
            IW44Transform.forward($0.baseAddress!, width: width, height: height, stride: stride)
            IW44Transform.backward($0.baseAddress!, width: width, height: height, stride: stride, downTo: 1)
        }
        #expect(plane == original)

        // Плавный градиент с кругом.
        var image = [Int](repeating: 0, count: width * height)
        for y in 0..<height {
            for x in 0..<width {
                let inside = (x - 40) * (x - 40) + (y - 20) * (y - 20) < 150
                image[y * width + x] = (inside ? 90 : x * 2 - 60) - (y > 30 ? 20 : 0)
            }
        }
        let (chunks, encoders) = iw44Chunks(width: width, height: height, luma: image, slices: [30, 30, 40])
        let decoded = IW44Image()
        for chunk in chunks { try decoded.append(chunk) }
        #expect(decoded.luma?.coefficients == encoders[0].coefficients)
        let rgb = try #require(decoded.rgb(subsample: 1))
        #expect(rgb.width == width && rgb.height == height)
        var error = 0.0
        for index in 0..<(width * height) {
            let difference = Double(Int(rgb.pixels[index * 3]) - (image[index] + 128))
            error += difference * difference
        }
        let psnr = 10 * log10(255 * 255 / max(error / Double(width * height), 1e-9))
        #expect(psnr > 35, "PSNR \(psnr)")

        // Уменьшенное восстановление: вдвое по каждой оси.
        let reduced = try #require(decoded.rgb(subsample: 2))
        #expect(reduced.width == 39 && reduced.height == 23)
    }

    @Test("IW44: цвет с задержкой цветности, страница — фон и маска с палитрой")
    func iw44ColorPage() throws {
        let width = 64, height = 48
        var luma = [Int](repeating: 0, count: width * height)
        var cb = luma, cr = luma
        for y in 0..<height {
            for x in 0..<width {
                luma[y * width + x] = x - 32
                cb[y * width + x] = y > 24 ? 60 : -40
                cr[y * width + x] = x > 32 ? 50 : -50
            }
        }
        let (chunks, _) = iw44Chunks(width: width, height: height, luma: luma, chroma: (cb, cr), slices: [20, 80], delay: 3)
        // Страница вдвое больше фона: фон подвыборкой 2, маска — один квадрат.
        let pageWidth = width * 2, pageHeight = height * 2
        var encoder = JB2Encoder()
        encoder.start(width: pageWidth, height: pageHeight)
        let square = JB2Shape(width: 10, height: 10, pixels: [UInt8](repeating: 1, count: 100))
        encoder.newMark(square, left: 20, bottom: 20)
        encoder.copy(0, left: 100, bottom: 70)
        let sjbz = encoder.end()
        // Палитра: синий и красный, символы по очереди.
        let palette: [UInt8] = [0x80] + DjVuBuilder.be16(2) + [255, 0, 0, 0, 0, 255] + DjVuBuilder.be24(2)
            + BZZEncoder.encode(DjVuBuilder.be16(0) + DjVuBuilder.be16(1))
        let form = DjVuBuilder.form("DJVU", [DjVuBuilder.info(width: pageWidth, height: pageHeight),
                                             DjVuBuilder.chunk("Sjbz", sjbz), DjVuBuilder.chunk("FGbz", palette)]
                                    + chunks.map { DjVuBuilder.chunk("BG44", $0) })
        let document = try DjVuDocument(data: DjVuBuilder.file(form))
        let image = try document.render(page: 0, width: pageWidth)
        var rgba = [UInt8](repeating: 0, count: pageWidth * pageHeight * 4)
        rgba.withUnsafeMutableBytes { buffer in
            let context = CGContext(data: buffer.baseAddress, width: pageWidth, height: pageHeight, bitsPerComponent: 8, bytesPerRow: pageWidth * 4,
                                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
            context.draw(image, in: CGRect(x: 0, y: 0, width: pageWidth, height: pageHeight))
        }
        func color(_ x: Int, _ y: Int) -> (Int, Int, Int) {
            let index = (y * pageWidth + x) * 4
            return (Int(rgba[index]), Int(rgba[index + 1]), Int(rgba[index + 2]))
        }
        // Первый квадрат (снизу слева) — синий, второй — красный.
        #expect(color(25, pageHeight - 25) == (0, 0, 255))
        #expect(color(105, pageHeight - 75) == (255, 0, 0))
        // Фон — по формуле YCbCr → RGB из восстановленных Y, Cb, Cr.
        func expected(_ y: Int, _ b: Int, _ r: Int) -> (Int, Int, Int) {
            let t2 = r + (r >> 1), t3 = y + 128 - (b >> 2)
            return (max(0, min(255, y + 128 + t2)), max(0, min(255, t3 - (t2 >> 1))), max(0, min(255, t3 + (b << 1))))
        }
        let sample = color(10, 10)  // фон (5, 5): y = −27, cb = −40, cr = −50
        let reference = expected(-27, -40, -50)
        #expect(abs(sample.0 - reference.0) <= 3 && abs(sample.1 - reference.1) <= 3 && abs(sample.2 - reference.2) <= 3,
                "\(sample) vs \(reference)")
    }

    @Test("Бандл: общий словарь, оглавление, текстовый слой, книга в библиотеке")
    func bundle() async throws {
        var random = SeededRandom(state: 5)
        let letters = (0..<5).map { _ in glyph(&random, width: 16, height: 20, margin: 1) }
        // Общий словарь (DJVI с Djbz): только библиотека.
        var dictionary = JB2Encoder()
        dictionary.start(width: 0, height: 0)
        for letter in letters { dictionary.newMark(letter, type: 2) }
        let djbz = dictionary.end()
        func page(_ word: [Int], width: Int = 200, height: Int = 100) -> [UInt8] {
            var encoder = JB2Encoder(inherited: letters)
            encoder.requiredDictionary(letters.count)
            encoder.start(width: width, height: height)
            for (position, letter) in word.enumerated() { encoder.copy(letter, left: 10 + position * 20, bottom: 50) }
            let sjbz = encoder.end()
            return DjVuBuilder.chunk("Sjbz", sjbz)
        }
        // Текст: страница → строка → два слова (координаты относительные, ось y — вверх).
        let text = "Привет мир"
        let hello = Array("Привет".utf8).count
        var zones: [UInt8] = [1] + DjVuBuilder.be16(0x8000) + DjVuBuilder.be16(0x8000) + DjVuBuilder.be16(0x8000 + 200) + DjVuBuilder.be16(0x8000 + 100)
            + DjVuBuilder.be16(0x8000) + DjVuBuilder.be24(Array(text.utf8).count) + DjVuBuilder.be24(1)
        // Строка: x=10, y(низ)=50, 110×20 — от родителя: x − 0, 100 − (50 + 20) = 30.
        zones += [5] + DjVuBuilder.be16(0x8000 + 10) + DjVuBuilder.be16(0x8000 + 30) + DjVuBuilder.be16(0x8000 + 110) + DjVuBuilder.be16(0x8000 + 20)
            + DjVuBuilder.be16(0x8000) + DjVuBuilder.be24(Array(text.utf8).count) + DjVuBuilder.be24(2)
        // Слово 1: x=10…70 — от строки; слово 2: x=80…120 — от правого края предыдущего (+10).
        zones += [6] + DjVuBuilder.be16(0x8000) + DjVuBuilder.be16(0x8000) + DjVuBuilder.be16(0x8000 + 60) + DjVuBuilder.be16(0x8000 + 20)
            + DjVuBuilder.be16(0x8000) + DjVuBuilder.be24(hello) + DjVuBuilder.be24(0)
        zones += [6] + DjVuBuilder.be16(0x8000 + 10) + DjVuBuilder.be16(0x8000) + DjVuBuilder.be16(0x8000 + 40) + DjVuBuilder.be16(0x8000 + 20)
            + DjVuBuilder.be16(0x8000 + 1) + DjVuBuilder.be24(Array("мир".utf8).count) + DjVuBuilder.be24(0)
        let txt = DjVuBuilder.be24(Array(text.utf8).count) + Array(text.utf8) + [1] + zones
        let include = DjVuBuilder.chunk("INCL", Array("dict.djbz".utf8))
        let first = DjVuBuilder.form("DJVU", [DjVuBuilder.info(width: 200, height: 100), include, page([0, 1, 2]),
                                              DjVuBuilder.chunk("TXTz", BZZEncoder.encode(txt))])
        let second = DjVuBuilder.form("DJVU", [DjVuBuilder.info(width: 200, height: 100), include, page([3, 4, 3, 0])])
        let shared = DjVuBuilder.form("DJVI", [DjVuBuilder.chunk("Djbz", djbz)])
        // Оглавление: «Глава» (стр. 1) с подпунктом на стр. 2 по номеру.
        func bookmark(_ title: String, _ url: String, children: Int) -> [UInt8] {
            [UInt8(children)] + DjVuBuilder.be24(Array(title.utf8).count) + Array(title.utf8) + DjVuBuilder.be24(Array(url.utf8).count) + Array(url.utf8)
        }
        let navm = DjVuBuilder.be16(2) + bookmark("Глава", "#p1.djvu", children: 1) + bookmark("Раздел", "#2", children: 0)
        let data = DjVuBuilder.bundle([("dict.djbz", shared, false), ("p1.djvu", first, true), ("p2.djvu", second, true)], navm: navm)

        let document = try DjVuDocument(data: data)
        #expect(document.pageCount == 2)
        #expect(document.outline == [DjVuOutlineItem(title: "Глава", pageIndex: 0, children: [DjVuOutlineItem(title: "Раздел", pageIndex: 1, children: [])])])
        let found = try #require(document.text(ofPage: 0)).rects(matching: "МИР")
        #expect(found.count == 1)
        let rect = try #require(found.first?.first)
        #expect(abs(rect.minX - 0.4) < 0.001 && abs(rect.width - 0.2) < 0.001)
        #expect(abs(rect.minY - 0.3) < 0.001 && abs(rect.height - 0.2) < 0.001)
        #expect(document.text(ofPage: 1) == nil)

        // Вторая страница: буквы из общего словаря на своих местах.
        let gray = Self.pixels(of: try document.render(page: 1, width: 200))
        for (position, letter) in [3, 4, 3, 0].enumerated() {
            let shape = letters[letter]
            let top = 100 - 50 - shape.height
            for row in 0..<shape.height {
                for x in 0..<shape.width {
                    let ink = shape.pixels[row * shape.width + x] == 1
                    #expect((gray[(top + row) * 200 + 10 + position * 20 + x] < 128) == ink)
                }
            }
        }

        // Книга целиком: формат по содержимому, главы-страницы, оглавление, обложка, текст.
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("djvu-\(UUID().uuidString).djvu")
        try data.write(to: url)
        let format = try BookFormatDetector.detect(url: url, data: data)
        #expect(format == .djvu)
        let (book, cover) = try await BookOpener.open(data: data, format: format, name: "Сканы.djvu")
        #expect(book.metadata.title == "Сканы")
        #expect(book.spine.count == 2)
        #expect(book.layout.isFixed)
        #expect(book.toc.first?.children.first?.spineIndex == 1)
        #expect(cover.map { $0.count > 100 } == true)
        let node = try await book.content(of: book.spine[0])
        #expect(node.plainText.contains("Привет мир"))
    }

    /// Образец для ручной проверки в приложении: `DJVU_SAMPLE_OUT=/путь/книга.djvu`.
    @Test("Образец книги", .enabled(if: ProcessInfo.processInfo.environment["DJVU_SAMPLE_OUT"] != nil))
    func sample() throws {
        let width = 1240, height = 1754  // A5 при 300 dpi
        var components: [(id: String, form: [UInt8], isPage: Bool)] = []
        for number in 0..<3 {
            let text = Self.textPage(width: width, height: height, seed: UInt64(10 + number), reset: false)
            var chunks = [DjVuBuilder.info(width: width, height: height), DjVuBuilder.chunk("Sjbz", text.sjbz)]
            if number == 1 {
                // Цветная страница: фон-градиент в треть разрешения и тёмно-синие буквы.
                let bgWidth = (width + 2) / 3, bgHeight = (height + 2) / 3
                var luma = [Int](repeating: 0, count: bgWidth * bgHeight), cb = luma, cr = luma
                for y in 0..<bgHeight {
                    for x in 0..<bgWidth {
                        luma[y * bgWidth + x] = 90 - y * 60 / bgHeight
                        cb[y * bgWidth + x] = -20 + x * 30 / bgWidth
                        cr[y * bgWidth + x] = 25 - y * 20 / bgHeight
                    }
                }
                chunks += iw44Chunks(width: bgWidth, height: bgHeight, luma: luma, chroma: (cb, cr), slices: [40, 30]).chunks
                    .map { DjVuBuilder.chunk("BG44", $0) }
                chunks.append(DjVuBuilder.chunk("FGbz", [0] + DjVuBuilder.be16(1) + [120, 40, 20]))
            }
            let words = "Страница \(number + 1) образца DjVu"
            let bytes = Array(words.utf8)
            var txt = DjVuBuilder.be24(bytes.count) + bytes + [1]
            txt += [1] + DjVuBuilder.be16(0x8000) + DjVuBuilder.be16(0x8000) + DjVuBuilder.be16(0x8000 + width) + DjVuBuilder.be16(0x8000 + height)
                + DjVuBuilder.be16(0x8000) + DjVuBuilder.be24(bytes.count) + DjVuBuilder.be24(1)
            txt += [6] + DjVuBuilder.be16(0x8000 + 10) + DjVuBuilder.be16(0x8000 + 10) + DjVuBuilder.be16(0x8000 + 400) + DjVuBuilder.be16(0x8000 + 40)
                + DjVuBuilder.be16(0x8000) + DjVuBuilder.be24(bytes.count) + DjVuBuilder.be24(0)
            chunks.append(DjVuBuilder.chunk("TXTz", BZZEncoder.encode(txt)))
            components.append(("p\(number + 1).djvu", DjVuBuilder.form("DJVU", chunks), true))
        }
        func bookmark(_ title: String, _ url: String, children: Int) -> [UInt8] {
            [UInt8(children)] + DjVuBuilder.be24(Array(title.utf8).count) + Array(title.utf8) + DjVuBuilder.be24(Array(url.utf8).count) + Array(url.utf8)
        }
        let navm = DjVuBuilder.be16(3) + bookmark("Начало", "#1", children: 0) + bookmark("Цветная страница", "#p2.djvu", children: 1)
            + bookmark("Последняя", "#3", children: 0)
        let data = DjVuBuilder.bundle(components, navm: navm)
        try data.write(to: URL(fileURLWithPath: ProcessInfo.processInfo.environment["DJVU_SAMPLE_OUT"]!))
    }

    /// Замер: страница JB2 600 dpi A5 (3496×4961), около 4000 символов.
    /// `DJVU_BENCH=1 swift test -c release -Xswiftc -enable-testing --filter DjVuTests/benchmark`
    @Test("Замер скорости", .enabled(if: ProcessInfo.processInfo.environment["DJVU_BENCH"] != nil))
    func benchmark() throws {
        let width = 3496, height = 4961
        var random = SeededRandom(state: 99)
        var encoder = JB2Encoder()
        encoder.start(width: width, height: height)
        let alphabet = (0..<90).map { _ in glyph(&random, width: 34 + random.next(20), height: 48 + random.next(20), margin: 1) }
        var inLibrary = [Int: Int]()
        var direct = 0, copies = 0, refined = 0
        var y = height - 250
        while y > 250 {
            var x = 250
            while x < width - 300 {
                let letter = random.next(alphabet.count)
                let shape = alphabet[letter]
                // Как у cjb2 без потерь: первое появление — прямо, дальше — уточнение по библиотеке.
                if let index = inLibrary[letter], random.next(3) > 0 {
                    encoder.refine(index, to: shape, type: 6, left: x, bottom: y)
                    refined += 1
                } else if let index = inLibrary[letter] {
                    encoder.copy(index, left: x, bottom: y)
                    copies += 1
                } else {
                    inLibrary[letter] = encoder.library.count
                    encoder.newMark(shape, type: 1, left: x, bottom: y)
                    direct += 1
                }
                x += shape.width + 8
            }
            y -= 110
        }
        let sjbz = encoder.end()
        let data = DjVuBuilder.file(DjVuBuilder.form("DJVU", [DjVuBuilder.info(width: width, height: height, dpi: 600),
                                                              DjVuBuilder.chunk("Sjbz", sjbz)]))
        let document = try DjVuDocument(data: data)
        func measure(_ label: String, _ block: () throws -> Void) rethrows {
            let start = Date()
            for _ in 0..<3 { try block() }
            print("DJVU-BENCH \(label): \(Int(Date().timeIntervalSince(start) * 1000 / 3)) мс")
        }
        print("DJVU-BENCH символов: прямо \(direct), уточнением \(refined), копий \(copies); Sjbz \(sjbz.count / 1024) КБ")
        try measure("JB2 декодирование") { _ = try JB2Image.decode(sjbz) { nil } }
        try measure("страница целиком 1:1") { _ = try document.render(page: 0, width: width) }
        try measure("страница под экран (1170 px)") { _ = try document.render(page: 0, width: 1170) }

        // Худший случай: каждый символ свой и с шумом — всё кодируется прямо.
        var noisy = JB2Encoder()
        noisy.start(width: width, height: height)
        var noisyCount = 0
        var row = height - 250
        while row > 250 {
            var x = 250
            while x < width - 300 {
                let base = alphabet[random.next(alphabet.count)]
                var pixels = base.pixels
                for _ in 0..<(pixels.count / 12) { pixels[random.next(pixels.count)] ^= 1 }
                noisy.newMark(JB2Shape(width: base.width, height: base.height, pixels: pixels), type: 3, left: x, bottom: row)
                noisyCount += 1
                x += base.width + 8
            }
            row -= 110
        }
        let noisySjbz = noisy.end()
        let worst = try DjVuDocument(data: DjVuBuilder.file(DjVuBuilder.form("DJVU", [DjVuBuilder.info(width: width, height: height, dpi: 600),
                                                                                      DjVuBuilder.chunk("Sjbz", noisySjbz)])))
        try measure("худший случай, \(noisyCount) символов прямо с шумом (Sjbz \(noisySjbz.count / 1024) КБ), под экран") {
            _ = try worst.render(page: 0, width: 1170)
        }

        // Цветная страница: фон IW44 в треть разрешения.
        let bgWidth = (width + 2) / 3, bgHeight = (height + 2) / 3
        var luma = [Int](repeating: 0, count: bgWidth * bgHeight)
        for index in luma.indices { luma[index] = (index % bgWidth) % 200 - 100 + random.next(10) }
        let (chunks, _) = iw44Chunks(width: bgWidth, height: bgHeight, luma: luma, chroma: (luma, luma.map { -$0 }), slices: [72])
        let color = DjVuBuilder.file(DjVuBuilder.form("DJVU", [DjVuBuilder.info(width: width, height: height, dpi: 600),
                                                               DjVuBuilder.chunk("Sjbz", sjbz)] + chunks.map { DjVuBuilder.chunk("BG44", $0) }))
        let colored = try DjVuDocument(data: color)
        try measure("цветная страница под экран (1170 px), BG44 \(chunks[0].count / 1024) КБ") { _ = try colored.render(page: 0, width: 1170) }
    }
}
