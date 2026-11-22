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

    /// Сам архив, без копии в массив: у отображённого файла это чистые страницы,
    /// которые система забирает обратно, а не память приложения (ADR-068).
    private let data: Data
    public private(set) var entries: [String: Entry] = [:]
    /// Имена в нижнем регистре → настоящие: конвертеры под Windows пишут в OPF
    /// `Chapter1.xhtml`, а в архив кладут `chapter1.xhtml`.
    private var namesByLowercase: [String: String] = [:]

    public init(data: Data) throws {
        // Индексы `Data` у среза начинаются не с нуля; разбор ниже — по смещениям от начала.
        self.data = data.startIndex == 0 ? data : Data(data)
        let parsed: ([String: Entry], [String: String])? = self.data.withUnsafeBytes { bytes in
            guard let eocd = Self.findEndOfCentralDirectory(in: bytes) else { return nil }
            var entries: [String: Entry] = [:]
            var namesByLowercase: [String: String] = [:]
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
                let name = String(decoding: UnsafeRawBufferPointer(rebasing: bytes[nameStart..<nameStart + nameLength]), as: UTF8.self)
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
            return (entries, namesByLowercase)
        }
        guard let parsed else {
            throw BookError.corrupted(String(localized: "не найден конец центрального каталога ZIP"))
        }
        entries = parsed.0
        namesByLowercase = parsed.1
        guard !entries.isEmpty else { throw BookError.corrupted(String(localized: "ZIP не содержит файлов")) }
    }

    public func contains(_ name: String) -> Bool { entry(named: name) != nil }

    /// Корень книги EPUB в архиве: "" — `META-INF/container.xml` лежит в корне, «Папка/» —
    /// архив перепаковали вместе с папкой книги (FORMATS §1.5). Папка ищется на одном
    /// уровне и только одна: архив с несколькими распакованными книгами — не книга. nil — не EPUB.
    public var epubRoot: String? {
        if contains("META-INF/container.xml") { return "" }
        let suffix = "meta-inf/container.xml"
        let nested = namesByLowercase.keys.filter { name in
            guard name.hasSuffix("/" + suffix) else { return false }
            return !name.dropLast(suffix.count + 1).contains("/")
        }
        guard nested.count == 1, let name = namesByLowercase[nested[0]] else { return nil }
        return String(name.dropLast(suffix.count))
    }

    /// Тот же архив с корнем в папке `prefix` (с `/` на конце): файлы вне неё отбрасываются.
    /// Данные не копируются — меняется только таблица имён.
    public func rooted(at prefix: String) -> ZIPArchive {
        guard !prefix.isEmpty else { return self }
        var copy = self
        copy.entries = [:]
        copy.namesByLowercase = [:]
        for (name, entry) in entries where name.hasPrefix(prefix) {
            let inner = String(name.dropFirst(prefix.count))
            guard !inner.isEmpty else { continue }
            copy.entries[inner] = Entry(name: inner, method: entry.method, compressedSize: entry.compressedSize,
                                        uncompressedSize: entry.uncompressedSize, localHeaderOffset: entry.localHeaderOffset)
            copy.namesByLowercase[inner.lowercased()] = inner
        }
        return copy
    }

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
        return try data.withUnsafeBytes { bytes in
            let header = entry.localHeaderOffset
            guard header + 30 <= bytes.count, Self.readUInt32(bytes, header) == 0x0403_4b50 else {
                throw BookError.corrupted(String(localized: "битый локальный заголовок для \(name)"))
            }
            let nameLength = Int(Self.readUInt16(bytes, header + 26))
            let extraLength = Int(Self.readUInt16(bytes, header + 28))
            let start = header + 30 + nameLength + extraLength
            let end = start + entry.compressedSize
            guard end <= bytes.count else { throw BookError.corrupted(String(localized: "обрезанные данные \(name)")) }
            let payload = UnsafeRawBufferPointer(rebasing: bytes[start..<end])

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
    }

    /// Файл архива — прямо в файл на диске, кусками по мегабайту: звук озвучки EPUB
    /// (ADR-078) бывает в десятки мегабайт, держать его в памяти целиком незачем.
    /// Пишется во временный файл рядом и подменяет цель, когда готов: оборванное
    /// извлечение не оставит половины файла под настоящим именем.
    public func extract(_ name: String, to url: URL) throws {
        guard let entry = entry(named: name) else { throw BookError.resourceMissing(name) }
        let partial = url.appendingPathExtension("part")
        try? FileManager.default.removeItem(at: partial)
        guard FileManager.default.createFile(atPath: partial.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: partial.path])
        }
        let handle = try FileHandle(forWritingTo: partial)
        do {
            try data.withUnsafeBytes { bytes in
                let header = entry.localHeaderOffset
                guard header + 30 <= bytes.count, Self.readUInt32(bytes, header) == 0x0403_4b50 else {
                    throw BookError.corrupted(String(localized: "битый локальный заголовок для \(name)"))
                }
                let start = header + 30 + Int(Self.readUInt16(bytes, header + 26)) + Int(Self.readUInt16(bytes, header + 28))
                let end = start + entry.compressedSize
                guard end <= bytes.count else { throw BookError.corrupted(String(localized: "обрезанные данные \(name)")) }
                let payload = UnsafeRawBufferPointer(rebasing: bytes[start..<end])
                switch entry.method {
                case 0:
                    var offset = 0
                    while offset < payload.count {
                        let next = min(offset + Self.chunk, payload.count)
                        try handle.write(contentsOf: UnsafeRawBufferPointer(rebasing: payload[offset..<next]))
                        offset = next
                    }
                case 8:
                    try Self.inflate(payload, into: handle, name: name)
                default:
                    throw BookError.corrupted(String(localized: "метод сжатия \(entry.method) не поддерживается (\(name))"))
                }
            }
            try handle.close()
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
            try FileManager.default.moveItem(at: partial, to: url)
        } catch {
            try? handle.close()
            try? FileManager.default.removeItem(at: partial)
            throw error
        }
    }

    private static let chunk = 1 << 20

    /// Deflate потоком: `compression_stream` с тем же raw deflate, что и у
    /// `compression_decode_buffer`, — выход кусками в файл.
    private static func inflate(_ payload: UnsafeRawBufferPointer, into handle: FileHandle, name: String) throws {
        guard let source = payload.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
        let destination = UnsafeMutablePointer<UInt8>.allocate(capacity: chunk)
        defer { destination.deallocate() }
        var stream = compression_stream(dst_ptr: destination, dst_size: 0, src_ptr: source, src_size: 0, state: nil)
        guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
            throw BookError.corrupted(String(localized: "не удалось распаковать \(name)"))
        }
        defer { compression_stream_destroy(&stream) }
        stream.src_ptr = source
        stream.src_size = payload.count
        while true {
            stream.dst_ptr = destination
            stream.dst_size = chunk
            let status = compression_stream_process(&stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
            let produced = chunk - stream.dst_size
            if produced > 0 { try handle.write(contentsOf: UnsafeRawBufferPointer(start: destination, count: produced)) }
            switch status {
            case COMPRESSION_STATUS_END: return
            case COMPRESSION_STATUS_OK: if produced == 0, stream.src_size == 0 { return }
            default: throw BookError.corrupted(String(localized: "не удалось распаковать \(name)"))
            }
        }
    }

    static func inflate(_ payload: UnsafeRawBufferPointer, expectedSize: Int, name: String) throws -> Data {
        var output = Data(count: expectedSize)
        let written = output.withUnsafeMutableBytes { destination -> Int in
            guard let destinationBase = destination.bindMemory(to: UInt8.self).baseAddress,
                  let sourceBase = payload.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return 0 }
            return compression_decode_buffer(destinationBase, expectedSize, sourceBase, payload.count, nil, COMPRESSION_ZLIB)
        }
        guard written > 0 else { throw BookError.corrupted(String(localized: "не удалось распаковать \(name)")) }
        return output.prefix(written)
    }

    // MARK: - Чтение чисел

    private static func findEndOfCentralDirectory(in bytes: UnsafeRawBufferPointer) -> Int? {
        guard bytes.count >= 22 else { return nil }
        let lowerBound = max(0, bytes.count - 65_557)
        var index = bytes.count - 22
        while index >= lowerBound {
            if readUInt32(bytes, index) == 0x0605_4b50 { return index }
            index -= 1
        }
        return nil
    }

    private static func readUInt16(_ bytes: UnsafeRawBufferPointer, _ offset: Int) -> UInt16 {
        guard offset >= 0, offset + 2 <= bytes.count else { return 0 }
        return UInt16(bytes[offset]) | UInt16(bytes[offset + 1]) << 8
    }

    private static func readUInt32(_ bytes: UnsafeRawBufferPointer, _ offset: Int) -> UInt32 {
        guard offset >= 0, offset + 4 <= bytes.count else { return 0 }
        return UInt32(bytes[offset]) | UInt32(bytes[offset + 1]) << 8
            | UInt32(bytes[offset + 2]) << 16 | UInt32(bytes[offset + 3]) << 24
    }
}
