import Foundation
import MBookDomain

/// Составной файл Microsoft (OLE2, Compound File Binary): «файловая система в
/// файле», в ней лежат потоки старого Word — `WordDocument`, `1Table`, `Data`,
/// сводка `\u{5}SummaryInformation`. Разбираем сами: на iOS системного
/// читателя нет. Только чтение и только потоки верхнего уровня — Word'у хватает.
struct CompoundFile {
    static let signature: [UInt8] = [0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1]

    private static let endOfChain: UInt32 = 0xFFFF_FFFE
    private static let freeSector: UInt32 = 0xFFFF_FFFF
    private static let noStream: UInt32 = 0xFFFF_FFFF

    private struct Entry {
        var name: String
        var type: UInt8
        var left, right, child: UInt32
        var start: UInt32
        var size: Int
    }

    private let bytes: [UInt8]
    private let sectorSize: Int
    private let miniSectorSize: Int
    private let miniCutoff: Int
    private let fat: [UInt32]
    private let miniFAT: [UInt32]
    private let miniStream: [UInt8]
    /// Потоки корня по имени.
    private let streams: [String: Entry]

    static func isCompound(_ data: Data) -> Bool { data.prefix(8).elementsEqual(signature) }

    init(data: Data) throws {
        let bytes = [UInt8](data)
        guard bytes.count >= 512, bytes.starts(with: Self.signature) else {
            throw BookError.corrupted(String(localized: "не составной файл Microsoft"))
        }
        self.bytes = bytes
        let shift = Int(Self.u16(bytes, 0x1E))
        let miniShift = Int(Self.u16(bytes, 0x20))
        guard (7...16).contains(shift), (2...shift).contains(miniShift) else { throw BookError.corrupted("размер сектора CFB") }
        sectorSize = 1 << shift
        miniSectorSize = 1 << miniShift
        miniCutoff = Int(Self.u32(bytes, 0x38))
        let fatCount = Int(Self.u32(bytes, 0x2C))
        let directoryStart = Self.u32(bytes, 0x30)
        let miniFATStart = Self.u32(bytes, 0x3C)
        var difatSector = Self.u32(bytes, 0x44)

        // DIFAT: первые 109 номеров секторов FAT — в заголовке, остальные — цепочкой.
        var fatSectors: [UInt32] = (0..<109).map { Self.u32(bytes, 0x4C + $0 * 4) }
        var guardCount = 0
        let perSector = sectorSize / 4
        while difatSector < 0xFFFF_FFFA, guardCount < 1 << 16 {
            let offset = (Int(difatSector) + 1) * sectorSize
            guard offset + sectorSize <= bytes.count else { break }
            for index in 0..<(perSector - 1) { fatSectors.append(Self.u32(bytes, offset + index * 4)) }
            difatSector = Self.u32(bytes, offset + (perSector - 1) * 4)
            guardCount += 1
        }
        var fat: [UInt32] = []
        fat.reserveCapacity(fatCount * perSector)
        for sector in fatSectors.prefix(fatCount) where sector < 0xFFFF_FFFA {
            let offset = (Int(sector) + 1) * sectorSize
            guard offset + sectorSize <= bytes.count else { continue }
            for index in 0..<perSector { fat.append(Self.u32(bytes, offset + index * 4)) }
        }
        self.fat = fat

        // Каталог: записи по 128 байт.
        let directory = Self.chain(bytes, fat: fat, start: directoryStart, sectorSize: sectorSize)
        var entries: [Entry] = []
        var offset = 0
        while offset + 128 <= directory.count {
            let nameLength = min(Int(Self.u16(directory, offset + 0x40)), 64)
            // Длина имени — в байтах, с завершающим нулём.
            let units = (0..<max(nameLength / 2 - 1, 0)).map { Self.u16(directory, offset + $0 * 2) }
            let low = Int(Self.u32(directory, offset + 0x78))
            let high = Int(Self.u32(directory, offset + 0x7C))
            entries.append(Entry(
                name: String(decoding: units, as: UTF16.self),
                type: directory[offset + 0x42],
                left: Self.u32(directory, offset + 0x44),
                right: Self.u32(directory, offset + 0x48),
                child: Self.u32(directory, offset + 0x4C),
                start: Self.u32(directory, offset + 0x74),
                // У версии 3 старшая половина размера — мусор, у 4 — честная.
                size: shift == 9 ? low : low | (high << 32)
            ))
            offset += 128
        }
        guard let root = entries.first, root.type == 5 else { throw BookError.corrupted(String(localized: "нет корня CFB")) }

        miniFAT = {
            let raw = Self.chain(bytes, fat: fat, start: miniFATStart, sectorSize: 1 << shift)
            return stride(from: 0, to: raw.count - 3, by: 4).map { Self.u32(raw, $0) }
        }()
        var mini = Self.chain(bytes, fat: fat, start: root.start, sectorSize: sectorSize)
        if mini.count > root.size { mini.removeSubrange(root.size...) }
        miniStream = mini

        // Дети корня — обход красно-чёрного дерева, с защитой от петель.
        var streams: [String: Entry] = [:]
        var stack = [root.child]
        var seen: Set<UInt32> = []
        while let id = stack.popLast() {
            guard id != Self.noStream, Int(id) < entries.count, seen.insert(id).inserted else { continue }
            let entry = entries[Int(id)]
            if entry.type == 2 { streams[entry.name] = entry }
            stack.append(entry.left)
            stack.append(entry.right)
        }
        self.streams = streams
    }

