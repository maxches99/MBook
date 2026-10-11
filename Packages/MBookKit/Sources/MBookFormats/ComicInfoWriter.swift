import Foundation
import MBookFormatEPUB

/// Запись сведений обратно в `ComicInfo.xml` (ADR-092). Правка — по элементам
/// в тексте файла, а не пересборкой из разобранного: всё, чего мы не знаем
/// (`Pages` с атрибутами, `StoryArc`, `ScanInformation`, свои поля программ),
/// остаётся байт в байт. Новый элемент встаёт на своё место по порядку схемы
/// ComicInfo 2.0 — строгие проверяльщики (схема — `xs:sequence`) не ругаются.
public enum ComicInfoWriter {
    /// Порядок элементов в схеме ComicInfo 2.0.
    static let schemaOrder = [
        "Title", "Series", "Number", "Count", "Volume", "AlternateSeries", "AlternateNumber", "AlternateCount",
        "Summary", "Notes", "Year", "Month", "Day", "Writer", "Penciller", "Inker", "Colorist", "Letterer",
        "CoverArtist", "Editor", "Translator", "Publisher", "Imprint", "Genre", "Tags", "Web", "PageCount",
        "LanguageISO", "Format", "BlackAndWhite", "Manga", "Characters", "Teams", "Locations", "ScanInformation",
        "StoryArc", "StoryArcNumber", "SeriesGroup", "AgeRating", "Pages", "CommunityRating",
        "MainCharacterOrTeam", "Review", "GTIN",
    ]

    static let skeleton = """
    <?xml version="1.0" encoding="utf-8"?>
    <ComicInfo xmlns:xsd="http://www.w3.org/2001/XMLSchema" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">
    </ComicInfo>

    """

    /// Старый текст ComicInfo.xml (или nil — файла не было) с новыми значениями.
    /// Пустое значение — элемент не трогаем: стирать то, чего источник не знает, незачем.
    public static func merge(_ existing: String?, values: [(element: String, value: String?)]) -> String {
        var xml = existing.flatMap { $0.range(of: "</ComicInfo>", options: .caseInsensitive) == nil ? nil : $0 } ?? skeleton
        for (element, value) in values {
            guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { continue }
            let replacement = "<\(element)>\(escape(value))</\(element)>"
            let pattern = "<\(element)(?:\\s[^>]*)?(?:/>|>[\\s\\S]*?</\(element)\\s*>)"
            if let range = xml.range(of: pattern, options: [.regularExpression, .caseInsensitive]) {
                xml.replaceSubrange(range, with: replacement)
                continue
            }
            xml.insert(contentsOf: "  \(replacement)\n", at: insertionPoint(for: element, in: xml))
        }
        return xml
    }

    /// Перед первым уже записанным элементом, который по схеме идёт позже; нет
    /// такого — перед `</ComicInfo>`. Вставка — с начала строки, чтобы отступы не поехали.
    static func insertionPoint(for element: String, in xml: String) -> String.Index {
        let later = schemaOrder.drop { $0.caseInsensitiveCompare(element) != .orderedSame }.dropFirst()
        let candidates = later.compactMap { name in
            xml.range(of: "<\(name)(?:\\s|>|/)", options: [.regularExpression, .caseInsensitive])?.lowerBound
        }
        let closing = xml.range(of: "</ComicInfo>", options: [.caseInsensitive, .backwards])!.lowerBound
        let target = candidates.min() ?? closing
        var start = target
        while start > xml.startIndex {
            let previous = xml.index(before: start)
            guard xml[previous] == " " || xml[previous] == "\t" else { break }
            start = previous
        }
        if start > xml.startIndex, xml[xml.index(before: start)] != "\n" {
            // Всё в одну строку: вставляем прямо перед элементом.
            return target
        }
        return start
    }

    static func escape(_ text: String) -> String {
        var result = ""
        for character in text {
            switch character {
            case "&": result += "&amp;"
            case "<": result += "&lt;"
            case ">": result += "&gt;"
            default: result.append(character)
            }
        }
        return result
    }
}

