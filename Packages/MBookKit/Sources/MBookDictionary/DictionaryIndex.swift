import Darwin
import Foundation

/// Свой индекс словаря на диске: отсортированные ключи и где лежит статья.
///
/// Формат (числа — little-endian):
/// ```
/// "MBDX" · версия u32 · число записей N u32 · смещение строк u32
/// N записей по 24 байта: ключ (смещение u32, длина u16) · длина заголовка u16 ·
///   смещение статьи u64 · длина статьи u32 · резерв u32
/// строки: ключ (сложенный, UTF-8) и сразу за ним заголовок как в словаре
/// ```
/// Записи отсортированы по байтам ключа — поиск двоичный, файл отображается в
/// память, а не читается: у словаря на полмиллиона слов индекс в десятки мегабайт,
/// резидентными становятся только страницы, по которым прошёл поиск.
public struct DictionaryIndex: Sendable {
    public struct Entry: Sendable, Hashable {
        public var key: String
        public var headword: String
        public var offset: UInt64
        public var length: UInt32
    }

    static let magic: [UInt8] = Array("MBDX".utf8)
    static let version: UInt32 = 1
    static let recordSize = 24
    static let headerSize = 16

    private let data: Data
    public let count: Int
    private let stringsOffset: Int

    public init(url: URL) throws {
        let data = try Data(contentsOf: url, options: .alwaysMapped)
        try self.init(data: data)
    }

    init(data: Data) throws {
        guard data.count >= Self.headerSize, Array(data.prefix(4)) == Self.magic else {
            throw DictionaryError.unreadable(String(localized: "индекс повреждён"))
        }
        self.data = data
        count = Int(data.le32(8))
        stringsOffset = Int(data.le32(12))
        guard stringsOffset == Self.headerSize + count * Self.recordSize, stringsOffset <= data.count else {
            throw DictionaryError.unreadable(String(localized: "индекс повреждён"))
        }
    }

    // MARK: - Чтение

    private func record(_ index: Int) -> (keyOffset: Int, keyLength: Int, headLength: Int, offset: UInt64, length: UInt32) {
        let base = Self.headerSize + index * Self.recordSize
        return (Int(data.le32(base)), Int(data.le16(base + 4)), Int(data.le16(base + 6)), data.le64(base + 8), data.le32(base + 16))
    }

    /// Сравнить ключ записи с искомым без копирования: байты прямо из отображения.
    private func compareKey(_ index: Int, _ key: [UInt8]) -> Int {
        let r = record(index)
        let start = stringsOffset + r.keyOffset
        return data.withUnsafeBytes { raw in
            key.withUnsafeBufferPointer { other in
                Self.compare(UnsafeRawBufferPointer(rebasing: raw[start..<start + r.keyLength]), UnsafeRawBufferPointer(other))
            }
        }
    }

    private func keyStarts(_ index: Int, with key: [UInt8]) -> Bool {
        let r = record(index)
        guard r.keyLength >= key.count else { return false }
        let start = stringsOffset + r.keyOffset
        return data.withUnsafeBytes { raw in
            key.withUnsafeBufferPointer { other in
                memcmp(raw.baseAddress! + start, other.baseAddress!, key.count) == 0
            }
        }
    }

    public func entry(at index: Int) -> Entry {
        let r = record(index)
        let start = data.startIndex + stringsOffset + r.keyOffset
        let key = String(decoding: data[start..<start + r.keyLength], as: UTF8.self)
        let headStart = start + r.keyLength
        let head = String(decoding: data[headStart..<headStart + r.headLength], as: UTF8.self)
        return Entry(key: key, headword: head, offset: r.offset, length: r.length)
    }

    /// Первая запись, ключ которой не меньше `key`.
    func lowerBound(_ key: [UInt8]) -> Int {
        var low = 0
        var high = count
        while low < high {
            let mid = (low + high) / 2
            if compareKey(mid, key) < 0 { low = mid + 1 } else { high = mid }
        }
        return low
    }

    /// Все статьи с этим ключом (омонимы — несколько).
    public func find(_ word: String) -> [Entry] {
        let key = DictionaryKey.bytes(word)
        guard !key.isEmpty else { return [] }
        var result: [Entry] = []
        var index = lowerBound(key)
        while index < count, compareKey(index, key) == 0 {
            result.append(entry(at: index))
            index += 1
        }
        return result
    }

    /// Записи, ключ которых начинается с `prefix`, по порядку ключей.
    public func prefix(_ prefix: String, limit: Int = 50) -> [Entry] {
        let key = DictionaryKey.bytes(prefix)
        guard !key.isEmpty else { return [] }
        var result: [Entry] = []
        var index = lowerBound(key)
        while index < count, result.count < limit, keyStarts(index, with: key) {
            result.append(entry(at: index))
            index += 1
        }
        return result
    }

    /// Байтовое сравнение, как у `memcmp`, короткий префикс — меньше.
    static func compare(_ a: UnsafeRawBufferPointer, _ b: UnsafeRawBufferPointer) -> Int {
        let common = min(a.count, b.count)
        if common > 0, let x = a.baseAddress, let y = b.baseAddress {
            let result = memcmp(x, y, common)
            if result != 0 { return result < 0 ? -1 : 1 }
        }
        return a.count == b.count ? 0 : (a.count < b.count ? -1 : 1)
    }

