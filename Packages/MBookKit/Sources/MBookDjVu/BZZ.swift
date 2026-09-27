import Foundation

/// BZZ — универсальное сжатие DjVu (DIRM, NAVM, TXTz, ANTz, палитра FGbz):
/// преобразование Барроуза — Уилера по блокам, «почти move-to-front» с оценкой
/// частот и ZP-кодер для номеров в списке.
public enum BZZ {
    static let maxBlockSize = 4096 * 1024

    public static func decode(_ data: some Collection<UInt8>) throws -> [UInt8] {
        let input = Array(data)
        // Проходной бит BZZ — вероятность 1/2. Если поток не сходится (размер
        // блока нелеп или обратное BWT не замыкается), пробуем вариант IW44:
        // так декодер переживёт расхождение в трактовке проходного режима.
        do {
            return try decode(input, raw: { $0.decodeRaw() })
        } catch {
            if let fallback = try? decode(input, raw: { $0.decodeIW() }) { return fallback }
            throw error
        }
    }

    private static func decode(_ input: [UInt8], raw: (inout ZPDecoder) -> Int) throws -> [UInt8] {
        var zp = ZPDecoder(input)
        var contexts = [UInt8](repeating: 0, count: 262)
        var output: [UInt8] = []
        while true {
            var size = 0
            for _ in 0..<24 { size = (size << 1) | raw(&zp) }
            if size == 0 { break }
            guard size <= maxBlockSize else { throw DjVuError.corrupted("BZZ: блок \(size) байт") }
            try decodeBlock(size: size, zp: &zp, contexts: &contexts, raw: raw, into: &output)
        }
        return output
    }

    private static func decodeBlock(size: Int, zp: inout ZPDecoder, contexts: inout [UInt8],
                                    raw: (inout ZPDecoder) -> Int, into output: inout [UInt8]) throws {
        // Скорость забывания частот: 0, 1 или 2.
        var fshift = 0
        if raw(&zp) != 0 {
            fshift += 1
            if raw(&zp) != 0 { fshift += 1 }
        }
        var mtf = [UInt8](repeating: 0, count: 256)
        for index in 0..<256 { mtf[index] = UInt8(index) }
        var freq = [UInt32](repeating: 0, count: 4)
        var fadd: UInt32 = 4
        var block = [UInt8](repeating: 0, count: size)
        var mtfno = 3
        var markerPosition = -1

        func binary(_ base: Int, bits: Int) -> Int {
            // Двоичное дерево на (1 << bits) − 1 контекстах начиная с base.
            var n = 1
            let limit = 1 << bits
            while n < limit { n = (n << 1) | zp.decode(&contexts[base + n - 1]) }
            return n - limit
        }

        for index in 0..<size {
            let ctxid = min(2, mtfno)
            if zp.decode(&contexts[ctxid]) != 0 {
                mtfno = 0
            } else if zp.decode(&contexts[3 + ctxid]) != 0 {
                mtfno = 1
            } else {
                // Группы 2–3, 4–7, … 128–255: флаг группы и номер внутри неё.
                var base = 6
                var found = false
                for bits in 1...7 {
                    if zp.decode(&contexts[base]) != 0 {
                        mtfno = (1 << bits) + binary(base + 1, bits: bits)
                        found = true
                        break
                    }
                    base += 1 << bits
                }
                if !found {
                    // Маркер конца строки BWT.
                    mtfno = 256
                    block[index] = 0
                    markerPosition = index
                    continue
                }
            }
            let symbol = mtf[mtfno]
            block[index] = symbol
            // Сдвиг списка с учётом частот первых четырёх позиций.
            fadd = fadd &+ (fadd >> UInt32(fshift))
            if fadd > 0x1000_0000 {
                fadd >>= 24
                for k in 0..<4 { freq[k] >>= 24 }
            }
            var fc = fadd
            if mtfno < 4 { fc = fc &+ freq[mtfno] }
            var k = mtfno
            while k >= 4 {
                mtf[k] = mtf[k - 1]
                k -= 1
            }
            while k > 0, fc >= freq[k - 1] {
                mtf[k] = mtf[k - 1]
                freq[k] = freq[k - 1]
                k -= 1
            }
            mtf[k] = symbol
            freq[k] = fc
        }
        guard markerPosition >= 1, markerPosition < size else { throw DjVuError.corrupted("BZZ: нет маркера блока") }

        // Обратное BWT: маркер — наименьший символ, он первый в отсортированном столбце.
        var counts = [Int](repeating: 0, count: 256)
        var ranks = [Int32](repeating: 0, count: size)
        for index in 0..<size where index != markerPosition {
            let symbol = Int(block[index])
            ranks[index] = Int32(counts[symbol])
            counts[symbol] += 1
        }
        var starts = [Int](repeating: 0, count: 256)
        var total = 1
        for symbol in 0..<256 {
            starts[symbol] = total
            total += counts[symbol]
        }
        var decoded = [UInt8](repeating: 0, count: size - 1)
        var row = 0
        var last = size - 1
        while last > 0 {
            let symbol = block[row]
            last -= 1
            decoded[last] = symbol
            row = starts[Int(symbol)] + Int(ranks[row])
            guard row < size else { throw DjVuError.corrupted("BZZ: разрыв BWT") }
        }
        guard row == markerPosition else { throw DjVuError.corrupted("BZZ: BWT не сошлось") }
        output.append(contentsOf: decoded)
    }
}

public enum DjVuError: Error, Sendable, LocalizedError {
    case corrupted(String)
    case unsupported(String)

    public var errorDescription: String? {
        switch self {
        case .corrupted(let detail): String(localized: "DjVu повреждён: \(detail)")
        case .unsupported(let detail): String(localized: "DjVu не поддерживается: \(detail)")
        }
    }
}
