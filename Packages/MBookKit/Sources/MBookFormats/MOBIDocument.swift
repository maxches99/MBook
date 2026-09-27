import Foundation
import ImageIO
import MBookDomain
import MBookFormatEPUB

/// MOBI и AZW3 без DRM. Контейнер PalmDB: запись 0 — заголовки PalmDOC, MOBI и
/// EXTH (автор, аннотация, язык, обложка), дальше — текст сжатыми записями
/// (PalmDOC или HUFF/CDIC), за ним картинки.
///
/// Старый MOBI — один HTML Kindle, главы режутся по `<mbp:pagebreak/>`. KF8
/// (AZW3 и вторая половина «двойных» файлов) собирается из скелетов и
/// фрагментов по индексам SKEL и FRAG — см. `MOBIDocument+KF8.swift`; у
/// «двойных» файлов берём KF8 (разметка богаче, есть оглавление), а если она не
/// собирается — старую часть.
public enum MOBIDocument {
    static let nullIndex: UInt32 = 0xFFFF_FFFF

    public static func open(data: Data, name: String?) throws -> SimpleDocument {
        let book = try PalmDB(data)
        let header = book.record(0)
        guard header.count >= 0xF4 else { throw BookError.corrupted(String(localized: "короткий заголовок MOBI")) }
        if u16(header, 12) != 0 { throw BookError.drmProtected }
        let headerLength = Int(u32(header, 20))
        let exth = Self.exth(header, headerLength: headerLength)
        let images = Images(book: book, firstImage: Int(u32(header, 0x6C)))

        var chapters: [SimpleDocument.Chapter] = []
        var toc: [TOCEntry]?
        var chapterByPath: [String: Int] = [:]
        var sample = ""
        if let base = kf8Base(book, header: header, exth: exth), let kf8 = try? assembleKF8(book, base: base) {
            // Файл KF8 — глава; если он в книге один, режем его по заголовкам, как старый MOBI.
            var firstChapter: [Int] = []
            for part in kf8.parts {
                firstChapter.append(chapters.count)
                chapterByPath[part.path] = chapters.count
                let html = images.embed(part.html)
                if sample.count < 20000 { sample += html.prefix(20000) }
                chapters += HTMLChapters.chapters(html, path: part.path, splitHeadings: kf8.parts.count == 1 ? ["h1", "h2", "h3"] : [])
            }
            if !chapters.isEmpty {
                let last = chapters.count - 1
                chapterByPath = chapterByPath.mapValues { min($0, last) }
                toc = kf8.toc { min(firstChapter[$0], last) }
            }
        }
        if chapters.isEmpty {
            // Старый MOBI (или KF8, которая не собралась, — тогда текст как есть).
            chapterByPath = [:]
            toc = nil
            var html = decode(try text(book, base: 0), encoding: u32(header, 28))
            html = images.embed(html)
            // Ссылки на позиции Kindle внутри файла нам ничего не дают — текст оставляем.
            html = html.replacingOccurrences(of: #"filepos=["']?\d+["']?"#, with: "", options: .regularExpression)
            sample = String(html.prefix(20000))
            chapters = HTMLChapters.chapters(html, path: "index.html")
        }

        let fullName: String? = {
            let offset = Int(u32(header, 0x54)), length = Int(u32(header, 0x58))
            guard offset + length <= header.count, length > 0 else { return nil }
            return String(decoding: header[offset..<offset + length], as: UTF8.self)
        }()
        let title = exth[503]?.first ?? fullName ?? name.map { ($0 as NSString).deletingPathExtension } ?? String(localized: "Без названия")
        let cover = exth[201]?.first.flatMap { Int($0) }.flatMap { images.record($0 + 1) }
        return try SimpleDocument(
            metadata: BookMetadata(
                title: title,
                authors: exth[100] ?? [],
                language: exth[524]?.first ?? TextDocument.language(of: sample),
                annotation: exth[103]?.first.map { $0.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression) }
            ),
            chapters: chapters, resources: images.resources, coverData: cover,
            toc: toc, chapterByPath: chapterByPath
        )
    }

    /// Записи PalmDB по таблице смещений.
    struct PalmDB {
        let bytes: [UInt8]
        let offsets: [Int]
        var count: Int { offsets.count - 1 }

        init(_ data: Data) throws {
            let bytes = [UInt8](data)
            guard bytes.count > 78, String(decoding: bytes[60..<68], as: UTF8.self) == "BOOKMOBI" else {
                throw BookError.corrupted(String(localized: "это не MOBI"))
            }
            let count = Int(MOBIDocument.u16(bytes, 76))
            self.bytes = bytes
            offsets = (0..<count).map { Int(MOBIDocument.u32(bytes, 78 + $0 * 8)) } + [bytes.count]
        }

