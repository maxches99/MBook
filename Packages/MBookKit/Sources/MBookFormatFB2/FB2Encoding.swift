import Foundation

/// Кодировки FB2 — известная беда: windows-1251 без BOM, соврамшая декларация,
/// utf-8 с битым хвостом. Порядок: BOM → декларация → эвристика (FORMATS §2.1).
public enum FB2Encoding {
    /// windows-1251 в Foundation нет константой — берём через CFStringEncodings.
    static let windows1251 = String.Encoding(
        rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.windowsCyrillic.rawValue))
    )
    static let koi8r = String.Encoding(
        rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.KOI8_R.rawValue))
    )

    public static func decode(_ data: Data) -> String {
        if let viaBOM = decodeUsingBOM(data) { return viaBOM }

        // Декларация лежит в первых байтах и всегда ASCII-совместима.
        let head = String(decoding: data.prefix(256), as: UTF8.self)
        if let declared = declaredEncoding(in: head),
           let text = String(data: data, encoding: declared), !text.isEmpty {
            return text
        }
        if let utf8 = String(data: data, encoding: .utf8) { return utf8 }
        if let cp1251 = String(data: data, encoding: windows1251) { return cp1251 }
        return String(decoding: data, as: UTF8.self)
    }

    private static func decodeUsingBOM(_ data: Data) -> String? {
        let bytes = [UInt8](data.prefix(3))
        if bytes.count >= 3, bytes[0] == 0xEF, bytes[1] == 0xBB, bytes[2] == 0xBF {
            return String(data: data.dropFirst(3), encoding: .utf8)
        }
        if bytes.count >= 2, bytes[0] == 0xFF, bytes[1] == 0xFE {
            return String(data: data, encoding: .utf16LittleEndian)
        }
        if bytes.count >= 2, bytes[0] == 0xFE, bytes[1] == 0xFF {
            return String(data: data, encoding: .utf16BigEndian)
        }
        return nil
    }

    static func declaredEncoding(in head: String) -> String.Encoding? {
        guard let range = head.range(of: "encoding", options: .caseInsensitive) else { return nil }
        let tail = head[range.upperBound...]
        guard let quote = tail.first(where: { $0 == "\"" || $0 == "'" }),
              let start = tail.firstIndex(of: quote),
              let end = tail[tail.index(after: start)...].firstIndex(of: quote)
        else { return nil }
        let name = tail[tail.index(after: start)..<end].lowercased()
        switch name {
        case "utf-8", "utf8": return .utf8
        case "windows-1251", "cp1251", "cp-1251": return windows1251
        case "koi8-r": return koi8r
        case "iso-8859-5": return .isoLatin1
        case "utf-16", "utf-16le", "utf-16be": return .utf16
        default: return nil
        }
    }
}