/// Замена `ComicInfo.xml` внутри CBZ без перепаковки страниц: локальные записи
/// архива копируются как есть, сжатыми, кусками — в памяти не бывает ни страниц,
/// ни архива целиком (ADR-068). Новый ComicInfo.xml ложится в конец без сжатия,
/// центральный каталог пишется заново. Готовый файл проверяется (те же страницы,
/// ComicInfo читается) и только потом подменяет старый.
public enum CBZRewriter {
    public enum Failure: LocalizedError, Equatable {
        case notZip
        case zip64
        case verification

        public var errorDescription: String? {
            switch self {
            case .notZip: String(localized: "Файл не похож на CBZ — ComicInfo.xml не записан.")
            case .zip64: String(localized: "Архив больше 4 ГБ (ZIP64) — ComicInfo.xml в такой не пишем.")
            case .verification: String(localized: "После записи архив не прошёл проверку — файл оставлен как был.")
            }
        }
    }

    struct CentralEntry {
        var record: Data
        var name: String
        var localOffset: Int
    }

    /// Записать `xml` в архив по адресу `url` вместо прежнего ComicInfo.xml. Возвращает новый размер файла.
    @discardableResult
    public static func replaceComicInfo(at url: URL, xml: Data) throws -> Int {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        guard ArchiveKind.detect(data) == .zip else { throw Failure.notZip }
        let (entries, centralStart) = try readCentralDirectory(data)
        let pagesBefore = try ZIPArchive(data: data).fileNames.filter(ComicDocument.isImage).sorted()

        let temporary = url.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).cbz.part")
        guard FileManager.default.createFile(atPath: temporary.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: temporary.path])
        }
        do {
            let handle = try FileHandle(forWritingTo: temporary)
            defer { try? handle.close() }
            var written = 0
            func write(_ chunk: Data) throws {
                try handle.write(contentsOf: chunk)
                written += chunk.count
            }
            // Записи по порядку в файле: запись тянется до следующей (с дескриптором данных,
            // если он есть), последняя — до центрального каталога.
            let ordered = entries.sorted { $0.localOffset < $1.localOffset }
            if let first = ordered.first?.localOffset, first > 0 { try copy(data, 0..<first, into: write) }
            var central = Data()
            var count = 0
            for (index, entry) in ordered.enumerated() {
                let end = index + 1 < ordered.count ? ordered[index + 1].localOffset : centralStart
                guard !ComicDocument.isComicInfo(entry.name) else { continue }
                let offset = written
                try copy(data, entry.localOffset..<end, into: write)
                var record = entry.record
                record.replaceLE32(at: 42, with: UInt32(offset))
                central.append(record)
                count += 1
            }
            // Новый ComicInfo.xml — без сжатия, как пишет ZIPWriter.
            let offset = written
            let name = Data("ComicInfo.xml".utf8)
            let crc = CRC32.checksum(xml)
            var local = Data()
            local.appendLE32(0x0403_4B50)
            local.appendLE16(20)
            local.appendLE16(0x0800)
            local.appendLE16(0)
            local.appendLE16(0)
            local.appendLE16(0x21)
            local.appendLE32(crc)
            local.appendLE32(UInt32(xml.count))
            local.appendLE32(UInt32(xml.count))
            local.appendLE16(UInt16(name.count))
            local.appendLE16(0)
            local.append(name)
            try write(local)
            try write(xml)
            var record = Data()
            record.appendLE32(0x0201_4B50)
            record.appendLE16(20)
            record.appendLE16(20)
            record.appendLE16(0x0800)
            record.appendLE16(0)
            record.appendLE16(0)
            record.appendLE16(0x21)
            record.appendLE32(crc)
            record.appendLE32(UInt32(xml.count))
            record.appendLE32(UInt32(xml.count))
            record.appendLE16(UInt16(name.count))
            record.appendLE16(0)
            record.appendLE16(0)
            record.appendLE16(0)
            record.appendLE16(0)
            record.appendLE32(0)
            record.appendLE32(UInt32(offset))
            record.append(name)
            central.append(record)
            count += 1

            let directoryStart = written
            guard directoryStart + central.count < Int(UInt32.max), count < Int(UInt16.max) else { throw Failure.zip64 }
            try write(central)
            var end = Data()
            end.appendLE32(0x0605_4B50)
            end.appendLE16(0)
            end.appendLE16(0)
            end.appendLE16(UInt16(count))
            end.appendLE16(UInt16(count))
            end.appendLE32(UInt32(central.count))
            end.appendLE32(UInt32(directoryStart))
            end.appendLE16(0)
            try write(end)
            try handle.synchronize()
            try handle.close()

            // Проверка: те же страницы, ComicInfo.xml на месте и читается.
            let result = try Data(contentsOf: temporary, options: .mappedIfSafe)
            let archive = try ZIPArchive(data: result)
            let pagesAfter = archive.fileNames.filter(ComicDocument.isImage).sorted()
            guard pagesAfter == pagesBefore, (try? archive.data(for: "ComicInfo.xml")) == xml else { throw Failure.verification }
            let size = result.count
            _ = try FileManager.default.replaceItemAt(url, withItemAt: temporary)
            return size
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
    }

    private static func copy(_ data: Data, _ range: Range<Int>, into write: (Data) throws -> Void) throws {
        let chunk = 1 << 20
        var start = range.lowerBound
        while start < range.upperBound {
            let end = min(start + chunk, range.upperBound)
            try write(data.subdata(in: start..<end))
            start = end
        }
    }

    static func readCentralDirectory(_ data: Data) throws -> ([CentralEntry], Int) {
        try data.withUnsafeBytes { bytes -> ([CentralEntry], Int) in
            func u16(_ offset: Int) -> Int { Int(bytes.loadUnaligned(fromByteOffset: offset, as: UInt16.self).littleEndian) }
            func u32(_ offset: Int) -> Int { Int(bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self).littleEndian) }
            guard bytes.count >= 22 else { throw Failure.notZip }
            var eocd = -1
            var position = bytes.count - 22
            let lowest = max(0, bytes.count - 22 - 65_535)
            while position >= lowest {
                if u32(position) == 0x0605_4B50 { eocd = position; break }
                position -= 1
            }
            guard eocd >= 0 else { throw Failure.notZip }
            let count = u16(eocd + 10)
            let size = u32(eocd + 12)
            let start = u32(eocd + 16)
            if count == 0xFFFF || size == 0xFFFF_FFFF || start == 0xFFFF_FFFF { throw Failure.zip64 }
            if eocd >= 20, u32(eocd - 20) == 0x0706_4B50 { throw Failure.zip64 }
            guard start + size <= bytes.count else { throw Failure.notZip }
            var entries: [CentralEntry] = []
            var offset = start
            for _ in 0..<count {
                guard offset + 46 <= bytes.count, u32(offset) == 0x0201_4B50 else { throw Failure.notZip }
                let compressed = u32(offset + 20)
                let uncompressed = u32(offset + 24)
                let nameLength = u16(offset + 28)
                let extraLength = u16(offset + 30)
                let commentLength = u16(offset + 32)
                let local = u32(offset + 42)
                if compressed == 0xFFFF_FFFF || uncompressed == 0xFFFF_FFFF || local == 0xFFFF_FFFF { throw Failure.zip64 }
                let length = 46 + nameLength + extraLength + commentLength
                guard offset + length <= bytes.count, local < start else { throw Failure.notZip }
                let name = String(decoding: UnsafeRawBufferPointer(rebasing: bytes[(offset + 46)..<(offset + 46 + nameLength)]), as: UTF8.self)
                entries.append(CentralEntry(record: Data(bytes[offset..<(offset + length)]), name: name, localOffset: local))
                offset += length
            }
            return (entries, start)
        }
    }
}

extension Data {
    fileprivate mutating func appendLE16(_ value: UInt16) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }

    fileprivate mutating func appendLE32(_ value: UInt32) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }

    fileprivate mutating func replaceLE32(at offset: Int, with value: UInt32) {
        Swift.withUnsafeBytes(of: value.littleEndian) { replaceSubrange((startIndex + offset)..<(startIndex + offset + 4), with: $0) }
    }
}