        func record(_ index: Int) -> [UInt8] {
            guard index >= 0, index + 1 < offsets.count, offsets[index] <= offsets[index + 1], offsets[index + 1] <= bytes.count else { return [] }
            return Array(bytes[offsets[index]..<offsets[index + 1]])
        }
    }

    /// Картинки: `recindex="00005"` (MOBI) и `kindle:embed:0005` (KF8, base32) —
    /// номера от первой картинки. У «двойных» файлов картинки общие и лежат в
    /// старой части, поэтому счёт всегда от первой картинки записи 0.
    final class Images {
        let book: PalmDB
        let firstImage: Int
        private(set) var resources: [String: Data] = [:]

        init(book: PalmDB, firstImage: Int) {
            self.book = book
            self.firstImage = firstImage
        }

        func record(_ number: Int) -> Data? {
            let index = firstImage + number - 1
            guard firstImage > 0, number > 0, index < book.count else { return nil }
            return Data(book.record(index))
        }

        func key(_ number: Int) -> String? {
            let key = "rec/\(number)"
            if resources[key] == nil { resources[key] = record(number) }
            return resources[key] == nil ? nil : key
        }

        func embed(_ html: String) -> String {
            let html = MOBIDocument.replace(html, #"recindex=["']?0*(\d+)["']?"#) { groups in
                self.key(Int(groups[1]) ?? 0).map { "src=\"\($0)\"" } ?? ""
            }
            return MOBIDocument.replace(html, #"kindle:embed:([0-9A-Va-v]+)(\?[^"']*)?"#) { groups in
                self.key(Int(groups[1], radix: 32) ?? 0) ?? ""
            }
        }
    }

    /// Запись заголовка KF8: весь файл (версия 8) или вторая часть «двойного» —
    /// на неё указывает EXTH 121.
    static func kf8Base(_ book: PalmDB, header: [UInt8], exth: [UInt32: [String]]) -> Int? {
        if u32(header, 0x24) == 8 { return 0 }
        guard let base = exth[121]?.first.flatMap({ Int($0) }), base > 0, base < book.count else { return nil }
        let kf8 = book.record(base)
        guard kf8.count >= 0x28, String(decoding: kf8[16..<20], as: UTF8.self) == "MOBI", u32(kf8, 0x24) == 8 else { return nil }
        return base
    }

    /// Текст части книги, заголовок которой в записи `base`: записи подряд за
    /// ним, без хвостовых байтов, распакованные.
    static func text(_ book: PalmDB, base: Int) throws -> [UInt8] {
        let header = book.record(base)
        let compression = u16(header, 0)
        let textLength = Int(u32(header, 4))
        let textRecords = Int(u16(header, 8))
        let headerLength = Int(u32(header, 20))
        let extraFlags = 16 + headerLength >= 0xF4 ? u16(header, 0xF2) : 0
        var huff: HuffCDIC?
        switch compression {
        case 1, 2: break
        case 17480:
            let first = base + Int(u32(header, 0x70)), count = Int(u32(header, 0x74))
            guard count > 1, first > base, first + count <= book.count,
                  let reader = HuffCDIC(huff: book.record(first), cdics: (first + 1..<first + count).map(book.record)) else {
                throw BookError.corrupted(String(localized: "повреждён словарь HUFF/CDIC"))
            }
            huff = reader
        default:
            throw BookError.unsupportedFormat(String(localized: "неизвестное сжатие MOBI"))
        }
        var text: [UInt8] = []
        for index in base + 1...base + max(textRecords, 1) where index < book.count {
            var chunk = book.record(index)
            chunk.removeLast(min(trailingSize(chunk, flags: extraFlags), chunk.count))
            if let huff { text += huff.unpack(chunk) } else { text += compression == 2 ? palmDOC(chunk) : chunk }
        }
        if textLength > 0, text.count > textLength { text.removeLast(text.count - textLength) }
        return text
    }

    static func decode(_ text: [UInt8], encoding: UInt32) -> String {
        encoding == 65001 ? String(decoding: text, as: UTF8.self)
            : (String(data: Data(text), encoding: .windowsCP1252) ?? String(decoding: text, as: UTF8.self))
    }

    // MARK: - Кусочки формата

    static func u16(_ bytes: [UInt8], _ offset: Int) -> UInt16 {
        guard offset + 1 < bytes.count else { return 0 }
        return UInt16(bytes[offset]) << 8 | UInt16(bytes[offset + 1])
    }

