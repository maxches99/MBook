import Foundation

/// Кусок IFF85: четыре буквы, длина (big-endian) и данные; FORM несёт тип и
/// вложенные куски. Куски выровнены по чётному смещению.
struct IFFChunk: Sendable {
    let id: String
    /// Данные куска в файле (для FORM — после четырёх букв типа).
    let range: Range<Int>
    let formType: String?
    let children: [IFFChunk]

    func child(_ id: String) -> IFFChunk? { children.first { $0.id == id } }
    func children(_ id: String) -> [IFFChunk] { children.filter { $0.id == id } }
}

enum IFF {
    static func uint32(_ bytes: UnsafeRawBufferPointer, _ offset: Int) -> Int {
        Int(bytes[offset]) << 24 | Int(bytes[offset + 1]) << 16 | Int(bytes[offset + 2]) << 8 | Int(bytes[offset + 3])
    }

    static func tag(_ bytes: UnsafeRawBufferPointer, _ offset: Int) -> String {
        String(decoding: bytes[offset..<(offset + 4)], as: UTF8.self)
    }

    /// Куски подряд в [start, end). `deep` — разбирать FORM рекурсивно.
    static func chunks(_ bytes: UnsafeRawBufferPointer, from start: Int, to end: Int, deep: Bool) throws -> [IFFChunk] {
        var result: [IFFChunk] = []
        var offset = start
        while offset + 8 <= end {
            let id = tag(bytes, offset)
            let size = uint32(bytes, offset + 4)
            let dataStart = offset + 8
            // Обрезанный последний кусок бывает у недокачанных файлов — берём сколько есть.
            let dataEnd = min(dataStart + size, end)
            if id == "FORM", dataEnd - dataStart >= 4 {
                let type = tag(bytes, dataStart)
                let children = deep ? try chunks(bytes, from: dataStart + 4, to: dataEnd, deep: deep) : []
                result.append(IFFChunk(id: id, range: (dataStart + 4)..<dataEnd, formType: type, children: children))
            } else {
                result.append(IFFChunk(id: id, range: dataStart..<dataEnd, formType: nil, children: []))
            }
            offset = dataStart + size + (size & 1)
        }
        return result
    }
}
