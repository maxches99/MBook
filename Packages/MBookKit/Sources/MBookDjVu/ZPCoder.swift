import Foundation

/// Таблица адаптации ZP-кодера (DjVu3 Spec, приложение «Z′-coding»): для
/// каждого состояния вероятности — приращение интервала при MPS (Δ, `p`),
/// порог адаптации по MPS (θ, `m`), следующее состояние после MPS (`up`) и
/// после LPS (`dn`). Нечётное состояние — MPS равен 1, чётное — 0.
///
/// Состояния 1…82 — установившийся режим парами (MPS 1/0 с одной
/// вероятностью), 0 и 83…250 — начальная оценка по первым исходам контекста.
/// Таблица — нормативные данные формата: декодер обязан совпадать с ней бит в бит.
enum ZPTable {
    // p, m, up, dn
    static let rows: [(UInt16, UInt16, UInt8, UInt8)] = [
        (0x8000, 0x0000, 84, 145), (0x8000, 0x0000, 3, 4), (0x8000, 0x0000, 4, 3),
        (0x6BBD, 0x10A5, 5, 1), (0x6BBD, 0x10A5, 6, 2), (0x5D45, 0x1F28, 7, 3), (0x5D45, 0x1F28, 8, 4),
        (0x51B9, 0x2BD3, 9, 5), (0x51B9, 0x2BD3, 10, 6), (0x4813, 0x36E3, 11, 7), (0x4813, 0x36E3, 12, 8),
        (0x3FD5, 0x408C, 13, 9), (0x3FD5, 0x408C, 14, 10), (0x38B1, 0x48FD, 15, 11), (0x38B1, 0x48FD, 16, 12),
        (0x3275, 0x505D, 17, 13), (0x3275, 0x505D, 18, 14), (0x2CFD, 0x56D0, 19, 15), (0x2CFD, 0x56D0, 20, 16),
        (0x2825, 0x5C71, 21, 17), (0x2825, 0x5C71, 22, 18), (0x23AB, 0x615B, 23, 19), (0x23AB, 0x615B, 24, 20),
        (0x1F87, 0x65A5, 25, 21), (0x1F87, 0x65A5, 26, 22), (0x1BBB, 0x6962, 27, 23), (0x1BBB, 0x6962, 28, 24),
        (0x1845, 0x6CA2, 29, 25), (0x1845, 0x6CA2, 30, 26), (0x1523, 0x6F74, 31, 27), (0x1523, 0x6F74, 32, 28),
        (0x1253, 0x71E6, 33, 29), (0x1253, 0x71E6, 34, 30), (0x0FCF, 0x7404, 35, 31), (0x0FCF, 0x7404, 36, 32),
        (0x0D95, 0x75D6, 37, 33), (0x0D95, 0x75D6, 38, 34), (0x0B9D, 0x7768, 39, 35), (0x0B9D, 0x7768, 40, 36),
        (0x09E3, 0x78C2, 41, 37), (0x09E3, 0x78C2, 42, 38), (0x0861, 0x79EA, 43, 39), (0x0861, 0x79EA, 44, 40),
        (0x0711, 0x7AE7, 45, 41), (0x0711, 0x7AE7, 46, 42), (0x05F1, 0x7BBE, 47, 43), (0x05F1, 0x7BBE, 48, 44),
        (0x04F9, 0x7C75, 49, 45), (0x04F9, 0x7C75, 50, 46), (0x0425, 0x7D0F, 51, 47), (0x0425, 0x7D0F, 52, 48),
        (0x0371, 0x7D91, 53, 49), (0x0371, 0x7D91, 54, 50), (0x02D9, 0x7DFE, 55, 51), (0x02D9, 0x7DFE, 56, 52),
        (0x0259, 0x7E5A, 57, 53), (0x0259, 0x7E5A, 58, 54), (0x01ED, 0x7EA6, 59, 55), (0x01ED, 0x7EA6, 60, 56),
        (0x0193, 0x7EE6, 61, 57), (0x0193, 0x7EE6, 62, 58), (0x0149, 0x7F1A, 63, 59), (0x0149, 0x7F1A, 64, 60),
        (0x010B, 0x7F45, 65, 61), (0x010B, 0x7F45, 66, 62), (0x00D5, 0x7F6B, 67, 63), (0x00D5, 0x7F6B, 68, 64),
        (0x00A5, 0x7F8D, 69, 65), (0x00A5, 0x7F8D, 70, 66), (0x007B, 0x7FAA, 71, 67), (0x007B, 0x7FAA, 72, 68),
        (0x0057, 0x7FC3, 73, 69), (0x0057, 0x7FC3, 74, 70), (0x003B, 0x7FD7, 75, 71), (0x003B, 0x7FD7, 76, 72),
        (0x0023, 0x7FE7, 77, 73), (0x0023, 0x7FE7, 78, 74), (0x0013, 0x7FF2, 79, 75), (0x0013, 0x7FF2, 80, 76),
        (0x0007, 0x7FFA, 81, 77), (0x0007, 0x7FFA, 82, 78), (0x0001, 0x7FFF, 81, 79), (0x0001, 0x7FFF, 82, 80),
        // 83…: начальная оценка
        (0x5695, 0, 9, 85), (0x24EE, 0, 86, 226), (0x8000, 0, 5, 6), (0x0D30, 0, 88, 176),
        (0x481A, 0, 89, 143), (0x0481, 0, 90, 138), (0x3579, 0, 91, 141), (0x017A, 0, 92, 112),
        (0x24EF, 0, 93, 135), (0x007B, 0, 94, 104), (0x1978, 0, 95, 133), (0x0028, 0, 96, 100),
        (0x10CA, 0, 97, 129), (0x000D, 0, 82, 98), (0x0B5D, 0, 99, 127), (0x0034, 0, 76, 72),
        (0x078A, 0, 101, 125), (0x00A0, 0, 70, 102), (0x050F, 0, 103, 123), (0x0117, 0, 66, 60),
        (0x0358, 0, 105, 121), (0x01EA, 0, 106, 110), (0x0234, 0, 107, 119), (0x0144, 0, 66, 108),
        (0x0173, 0, 109, 117), (0x0234, 0, 60, 54), (0x00F5, 0, 111, 115), (0x0353, 0, 56, 48),
        (0x00A1, 0, 69, 113), (0x05C5, 0, 114, 134), (0x011A, 0, 65, 59), (0x03CF, 0, 116, 132),
        (0x01AA, 0, 61, 55), (0x0285, 0, 118, 130), (0x0286, 0, 57, 51), (0x01AB, 0, 120, 128),
        (0x03D3, 0, 53, 47), (0x011A, 0, 122, 126), (0x05C5, 0, 49, 41), (0x00BA, 0, 124, 62),
        (0x08AD, 0, 43, 37), (0x007A, 0, 72, 66), (0x0CCC, 0, 39, 31), (0x01EB, 0, 60, 54),
        (0x1302, 0, 33, 25), (0x02E6, 0, 56, 50), (0x1B81, 0, 29, 131), (0x045E, 0, 52, 46),
        (0x24EF, 0, 23, 17), (0x0690, 0, 48, 40), (0x2865, 0, 23, 15), (0x09DE, 0, 42, 136),
        (0x3987, 0, 137, 7), (0x0DC8, 0, 38, 32), (0x2C99, 0, 21, 139), (0x10CA, 0, 140, 172),
        (0x3B5F, 0, 15, 9), (0x0B5D, 0, 142, 170), (0x5695, 0, 9, 85), (0x078A, 0, 144, 168),
        (0x8000, 0, 141, 248), (0x050F, 0, 146, 166), (0x24EE, 0, 147, 247), (0x0358, 0, 148, 164),
        (0x0D30, 0, 149, 197), (0x0234, 0, 150, 162), (0x0481, 0, 151, 95), (0x0173, 0, 152, 160),
        (0x017A, 0, 153, 173), (0x00F5, 0, 154, 158), (0x007B, 0, 155, 165), (0x00A1, 0, 70, 156),
        (0x0028, 0, 157, 161), (0x011A, 0, 66, 60), (0x000D, 0, 81, 159), (0x01AA, 0, 62, 56),
        (0x0034, 0, 75, 71), (0x0286, 0, 58, 52), (0x00A0, 0, 69, 163), (0x03D3, 0, 54, 48),
        (0x0117, 0, 65, 59), (0x05C5, 0, 50, 42), (0x01EA, 0, 167, 171), (0x08AD, 0, 44, 38),
        (0x0144, 0, 65, 169), (0x0CCC, 0, 40, 32), (0x0234, 0, 59, 53), (0x1302, 0, 34, 26),
        (0x0353, 0, 55, 47), (0x1B81, 0, 30, 174), (0x05C5, 0, 175, 193), (0x24EF, 0, 24, 18),
        (0x03CF, 0, 177, 191), (0x2B74, 0, 178, 222), (0x0285, 0, 179, 189), (0x201D, 0, 180, 218),
        (0x01AB, 0, 181, 187), (0x1715, 0, 182, 216), (0x011A, 0, 183, 185), (0x0FB7, 0, 184, 214),
        (0x00BA, 0, 69, 61), (0x0A67, 0, 186, 212), (0x01EB, 0, 59, 53), (0x06E7, 0, 188, 210),
        (0x02E6, 0, 55, 49), (0x0496, 0, 190, 208), (0x045E, 0, 51, 45), (0x030D, 0, 192, 206),
        (0x0690, 0, 47, 39), (0x0206, 0, 194, 204), (0x09DE, 0, 41, 195), (0x0155, 0, 196, 202),
        (0x0DC8, 0, 37, 31), (0x00E1, 0, 198, 200), (0x2B74, 0, 199, 243), (0x0094, 0, 72, 64),
        (0x201D, 0, 201, 239), (0x0188, 0, 62, 56), (0x1715, 0, 203, 237), (0x0252, 0, 58, 52),
        (0x0FB7, 0, 205, 235), (0x0383, 0, 54, 48), (0x0A67, 0, 207, 233), (0x0547, 0, 50, 44),
        (0x06E7, 0, 209, 231), (0x07E2, 0, 46, 38), (0x0496, 0, 211, 229), (0x0BC0, 0, 40, 34),
        (0x030D, 0, 213, 227), (0x1178, 0, 36, 28), (0x0206, 0, 215, 225), (0x19DA, 0, 30, 22),
        (0x0155, 0, 217, 223), (0x24EF, 0, 26, 16), (0x00E1, 0, 219, 221), (0x320E, 0, 20, 220),
        (0x0094, 0, 71, 63), (0x432A, 0, 14, 8), (0x0188, 0, 61, 55), (0x447D, 0, 14, 224),
        (0x0252, 0, 57, 51), (0x5ECE, 0, 8, 2), (0x0383, 0, 53, 47), (0x8000, 0, 228, 87),
        (0x0547, 0, 49, 43), (0x481A, 0, 230, 246), (0x07E2, 0, 45, 37), (0x3579, 0, 232, 244),
        (0x0BC0, 0, 39, 33), (0x24EF, 0, 234, 238), (0x1178, 0, 35, 27), (0x1978, 0, 138, 236),
        (0x19DA, 0, 29, 21), (0x2865, 0, 24, 16), (0x24EF, 0, 25, 15), (0x3987, 0, 240, 8),
        (0x320E, 0, 19, 241), (0x2C99, 0, 22, 242), (0x432A, 0, 13, 7), (0x3B5F, 0, 16, 10),
        (0x447D, 0, 13, 245), (0x5695, 0, 10, 2), (0x5ECE, 0, 7, 1), (0x8000, 0, 244, 83),
        (0x8000, 0, 249, 250), (0x5695, 0, 10, 2), (0x481A, 0, 89, 143), (0x481A, 0, 230, 246),
        (0, 0, 0, 0), (0, 0, 0, 0), (0, 0, 0, 0), (0, 0, 0, 0), (0, 0, 0, 0),
    ]