    static func u32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        guard offset + 3 < bytes.count else { return 0 }
        return (0..<4).reduce(0) { $0 << 8 | UInt32(bytes[offset + $1]) }
    }

    /// EXTH: тип → значения (авторов бывает несколько). Обложка (201) — число.
    static func exth(_ header: [UInt8], headerLength: Int) -> [UInt32: [String]] {
        guard u32(header, 0x80) & 0x40 != 0 else { return [:] }
        let start = 16 + headerLength
        guard start + 12 <= header.count, String(decoding: header[start..<start + 4], as: UTF8.self) == "EXTH" else { return [:] }
        var result: [UInt32: [String]] = [:]
        var offset = start + 12
        for _ in 0..<Int(u32(header, start + 8)) {
            let type = u32(header, offset)
            let length = Int(u32(header, offset + 4))
            guard length >= 8, offset + length <= header.count else { break }
            let value = Array(header[offset + 8..<offset + length])
            let text = [201, 121].contains(type) && value.count == 4
                ? String(u32(value, 0)) : String(decoding: value, as: UTF8.self)
            result[type, default: []].append(text)
            offset += length
        }
        return result
    }

    /// Хвост записи текста (индексы, многобайтные символы) — не текст.
    static func trailingSize(_ record: [UInt8], flags: UInt16) -> Int {
        var size = 0
        for bit in 1..<16 where flags & (1 << bit) != 0 {
            let end = record.count - size
            guard end > 0 else { break }
            var value = 0
            for byte in record[max(0, end - 4)..<end] {
                if byte & 0x80 != 0 { value = 0 }
                value = value << 7 | Int(byte & 0x7F)
            }
            size += value
        }
        if flags & 1 != 0, record.count - size - 1 >= 0 {
            size += Int(record[record.count - size - 1] & 0x3) + 1
        }
        return size
    }

    /// PalmDOC: LZ77 с байтами-литералами, повторами и «пробел + буква».
    static func palmDOC(_ input: [UInt8]) -> [UInt8] {
        var output: [UInt8] = []
        output.reserveCapacity(input.count * 2)
        var index = 0
        while index < input.count {
            let byte = input[index]
            index += 1
            switch byte {
            case 0x01...0x08:
                let end = min(index + Int(byte), input.count)
                output += input[index..<end]
                index = end
            case 0x80...0xBF:
                guard index < input.count else { break }
                let pair = (Int(byte) << 8 | Int(input[index])) & 0x3FFF
                index += 1
                let distance = pair >> 3
                let length = (pair & 7) + 3
                guard distance > 0, distance <= output.count else { continue }
                for _ in 0..<length { output.append(output[output.count - distance]) }
            case 0xC0...0xFF:
                output.append(0x20)
                output.append(byte ^ 0x80)
            default:
                output.append(byte)
            }
        }
        return output
    }

    static func replace(_ text: String, _ pattern: String, _ transform: ([String]) -> String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return text }
        let source = text as NSString
        var result = ""
        var last = 0
        for match in regex.matches(in: text, range: NSRange(location: 0, length: source.length)) {
            result += source.substring(with: NSRange(location: last, length: match.range.location - last))
            let groups = (0..<match.numberOfRanges).map { match.range(at: $0).location == NSNotFound ? "" : source.substring(with: match.range(at: $0)) }
            result += transform(groups)
            last = match.range.location + match.range.length
        }
        return result + source.substring(from: last)
    }
}

extension MOBIDocument {
    /// Сжатие HUFF/CDIC (compression = 17480): канонический код Хаффмана поверх
    /// словаря фраз. Запись HUFF — таблицы кодов: dict1 по первому байту кода
    /// (длина, «конечный ли», максимальный код) и dict2 — минимальный и
    /// максимальный код для каждой длины 1…32, когда первого байта мало. Записи
    /// CDIC — сами фразы; фраза без флага «уже распакована» сжата тем же кодом,
    /// её распаковываем при первом использовании и запоминаем.
    final class HuffCDIC {
        private var dict1: [(length: Int, terminal: Bool, maxCode: UInt64)] = []
        private var minCodes = [UInt64](repeating: 0, count: 33)
        private var maxCodes = [UInt64](repeating: 0, count: 33)
        private var phrases: [(bytes: [UInt8], unpacked: Bool)] = []

