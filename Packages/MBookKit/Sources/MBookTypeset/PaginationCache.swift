import CoreGraphics
import CryptoKit
import Foundation

/// Кэш пагинации на диске (ARCHITECTURE §4.6). Страницы — диапазоны, их мало и они
/// маленькие: на роман в 5 000 страниц — около 80 КБ. Кэш расходный: потеря
/// значит только повторный расчёт, поэтому любая странность при чтении — промах.
///
///     Caches/pagination/<книга>/<сигнатура макета>/<глава>.pages
public struct PaginationCache: Sendable {
    public let root: URL
    /// Сколько разных макетов держать на книгу: кегль туда-обратно не пересчитывается.
    let layoutsPerBook = 4

    public init(root: URL? = nil) {
        self.root = root ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("pagination", isDirectory: true)
    }

    /// Ключ макета: книга + всё, что влияет на разбивку.
    public struct Key: Hashable, Sendable {
        public let book: String
        public let signature: String

        public init(book: String, signature: String) {
            self.book = book
            self.signature = signature
        }

        var directoryName: String {
            let digest = SHA256.hash(data: Data(signature.utf8))
            return digest.prefix(12).map { String(format: "%02x", $0) }.joined()
        }
    }

    // MARK: - Формат

    /// «MBPC», версия, длина строки главы, отпечаток вставок перевода, число
    /// страниц, затем страницы по 16 байт. Высота — Float64: страница с диска
    /// должна совпадать с посчитанной бит в бит. Длина строки и отпечаток —
    /// страховка: если глава собралась иначе (сменился парсер, не загрузилась
    /// картинка, пришёл или скрыт перевод — ADR-050), диапазоны недействительны,
    /// и запись отбрасывается.
    ///
    /// Версия 4 — со сносками внизу страницы (ADR-084): у страницы ещё 8 байт,
    /// место под сноски (Float64). Сами куски сносок не пишутся — они выводятся
    /// из места заново (`FootnoteFlow.restore`). Главы без сносок внизу пишутся
    /// версией 3, как раньше: кэш, посчитанный до сносок, остаётся годным.
    static let magic: UInt32 = 0x4D42_5043
    static let formatVersion: UInt16 = 3
    static let footnoteFormatVersion: UInt16 = 4
    static let headerSize = 18

    static func recordSize(_ version: UInt16) -> Int { version == footnoteFormatVersion ? 24 : 16 }

