import Foundation
import zlib

public enum DictionaryError: Error, LocalizedError, Equatable {
    case unreadable(String)
    case missingPart(String)
    case unsupported(String)
    case empty(String)

    public var errorDescription: String? {
        switch self {
        case .unreadable(let detail): String(localized: "Словарь не читается: \(detail)")
        case .missingPart(let detail): detail
        case .unsupported(let detail): detail
        case .empty(let name): String(localized: "В словаре «\(name)» нет статей")
        }
    }
}

/// gzip и dictzip через системный zlib.
///
/// dictzip — тот же gzip, но сжатый кусками по ~58 КБ со сбросом словаря между
/// ними, а таблица размеров кусков лежит в поле `RA` заголовка. Поэтому статью из
/// середины `.dict.dz` на сотни мегабайт можно прочитать, распаковав один-два
/// куска, а не весь файл.
public enum GZip {
    /// Распаковать gzip (и dictzip — это тоже gzip) потоком из файла в файл:
    /// в памяти не больше пары буферов. Несколько склеенных gzip-потоков — подряд.
    public static func inflate(file source: URL, to target: URL, limit: Int64 = 4 << 30) throws {
        guard let input = InputStream(url: source) else { throw DictionaryError.unreadable(source.lastPathComponent) }
        FileManager.default.createFile(atPath: target.path, contents: nil)
        let output = try FileHandle(forWritingTo: target)
        defer { try? output.close() }
        input.open()
        defer { input.close() }

        var stream = z_stream()
        guard inflateInit2_(&stream, 15 + 32, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            throw DictionaryError.unreadable(source.lastPathComponent)
        }
        defer { inflateEnd(&stream) }
        let chunk = 256 * 1024
        var inBuffer = [UInt8](repeating: 0, count: chunk)
        var outBuffer = [UInt8](repeating: 0, count: chunk)
        var written: Int64 = 0
        var finished = false
        var trailing = false  // после конца потока — следующий поток или мусор
        reading: while true {
            let read = input.read(&inBuffer, maxLength: chunk)
            if read < 0 { throw DictionaryError.unreadable(source.lastPathComponent) }
            if read == 0 { break }
            var offset = 0
            var more = true
            while more {
                if finished {
                    guard offset < read else { break }
                    // Следующий gzip-поток в том же файле.
                    guard inflateReset(&stream) == Z_OK else { throw DictionaryError.unreadable(source.lastPathComponent) }
                    finished = false
                    trailing = true
                }
                let status: Int32 = inBuffer.withUnsafeMutableBufferPointer { inPointer in
                    outBuffer.withUnsafeMutableBufferPointer { outPointer in
                        stream.next_in = inPointer.baseAddress! + offset
                        stream.avail_in = uInt(read - offset)
                        stream.next_out = outPointer.baseAddress
                        stream.avail_out = uInt(chunk)
                        return zlib.inflate(&stream, Z_NO_FLUSH)
                    }
                }
                let produced = chunk - Int(stream.avail_out)
                offset = read - Int(stream.avail_in)
                if produced > 0 {
                    trailing = false
                    try output.write(contentsOf: outBuffer[0..<produced])
                    written += Int64(produced)
                    guard written <= limit else { throw DictionaryError.unsupported(String(localized: "словарь распаковывается больше чем в 4 ГБ")) }
                }
                switch status {
                case Z_STREAM_END:
                    finished = true
                case Z_OK, Z_BUF_ERROR:
                    break
                default:
                    // Нули или мусор после последнего потока — не ошибка.
                    if trailing { break reading }
                    throw DictionaryError.unreadable(source.lastPathComponent)
                }
                more = offset < read || produced == chunk
                if status == Z_BUF_ERROR, produced == 0 { more = false }
            }
        }
    }

    /// Распаковать gzip из памяти (для небольших файлов: `.idx.gz`, `.syn.dz`).
    public static func inflate(_ data: Data) throws -> Data {
        var result = Data()
        var stream = z_stream()
        guard inflateInit2_(&stream, 15 + 32, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            throw DictionaryError.unreadable("gzip")
        }
        defer { inflateEnd(&stream) }
        let chunk = 256 * 1024
        var outBuffer = [UInt8](repeating: 0, count: chunk)
        try data.withUnsafeBytes { (input: UnsafeRawBufferPointer) in
            guard let base = input.bindMemory(to: UInt8.self).baseAddress else { return }
            stream.next_in = UnsafeMutablePointer(mutating: base)
            stream.avail_in = uInt(input.count)
            while true {
                let status: Int32 = outBuffer.withUnsafeMutableBufferPointer { out in
                    stream.next_out = out.baseAddress
                    stream.avail_out = uInt(chunk)
                    return zlib.inflate(&stream, Z_NO_FLUSH)
                }
                result.append(contentsOf: outBuffer[0..<(chunk - Int(stream.avail_out))])
                if status == Z_STREAM_END {
                    if stream.avail_in > 0, inflateReset(&stream) == Z_OK { continue }
                    return
                }
                guard status == Z_OK || (status == Z_BUF_ERROR && stream.avail_in > 0) else {
                    if status == Z_BUF_ERROR { return }
                    throw DictionaryError.unreadable("gzip")
                }
            }
        }
        return result
    }

