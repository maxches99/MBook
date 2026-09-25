import Foundation
import ImageIO
import MBookDomain
import MBookFormatEPUB

/// MOBI и AZW3 без DRM. Контейнер PalmDB: запись 0 — заголовки PalmDOC, MOBI и
/// EXTH (автор, аннотация, язык, обложка), дальше — текст сжатыми записями,
/// за ним картинки. Текст — HTML Kindle: главы режутся по `<mbp:pagebreak/>`.
/// В «двойных» файлах (MOBI + KF8) берём старую часть: она читается целиком;
/// файлы только с KF8 читаются как есть — порядок кусков у них обычно верный.
public enum MOBIDocument {
    public static func open(data: Data, name: String?) throws -> SimpleDocument {
        let bytes = [UInt8](data)
        guard bytes.count > 78, String(decoding: bytes[60..<68], as: UTF8.self) == "BOOKMOBI" else {
            throw BookError.corrupted(String(localized: "это не MOBI"))
        }
        let count = Int(u16(bytes, 76))
        let offsets = (0..<count).map { Int(u32(bytes, 78 + $0 * 8)) } + [bytes.count]
        func record(_ index: Int) -> ArraySlice<UInt8> {
            guard index + 1 < offsets.count, offsets[index] <= offsets[index + 1], offsets[index + 1] <= bytes.count else { return [] }
            return bytes[offsets[index]..<offsets[index + 1]]
        }
        let header = Array(record(0))
        guard header.count >= 0xF4 else { throw BookError.corrupted(String(localized: "короткий заголовок MOBI")) }
        let compression = u16(header, 0)
        let textLength = Int(u32(header, 4))
        let textRecords = Int(u16(header, 8))
        if u16(header, 12) != 0 { throw BookError.drmProtected }
        if compression == 17480 {
            throw BookError.unsupportedFormat(String(localized: "MOBI со сжатием HUFF/CDIC — сконвертируйте его в EPUB в Calibre"))
        }
        let headerLength = Int(u32(header, 20))
        let encoding = u32(header, 28)
        let firstImage = Int(u32(header, 0x6C))
        let extraFlags = 16 + headerLength >= 0xF4 ? u16(header, 0xF2) : 0

        var text: [UInt8] = []
        for index in 1...max(textRecords, 1) where index < count {
            var chunk = Array(record(index))
            chunk.removeLast(min(trailingSize(chunk, flags: extraFlags), chunk.count))
            text += compression == 2 ? palmDOC(chunk) : chunk
        }
        if textLength > 0, text.count > textLength { text.removeLast(text.count - textLength) }
        var html = encoding == 65001 ? String(decoding: text, as: UTF8.self)
            : (String(data: Data(text), encoding: .windowsCP1252) ?? String(decoding: text, as: UTF8.self))

        // Картинки: `recindex="00005"` (MOBI) и `kindle:embed:0005` (KF8, base32) —
        // номера от первой картинки.
        var resources: [String: Data] = [:]
        func image(_ number: Int) -> String? {
            let index = firstImage + number - 1
            guard firstImage > 0, index < count else { return nil }
            let key = "rec/\(number)"
            if resources[key] == nil { resources[key] = Data(record(index)) }
            return key
        }
        html = replace(html, #"recindex=["']?0*(\d+)["']?"#) { groups in
            image(Int(groups[1]) ?? 0).map { "src=\"\($0)\"" } ?? ""
        }
        html = replace(html, #"kindle:embed:([0-9A-Va-v]+)(\?[^"']*)?"#) { groups in
            image(Int(groups[1], radix: 32) ?? 0) ?? ""
        }
        // Ссылки на позиции Kindle внутри файла нам ничего не дают — текст оставляем.
        html = html.replacingOccurrences(of: #"filepos=["']?\d+["']?"#, with: "", options: .regularExpression)

        let exth = Self.exth(header, headerLength: headerLength)
        let fullName: String? = {
            let offset = Int(u32(header, 0x54)), length = Int(u32(header, 0x58))
            guard offset + length <= header.count, length > 0 else { return nil }
            return String(decoding: header[offset..<offset + length], as: UTF8.self)
        }()
        let title = exth[503]?.first ?? fullName ?? name.map { ($0 as NSString).deletingPathExtension } ?? String(localized: "Без названия")
        let cover = exth[201]?.first.flatMap { Int($0) }.flatMap { offset -> Data? in
            let index = firstImage + offset
            return index < count ? Data(record(index)) : nil
        }
        let chapters = HTMLChapters.chapters(html, path: "index.html")
        return try SimpleDocument(
            metadata: BookMetadata(
                title: title,
                authors: exth[100] ?? [],
                language: exth[524]?.first ?? TextDocument.language(of: String(html.prefix(20000))),
                annotation: exth[103]?.first.map { $0.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression) }
            ),
            chapters: chapters, resources: resources, coverData: cover
        )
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