    static func encode(_ pages: [PageBox], chapterLength: Int, fingerprint: UInt32 = 0) -> Data {
        let version = pages.contains { $0.footnoteReserve != 0 } ? footnoteFormatVersion : formatVersion
        let record = recordSize(version)
        var data = Data(capacity: headerSize + pages.count * record)
        func append<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }
        append(magic)
        append(version)
        append(UInt32(chapterLength))
        append(fingerprint)
        append(UInt32(pages.count))
        for page in pages {
            append(UInt32(page.range.location))
            append(UInt32(page.range.length))
            append(Double(page.contentHeight).bitPattern)
            if version == footnoteFormatVersion { append(Double(page.footnoteReserve).bitPattern) }
        }
        return data
    }

    static func decode(_ data: Data, spineIndex: Int, chapterLength: Int, fingerprint: UInt32 = 0) -> [PageBox]? {
        let bytes = [UInt8](data)
        guard bytes.count >= headerSize else { return nil }
        func read32(_ offset: Int) -> UInt32 {
            UInt32(bytes[offset]) | UInt32(bytes[offset + 1]) << 8
                | UInt32(bytes[offset + 2]) << 16 | UInt32(bytes[offset + 3]) << 24
        }
        let version = UInt16(bytes[4]) | UInt16(bytes[5]) << 8
        guard read32(0) == magic,
              version == formatVersion || version == footnoteFormatVersion,
              Int(read32(6)) == chapterLength,
              read32(10) == fingerprint
        else { return nil }
        let count = Int(read32(14))
        let record = recordSize(version)
        guard count > 0, bytes.count == headerSize + count * record else { return nil }

        var pages: [PageBox] = []
        pages.reserveCapacity(count)
        var expected = 0
        for index in 0..<count {
            let base = headerSize + index * record
            let location = Int(read32(base))
            let length = Int(read32(base + 4))
            // Диапазоны обязаны идти встык и покрывать главу — иначе это мусор.
            guard location == expected, length > 0 else { return nil }
            expected = location + length
            func readDouble(_ offset: Int) -> CGFloat {
                CGFloat(Double(bitPattern: UInt64(read32(offset)) | UInt64(read32(offset + 4)) << 32))
            }
            pages.append(PageBox(
                spineIndex: spineIndex,
                range: NSRange(location: location, length: length),
                pageInChapter: index,
                contentHeight: readDouble(base + 8),
                footnoteReserve: record == 24 ? readDouble(base + 16) : 0
            ))
        }
        return expected == chapterLength ? pages : nil
    }

    // MARK: - Диск

    func directory(for key: Key) -> URL {
        root.appendingPathComponent(key.book, isDirectory: true)
            .appendingPathComponent(key.directoryName, isDirectory: true)
    }

    private func file(for key: Key, spineIndex: Int) -> URL {
        directory(for: key).appendingPathComponent("\(spineIndex).pages")
    }

    public func pages(for key: Key, spineIndex: Int, chapterLength: Int, fingerprint: UInt32 = 0) -> [PageBox]? {
        guard let data = try? Data(contentsOf: file(for: key, spineIndex: spineIndex)) else { return nil }
        return Self.decode(data, spineIndex: spineIndex, chapterLength: chapterLength, fingerprint: fingerprint)
    }

    public func store(_ pages: [PageBox], for key: Key, spineIndex: Int, chapterLength: Int, fingerprint: UInt32 = 0) {
        let directory = directory(for: key)
        let fresh = !FileManager.default.fileExists(atPath: directory.path)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? Self.encode(pages, chapterLength: chapterLength, fingerprint: fingerprint)
            .write(to: file(for: key, spineIndex: spineIndex), options: .atomic)
        if fresh { evictOldLayouts(book: key.book, keeping: directory) }
    }

    /// Число страниц главы без чтения самих страниц — для сквозной нумерации.
    public func pageCount(for key: Key, spineIndex: Int) -> Int? {
        guard let handle = try? FileHandle(forReadingFrom: file(for: key, spineIndex: spineIndex)) else { return nil }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: Self.headerSize), head.count == Self.headerSize else { return nil }
        let bytes = [UInt8](head)
        let magic = UInt32(bytes[0]) | UInt32(bytes[1]) << 8 | UInt32(bytes[2]) << 16 | UInt32(bytes[3]) << 24
        let version = UInt16(bytes[4]) | UInt16(bytes[5]) << 8
        guard magic == Self.magic, version == Self.formatVersion || version == Self.footnoteFormatVersion else { return nil }
        return Int(UInt32(bytes[14]) | UInt32(bytes[15]) << 8 | UInt32(bytes[16]) << 16 | UInt32(bytes[17]) << 24)
    }

    /// Старые макеты книги вытесняются по времени последней записи.
    private func evictOldLayouts(book: String, keeping current: URL) {
        let bookDirectory = root.appendingPathComponent(book, isDirectory: true)
        let keys: [URLResourceKey] = [.contentModificationDateKey]
        guard let layouts = try? FileManager.default.contentsOfDirectory(
            at: bookDirectory, includingPropertiesForKeys: keys
        ) else { return }
        let sorted = layouts
            .filter { $0.standardizedFileURL != current.standardizedFileURL }
            .sorted {
                let a = (try? $0.resourceValues(forKeys: Set(keys)).contentModificationDate) ?? .distantPast
                let b = (try? $1.resourceValues(forKeys: Set(keys)).contentModificationDate) ?? .distantPast
                return a > b
            }
        for stale in sorted.dropFirst(layoutsPerBook - 1) {
            try? FileManager.default.removeItem(at: stale)
        }
    }

    public func removeAll(book: String) {
        try? FileManager.default.removeItem(at: root.appendingPathComponent(book, isDirectory: true))
    }
}
