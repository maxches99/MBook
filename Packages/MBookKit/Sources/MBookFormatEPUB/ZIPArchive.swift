import Compression
import Foundation
import MBookDomain

/// Минимальный читатель ZIP: центральный каталог + stored/deflate.
/// Своё, а не ZIPFoundation — EPUB нужен ровно этот кусок формата, и зависимость
/// ради него не окупается (DECISIONS: зависимости MVP).
public struct ZIPArchive: Sendable {
    public struct Entry: Sendable {
        public let name: String
        let method: UInt16
        let compressedSize: Int
        let uncompressedSize: Int
        let localHeaderOffset: Int
    }

    private let bytes: [UInt8]
    public private(set) var entries: [String: Entry] = [:]
    /// Имена в нижнем регистре → настоящие: конвертеры под Windows пишут в OPF
    /// `Chapter1.xhtml`, а в архив кладут `chapter1.xhtml`.
    private var namesByLowercase: [String: String] = [:]

    public init(data: Data) throws {
        bytes = [UInt8](data)
        guard let eocd = Self.findEndOfCentralDirectory(in: bytes) else {
            throw BookError.corrupted(String(localized: "не найден конец центрального каталога ZIP"))
        }
        var offset = Int(Self.readUInt32(bytes, eocd + 16))
        let count = Int(Self.readUInt16(bytes, eocd + 10))

        for _ in 0..<count {
            guard offset + 46 <= bytes.count, Self.readUInt32(bytes, offset) == 0x0201_4b50 else { break }
            let method = Self.readUInt16(bytes, offset + 10)
            let compressedSize = Int(Self.readUInt32(bytes, offset + 20))
            let uncompressedSize = Int(Self.readUInt32(bytes, offset + 24))
            let nameLength = Int(Self.readUInt16(bytes, offset + 28))
            let extraLength = Int(Self.readUInt16(bytes, offset + 30))
            let commentLength = Int(Self.readUInt16(bytes, offset + 32))
            let localOffset = Int(Self.readUInt32(bytes, offset + 42))
            let nameStart = offset + 46
            guard nameStart + nameLength <= bytes.count else { break }
            // Архиваторы под Windows пишут разделитель пути обратным слэшем.
            let name = String(decoding: bytes[nameStart..<nameStart + nameLength], as: UTF8.self)
                .replacingOccurrences(of: "\\", with: "/")
            if !name.hasSuffix("/") {
                namesByLowercase[name.lowercased()] = name
                entries[name] = Entry(
                    name: name,
                    method: method,
                    compressedSize: compressedSize,
                    uncompressedSize: uncompressedSize,
                    localHeaderOffset: localOffset
                )
            }
            offset = nameStart + nameLength + extraLength + commentLength
        }

        guard !entries.isEmpty else { throw BookError.corrupted(String(localized: "ZIP не содержит файлов")) }
    }

    public func contains(_ name: String) -> Bool { entry(named: name) != nil }

    /// Размер файла в распакованном виде, если он есть в архиве.
    public func size(of name: String) -> Int? { entry(named: name)?.uncompressedSize }

    /// Файл по имени: точно, затем без учёта регистра и с раскодированным `%XX` —
    /// ссылки в OPF и XHTML расходятся с именами в архиве постоянно.
    private func entry(named name: String) -> Entry? {
        if let entry = entries[name] { return entry }
        let decoded = name.removingPercentEncoding ?? name
        if let entry = entries[decoded] { return entry }
        for candidate in [name, decoded] {
            if let actual = namesByLowercase[candidate.lowercased()] { return entries[actual] }
        }
        return nil
    }

    public func data(for name: String) throws -> Data {
        guard let entry = entry(named: name) else { throw BookError.resourceMissing(name) }
        let header = entry.localHeaderOffset
        guard header + 30 <= bytes.count, Self.readUInt32(bytes, header) == 0x0403_4b50 else {
            throw BookError.corrupted(String(localized: "битый локальный заголовок для \(name)"))
        }
        let nameLength = Int(Self.readUInt16(bytes, header + 26))
        let extraLength = Int(Self.readUInt16(bytes, header + 28))
        let start = header + 30 + nameLength + extraLength
        let end = start + entry.compressedSize
        guard end <= bytes.count else { throw BookError.corrupted(String(localized: "обрезанные данные \(name)")) }
        let payload = Array(bytes[start..<end])

        switch entry.method {
        case 0:
            return Data(payload)
        case 8:
            guard entry.uncompressedSize > 0 else { return Data() }
            return try Self.inflate(payload, expectedSize: entry.uncompressedSize, name: name)
        default:
            throw BookError.corrupted(String(localized: "метод сжатия \(entry.method) не поддерживается (\(name))"))
        }
    }

    static func inflate(_ payload: [UInt8], expectedSize: Int, name: String) throws -> Data {
        var output = Data(count: expectedSize)
        let written = output.withUnsafeMutableBytes { destination -> Int in
            guard let destinationBase = destination.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return payload.withUnsafeBufferPointer { source in
                guard let sourceBase = source.baseAddress else { return 0 }
                return compression_decode_buffer(
                    destinationBase, expectedSize, sourceBase, payload.count, nil, COMPRESSION_ZLIB
                )
            }
        }
        guard written > 0 else { throw BookError.corrupted(String(localized: "не удалось распаковать \(name)")) }
        return output.prefix(written)
    }

    // MARK: - Чтение чисел

    private static func findEndOfCentralDirectory(in bytes: [UInt8]) -> Int? {
        guard bytes.count >= 22 else { return nil }
        let lowerBound = max(0, bytes.count - 65_557)
        var index = bytes.count - 22
        while index >= lowerBound {
            if readUInt32(bytes, index) == 0x0605_4b50 { return index }
            index -= 1
        }
        return nil
    }

    private static func readUInt16(_ bytes: [UInt8], _ offset: Int) -> UInt16 {
        guard offset + 2 <= bytes.count else { return 0 }
        return UInt16(bytes[offset]) | UInt16(bytes[offset + 1]) << 8
    }

    private static func readUInt32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        guard offset + 4 <= bytes.count else { return 0 }
        return UInt32(bytes[offset]) | UInt32(bytes[offset + 1]) << 8
            | UInt32(bytes[offset + 2]) << 16 | UInt32(bytes[offset + 3]) << 24
    }
}