    /// Таблицы — в неизменяемой памяти на всё время работы: горячий цикл
    /// декодера читает их по указателю, без проверок границ и ленивой инициализации.
    struct Pointers: @unchecked Sendable {
        let p: UnsafeMutablePointer<UInt32>
        let m: UnsafeMutablePointer<UInt32>
        let up: UnsafeMutablePointer<UInt8>
        let dn: UnsafeMutablePointer<UInt8>
    }

    static let pointers: Pointers = {
        let p = UnsafeMutablePointer<UInt32>.allocate(capacity: 256)
        let m = UnsafeMutablePointer<UInt32>.allocate(capacity: 256)
        let up = UnsafeMutablePointer<UInt8>.allocate(capacity: 256)
        let dn = UnsafeMutablePointer<UInt8>.allocate(capacity: 256)
        for (index, row) in rows.enumerated() {
            p[index] = UInt32(row.0)
            m[index] = UInt32(row.1)
            up[index] = row.2
            dn[index] = row.3
        }
        return Pointers(p: p, m: m, up: up, dn: dn)
    }()
}

/// Декодер ZP (Z′) — адаптивный двоичный арифметический кодер DjVu.
///
/// Регистры: `a` — нижняя граница текущего интервала `[a, 0x10000)`, `code` —
/// 16 бит входа в тех же координатах. Решение с контекстом: `z = a + Δ`;
/// `code ≥ z` — MPS (интервал `[z, 0x10000)`), иначе LPS (интервал `[a, z)`
/// сдвигается вверх). Перенормировка удваивает интервал, пока `a ≥ 0x8000`.
/// За концом данных вход дополняется единицами.
public struct ZPDecoder {
    private let bytes: [UInt8]
    private var position: Int
    private var reservoir: UInt64 = 0
    private var reservoirBits = 0
    private var a: UInt32 = 0
    private var code: UInt32 = 0
    /// `min(code, 0x7fff)`: решение с `z ≤ fence` — MPS без перенормировки.
    private var fence: UInt32 = 0
    private let table = ZPTable.pointers