        init?(huff: [UInt8], cdics: [[UInt8]]) {
            guard huff.count >= 24, huff.starts(with: Array("HUFF".utf8) + [0, 0, 0, 0x18]) else { return nil }
            let dict1Offset = Int(u32(huff, 8)), dict2Offset = Int(u32(huff, 12))
            guard dict1Offset + 256 * 4 <= huff.count, dict2Offset + 64 * 4 <= huff.count else { return nil }
            for byte in 0..<256 {
                let value = u32(huff, dict1Offset + byte * 4)
                let length = Int(value & 0x1F)
                guard length > 0 else { return nil }
                let maxCode = ((UInt64(value >> 8) + 1) << UInt64(32 - length)) &- 1
                dict1.append((length, value & 0x80 != 0, maxCode))
            }
            maxCodes[0] = 0xFFFF_FFFF
            for length in 1...32 {
                let pair = dict2Offset + (length - 1) * 8
                minCodes[length] = UInt64(u32(huff, pair)) << UInt64(32 - length)
                maxCodes[length] = ((UInt64(u32(huff, pair + 4)) + 1) << UInt64(32 - length)) &- 1
            }
            for cdic in cdics {
                guard cdic.count >= 16, cdic.starts(with: Array("CDIC".utf8) + [0, 0, 0, 0x10]) else { return nil }
                let total = Int(u32(cdic, 8)), bits = Int(u32(cdic, 12))
                guard bits <= 16 else { return nil }
                for entry in 0..<max(0, min(1 << bits, total - phrases.count)) {
                    let offset = 16 + Int(u16(cdic, 16 + entry * 2))
                    let info = Int(u16(cdic, offset))
                    let end = min(offset + 2 + (info & 0x7FFF), cdic.count)
                    phrases.append((offset + 2 <= end ? Array(cdic[offset + 2..<end]) : [], info & 0x8000 != 0))
                }
            }
        }

        func unpack(_ data: [UInt8]) -> [UInt8] {
            var output: [UInt8] = []
            var bitsLeft = data.count * 8
            var position = 0
            var window = Self.u64(data, 0)
            var shift = 32
            while true {
                if shift <= 0 {
                    position += 4
                    window = Self.u64(data, position)
                    shift += 32
                }
                let code = (window >> UInt64(shift)) & 0xFFFF_FFFF
                var (length, terminal, maxCode) = dict1[Int(code >> 24)]
                if !terminal {
                    while length < 32, code < minCodes[length] { length += 1 }
                    maxCode = maxCodes[length]
                }
                shift -= length
                bitsLeft -= length
                guard bitsLeft >= 0, maxCode >= code else { break }
                let index = Int((maxCode - code) >> UInt64(32 - length))
                guard index < phrases.count else { break }
                if !phrases[index].unpacked {
                    // Пока фраза распаковывается, она пустая: зацикленный словарь не уронит нас.
                    let packed = phrases[index].bytes
                    phrases[index] = ([], true)
                    phrases[index] = (unpack(packed), true)
                }
                output += phrases[index].bytes
            }
            return output
        }

        /// 8 байт big-endian; за концом данных — нули.
        static func u64(_ bytes: [UInt8], _ offset: Int) -> UInt64 {
            (0..<8).reduce(0) { $0 << 8 | UInt64(offset + $1 < bytes.count ? bytes[offset + $1] : 0) }
        }
    }
}

/// Комиксы в CBZ: ZIP с картинками — по картинке на страницу, по порядку имён.
public enum CBZDocument {
    static let imageExtensions: Set<String> = ["jpg", "jpeg", "png", "gif", "webp", "heic", "bmp"]

    public static func isComic(_ archive: ZIPArchive) -> Bool {
        let names = Array(archive.entries.keys).filter { !$0.hasPrefix("__MACOSX") }
        let images = names.filter { imageExtensions.contains(($0 as NSString).pathExtension.lowercased()) }
        return !images.isEmpty && images.count * 2 >= names.filter { !$0.hasSuffix("/") }.count
    }

    public static func open(data: Data, name: String?) throws -> SimpleDocument {
        let archive = try ZIPArchive(data: data)
        let pages = Array(archive.entries.keys)
            .filter { !$0.hasPrefix("__MACOSX") && imageExtensions.contains(($0 as NSString).pathExtension.lowercased()) }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        guard !pages.isEmpty else { throw BookError.corrupted(String(localized: "в архиве нет картинок")) }
        var resources: [String: Data] = [:]
        var chapters: [SimpleDocument.Chapter] = []
        for page in pages {
            let data = try archive.data(for: page)
            resources[page] = data
            chapters.append(.init(title: nil, node: SimpleDocument.section([
                .image(ResourceRef(page), alt: nil, intrinsicSize: Self.size(of: data)),
            ])))
        }
        let title = name.map { ($0 as NSString).deletingPathExtension } ?? String(localized: "Комикс")
        return try SimpleDocument(metadata: BookMetadata(title: title), chapters: chapters, resources: resources, coverData: resources[pages[0]])
    }

    static func size(of data: Data) -> CGSize? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? CGFloat,
              let height = properties[kCGImagePropertyPixelHeight] as? CGFloat else { return nil }
        return CGSize(width: width, height: height)
    }
}