    /// Начинается ли файл с подписи gzip.
    public static func isGZip(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        let head = (try? handle.read(upToCount: 2)) ?? Data()
        return head == Data([0x1F, 0x8B])
    }
}

/// Чтение `.dict.dz` с произвольного места. Куски распаковываются по одному,
/// последние несколько держатся в памяти: соседние статьи обычно в том же куске.
public final class DictZipReader: @unchecked Sendable {
    let chunkLength: Int
    /// Смещение каждого куска в файле; последнее — конец данных.
    let chunkOffsets: [Int]
    private let file: Data
    private let lock = NSLock()
    private var cache: [(index: Int, data: Data)] = []

    /// nil — файл не dictzip (обычный gzip без таблицы кусков).
    public init?(url: URL) throws {
        let data = try Data(contentsOf: url, options: .alwaysMapped)
        guard let header = Self.parseHeader(data) else { return nil }
        file = data
        chunkLength = header.chunkLength
        var offsets = [header.dataStart]
        for size in header.sizes { offsets.append(offsets[offsets.count - 1] + size) }
        guard let last = offsets.last, last <= data.count else { return nil }
        chunkOffsets = offsets
    }

    struct Header {
        var chunkLength: Int
        var sizes: [Int]
        var dataStart: Int
    }

    static func parseHeader(_ data: Data) -> Header? {
        let bytes = [UInt8](data.prefix(65_600))
        guard bytes.count > 12, bytes[0] == 0x1F, bytes[1] == 0x8B, bytes[2] == 8 else { return nil }
        let flags = bytes[3]
        guard flags & 4 != 0 else { return nil }  // FEXTRA
        let extraLength = Int(bytes[10]) | Int(bytes[11]) << 8
        var position = 12
        let extraEnd = position + extraLength
        guard extraEnd <= bytes.count else { return nil }
        var header: Header?
        while position + 4 <= extraEnd {
            let id = (bytes[position], bytes[position + 1])
            let length = Int(bytes[position + 2]) | Int(bytes[position + 3]) << 8
            let body = position + 4
            guard body + length <= extraEnd else { return nil }
            if id == (UInt8(ascii: "R"), UInt8(ascii: "A")), length >= 6 {
                let chunkLength = Int(bytes[body + 2]) | Int(bytes[body + 3]) << 8
                let count = Int(bytes[body + 4]) | Int(bytes[body + 5]) << 8
                guard length >= 6 + count * 2, chunkLength > 0 else { return nil }
                var sizes: [Int] = []
                sizes.reserveCapacity(count)
                for i in 0..<count {
                    let at = body + 6 + i * 2
                    sizes.append(Int(bytes[at]) | Int(bytes[at + 1]) << 8)
                }
                header = Header(chunkLength: chunkLength, sizes: sizes, dataStart: 0)
            }
            position = body + length
        }
        guard var result = header else { return nil }
        position = extraEnd
        if flags & 8 != 0 {  // FNAME
            while position < bytes.count, bytes[position] != 0 { position += 1 }
            position += 1
        }
        if flags & 16 != 0 {  // FCOMMENT
            while position < bytes.count, bytes[position] != 0 { position += 1 }
            position += 1
        }
        if flags & 2 != 0 { position += 2 }  // FHCRC
        guard position < bytes.count else { return nil }
        result.dataStart = position
        return result
    }

    public var uncompressedCapacity: Int { chunkLength * (chunkOffsets.count - 1) }

    public func read(offset: Int, length: Int) throws -> Data {
        guard length > 0 else { return Data() }
        let first = offset / chunkLength
        let last = (offset + length - 1) / chunkLength
        guard first >= 0, last < chunkOffsets.count - 1 else { throw DictionaryError.unreadable("dict.dz") }
        var result = Data()
        result.reserveCapacity(length)
        for index in first...last {
            let chunk = try self.chunk(index)
            let start = index == first ? offset - first * chunkLength : 0
            let end = index == last ? offset + length - index * chunkLength : chunk.count
            guard start <= end, end <= chunk.count else { throw DictionaryError.unreadable("dict.dz") }
            result.append(chunk[chunk.startIndex + start..<chunk.startIndex + end])
        }
        return result
    }