    public init(_ data: some Collection<UInt8>) {
        bytes = Array(data)
        position = 0
        code = readBits(16)
        fence = min(code, 0x7FFF)
    }

    @inline(__always)
    private mutating func readBits(_ count: Int) -> UInt32 {
        if reservoirBits < count { refill() }
        reservoirBits -= count
        return UInt32(truncatingIfNeeded: reservoir >> UInt64(reservoirBits)) & ((1 << UInt32(count)) - 1)
    }

    private mutating func refill() {
        while reservoirBits <= 56 {
            let byte: UInt8 = position < bytes.count ? bytes[position] : 0xFF
            position += 1
            reservoir = (reservoir << 8) | UInt64(byte)
            reservoirBits += 8
        }
    }

    /// Бит с адаптивным контекстом.
    @inline(__always)
    public mutating func decode(_ context: inout UInt8) -> Int {
        let state = Int(context)
        let z = a &+ table.p[state]
        if z <= fence {
            a = z
            return state & 1
        }
        return decodeSlow(&context, z: z)
    }

    public mutating func decodeBool(_ context: inout UInt8) -> Bool { decode(&context) != 0 }

    private mutating func decodeSlow(_ context: inout UInt8, z start: UInt32) -> Int {
        let state = Int(context)
        var z = start
        // Интервал не должен «перевернуться»: z ограничено сверху.
        let d = 0x6000 &+ ((z &+ a) >> 2)
        if z > d { z = d }
        if z > code {
            // LPS: интервал [a, z) переезжает вверх, контекст — по таблице dn.
            let bit = (state & 1) ^ 1
            z = 0x10000 &- z
            a = a &+ z
            code = code &+ z
            context = table.dn[state]
            let shift = Int((~a & 0xFFFF).leadingZeroBitCount) - 16
            a = (a << UInt32(shift)) & 0xFFFF
            code = ((code << UInt32(shift)) & 0xFFFF) | readBits(shift)
            fence = min(code, 0x7FFF)
            return bit
        }
        // MPS с перенормировкой: адаптация только здесь и только выше порога θ.
        if a >= table.m[state] { context = table.up[state] }
        a = (z << 1) & 0xFFFF
        code = ((code << 1) & 0xFFFF) | readBits(1)
        fence = min(code, 0x7FFF)
        return state & 1
    }

    /// «Честный» проходной бит: вероятность ровно 1/2 (BZZ — размер блока).
    public mutating func decodeRaw() -> Int { decodeSimple(z: 0x8000 &+ (a >> 1)) }

    /// Проходной бит IW44 (знак и уточнение коэффициентов): `z = 0x8000 + 3a/8`.
    public mutating func decodeIW() -> Int { decodeSimple(z: 0x8000 &+ ((a &+ a &+ a) >> 3)) }

    private mutating func decodeSimple(z start: UInt32) -> Int {
        var z = start
        if z > code {
            z = 0x10000 &- z
            a = a &+ z
            code = code &+ z
            let shift = Int((~a & 0xFFFF).leadingZeroBitCount) - 16
            a = (a << UInt32(shift)) & 0xFFFF
            code = ((code << UInt32(shift)) & 0xFFFF) | readBits(shift)
            fence = min(code, 0x7FFF)
            return 1
        }
        a = (z << 1) & 0xFFFF
        code = ((code << 1) & 0xFFFF) | readBits(1)
        fence = min(code, 0x7FFF)
        return 0
    }
}