    func contains(_ name: String) -> Bool { streams[name] != nil }

    /// Содержимое потока верхнего уровня.
    func stream(_ name: String) throws -> [UInt8] {
        guard let entry = streams[name] else { throw BookError.resourceMissing(name) }
        var data: [UInt8]
        if entry.size < miniCutoff {
            data = []
            var sector = entry.start
            var steps = 0
            while sector != Self.endOfChain, Int(sector) < miniFAT.count, steps <= miniFAT.count {
                let offset = Int(sector) * miniSectorSize
                guard offset + miniSectorSize <= miniStream.count else { break }
                data.append(contentsOf: miniStream[offset..<offset + miniSectorSize])
                sector = miniFAT[Int(sector)]
                steps += 1
            }
        } else {
            data = Self.chain(bytes, fat: fat, start: entry.start, sectorSize: sectorSize)
        }
        guard data.count >= entry.size else { throw BookError.corrupted(String(localized: "поток \(name) обрезан")) }
        data.removeSubrange(entry.size...)
        return data
    }

    private static func chain(_ bytes: [UInt8], fat: [UInt32], start: UInt32, sectorSize: Int) -> [UInt8] {
        var data: [UInt8] = []
        var sector = start
        var steps = 0
        while sector < 0xFFFF_FFFA, Int(sector) < fat.count, steps <= fat.count {
            let offset = (Int(sector) + 1) * sectorSize
            guard offset + sectorSize <= bytes.count else {
                // Последний сектор файла бывает недописан — берём, что есть.
                if offset < bytes.count { data.append(contentsOf: bytes[offset...]) }
                break
            }
            data.append(contentsOf: bytes[offset..<offset + sectorSize])
            sector = fat[Int(sector)]
            steps += 1
        }
        return data
    }

    static func u16(_ bytes: [UInt8], _ offset: Int) -> UInt16 {
        guard offset >= 0, offset + 2 <= bytes.count else { return 0 }
        return UInt16(bytes[offset]) | UInt16(bytes[offset + 1]) << 8
    }

    static func u32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        guard offset >= 0, offset + 4 <= bytes.count else { return 0 }
        return UInt32(bytes[offset]) | UInt32(bytes[offset + 1]) << 8 | UInt32(bytes[offset + 2]) << 16 | UInt32(bytes[offset + 3]) << 24
    }
}