    static func compare(_ a: [UInt8], _ b: [UInt8]) -> Int {
        a.withUnsafeBytes { x in b.withUnsafeBytes { y in compare(x, y) } }
    }

    // MARK: - Запись

    /// Запись для построения: заголовок как в словаре и где статья.
    public struct Item: Sendable {
        public var headword: String
        public var offset: UInt64
        public var length: UInt32
        /// По какому слову искать, если не по заголовку (синонимы StarDict, варианты DSL).
        public var lookupKey: String?

        public init(headword: String, offset: UInt64, length: UInt32, lookupKey: String? = nil) {
            self.headword = headword
            self.offset = offset
            self.length = length
            self.lookupKey = lookupKey
        }
    }

    /// Построить индекс: сортировка по ключу, повторы (тот же ключ на ту же статью) — одной записью.
    /// Возвращает число записей.
    @discardableResult
    public static func write(_ items: [Item], to url: URL) throws -> Int {
        struct Prepared {
            var key: [UInt8]
            var head: [UInt8]
            var offset: UInt64
            var length: UInt32
            var order: Int
        }
        var prepared: [Prepared] = []
        prepared.reserveCapacity(items.count)
        for (order, item) in items.enumerated() {
            var key = DictionaryKey.bytes(item.lookupKey ?? item.headword)
            guard !key.isEmpty else { continue }
            if key.count > Int(UInt16.max) { key = Array(key.prefix(1024)) }
            var head = Array(item.headword.utf8)
            if head.count > 1024 { head = Array(head.prefix(1024)) }
            prepared.append(Prepared(key: key, head: head, offset: item.offset, length: item.length, order: order))
        }
        prepared.sort { a, b in
            let c = compare(a.key, b.key)
            return c != 0 ? c < 0 : a.order < b.order
        }
        var unique: [Prepared] = []
        unique.reserveCapacity(prepared.count)
        for item in prepared {
            if let last = unique.last, last.key == item.key, last.offset == item.offset, last.length == item.length { continue }
            unique.append(item)
        }

        var records = [UInt8](repeating: 0, count: unique.count * recordSize)
        var strings: [UInt8] = []
        strings.reserveCapacity(unique.reduce(0) { $0 + $1.key.count + $1.head.count })
        records.withUnsafeMutableBytes { raw in
            for (number, item) in unique.enumerated() {
                let base = number * recordSize
                raw.storeBytes(of: UInt32(strings.count).littleEndian, toByteOffset: base, as: UInt32.self)
                raw.storeBytes(of: UInt16(item.key.count).littleEndian, toByteOffset: base + 4, as: UInt16.self)
                raw.storeBytes(of: UInt16(item.head.count).littleEndian, toByteOffset: base + 6, as: UInt16.self)
                raw.storeBytes(of: item.offset.littleEndian, toByteOffset: base + 8, as: UInt64.self)
                raw.storeBytes(of: item.length.littleEndian, toByteOffset: base + 16, as: UInt32.self)
                strings.append(contentsOf: item.key)
                strings.append(contentsOf: item.head)
            }
        }
        var file = Data(magic)
        file.appendLE32(version)
        file.appendLE32(UInt32(unique.count))
        file.appendLE32(UInt32(headerSize + records.count))
        file.append(contentsOf: records)
        file.append(contentsOf: strings)
        try file.write(to: url, options: .atomic)
        return unique.count
    }
}

extension Data {
    func le16(_ offset: Int) -> UInt16 {
        let i = startIndex + offset
        return UInt16(self[i]) | UInt16(self[i + 1]) << 8
    }

    func le32(_ offset: Int) -> UInt32 {
        let i = startIndex + offset
        return UInt32(self[i]) | UInt32(self[i + 1]) << 8 | UInt32(self[i + 2]) << 16 | UInt32(self[i + 3]) << 24
    }

    func le64(_ offset: Int) -> UInt64 {
        UInt64(le32(offset)) | UInt64(le32(offset + 4)) << 32
    }

    func be32(_ offset: Int) -> UInt32 {
        let i = startIndex + offset
        return UInt32(self[i]) << 24 | UInt32(self[i + 1]) << 16 | UInt32(self[i + 2]) << 8 | UInt32(self[i + 3])
    }

    func be64(_ offset: Int) -> UInt64 {
        UInt64(be32(offset)) << 32 | UInt64(be32(offset + 4))
    }

    mutating func appendLE16(_ value: UInt16) {
        append(UInt8(value & 0xFF))
        append(UInt8(value >> 8))
    }

    mutating func appendLE32(_ value: UInt32) {
        for shift in stride(from: 0, to: 32, by: 8) { append(UInt8(truncatingIfNeeded: value >> UInt32(shift))) }
    }

    mutating func appendLE64(_ value: UInt64) {
        appendLE32(UInt32(truncatingIfNeeded: value))
        appendLE32(UInt32(truncatingIfNeeded: value >> 32))
    }
}