    private func chunk(_ index: Int) throws -> Data {
        lock.lock()
        if let hit = cache.first(where: { $0.index == index }) {
            lock.unlock()
            return hit.data
        }
        lock.unlock()
        let compressed = file[chunkOffsets[index]..<chunkOffsets[index + 1]]
        let data = try Self.inflateRaw(compressed, capacity: chunkLength)
        lock.lock()
        cache.append((index, data))
        if cache.count > 4 { cache.removeFirst() }
        lock.unlock()
        return data
    }

    /// Кусок dictzip — «сырой» deflate после полного сброса: распаковывается сам по себе.
    static func inflateRaw(_ compressed: Data, capacity: Int) throws -> Data {
        var stream = z_stream()
        guard inflateInit2_(&stream, -15, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            throw DictionaryError.unreadable("dict.dz")
        }
        defer { inflateEnd(&stream) }
        var output = [UInt8](repeating: 0, count: capacity)
        let status: Int32 = compressed.withUnsafeBytes { input in
            output.withUnsafeMutableBufferPointer { out in
                stream.next_in = UnsafeMutablePointer(mutating: input.bindMemory(to: UInt8.self).baseAddress)
                stream.avail_in = uInt(input.count)
                stream.next_out = out.baseAddress
                stream.avail_out = uInt(capacity)
                return zlib.inflate(&stream, Z_SYNC_FLUSH)
            }
        }
        guard status == Z_OK || status == Z_STREAM_END || status == Z_BUF_ERROR else { throw DictionaryError.unreadable("dict.dz") }
        return Data(output[0..<(capacity - Int(stream.avail_out))])
    }

    /// Сжать данные в dictzip — для тестов и проверки: так же, как `dictzip`.
    static func compress(_ data: Data, chunkLength: Int = 58_315) throws -> Data {
        var stream = z_stream()
        guard deflateInit2_(&stream, 6, Z_DEFLATED, -15, 8, Z_DEFAULT_STRATEGY, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            throw DictionaryError.unreadable("deflate")
        }
        defer { deflateEnd(&stream) }
        let bytes = [UInt8](data)
        var body = Data()
        var sizes: [Int] = []
        var start = 0
        repeat {
            let end = min(bytes.count, start + chunkLength)
            var piece = Array(bytes[start..<end])
            var out = [UInt8](repeating: 0, count: chunkLength + chunkLength / 10 + 64)
            let isLast = end == bytes.count
            let outCapacity = out.count
            let status: Int32 = piece.withUnsafeMutableBufferPointer { input in
                out.withUnsafeMutableBufferPointer { output in
                    stream.next_in = input.baseAddress
                    stream.avail_in = uInt(input.count)
                    stream.next_out = output.baseAddress
                    stream.avail_out = uInt(outCapacity)
                    return deflate(&stream, isLast ? Z_FINISH : Z_FULL_FLUSH)
                }
            }
            guard status == Z_OK || status == Z_STREAM_END else { throw DictionaryError.unreadable("deflate") }
            let produced = outCapacity - Int(stream.avail_out)
            sizes.append(produced)
            body.append(contentsOf: out[0..<produced])
            start = end
        } while start < bytes.count

        var header = Data([0x1F, 0x8B, 8, 4, 0, 0, 0, 0, 0, 3])
        let extraLength = 4 + 6 + sizes.count * 2
        let subLength = 6 + sizes.count * 2
        func le16(_ value: Int) -> [UInt8] { [UInt8(value & 0xFF), UInt8(value >> 8 & 0xFF)] }
        header.append(contentsOf: le16(extraLength))
        header.append(contentsOf: [UInt8(ascii: "R"), UInt8(ascii: "A")] + le16(subLength) + le16(1) + le16(chunkLength) + le16(sizes.count))
        for size in sizes { header.append(contentsOf: le16(size)) }
        let crc = bytes.withUnsafeBufferPointer { crc32(0, $0.baseAddress, uInt($0.count)) }
        var trailer = Data()
        for shift in stride(from: 0, to: 32, by: 8) { trailer.append(UInt8(truncatingIfNeeded: crc >> UInt(shift))) }
        for shift in stride(from: 0, to: 32, by: 8) { trailer.append(UInt8(truncatingIfNeeded: bytes.count >> shift)) }
        return header + body + trailer
    }
}
