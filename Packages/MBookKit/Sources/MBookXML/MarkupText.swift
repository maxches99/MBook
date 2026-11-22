import Foundation

/// Байты XML, XHTML или CSS → строка. EPUB разрешает UTF-8 и UTF-16, а в дикой природе
/// встречаются и главы в windows-1251 — с объявлением кодировки и без (FORMATS §1.5).
/// Порядок: BOM, UTF-16 без BOM по нулям через байт, объявленная кодировка
/// (`<?xml encoding>`, `<meta charset>`, `@charset`), UTF-8, а если байты не UTF-8 и
/// в windows-1251 из них выходит кириллица — она.
public enum MarkupText {
    public static func decode(_ data: Data) -> String {
        let head = [UInt8](data.prefix(4))
        if head.starts(with: [0xEF, 0xBB, 0xBF]) { return String(decoding: data.dropFirst(3), as: UTF8.self) }
        if head.starts(with: [0xFF, 0xFE]), let text = utf16(data.dropFirst(2), .utf16LittleEndian) { return text }
        if head.starts(with: [0xFE, 0xFF]), let text = utf16(data.dropFirst(2), .utf16BigEndian) { return text }
        if head.count == 4, head[0] != 0, head[1] == 0, head[3] == 0, let text = utf16(data, .utf16LittleEndian) { return text }
        if head.count == 4, head[0] == 0, head[1] != 0, head[2] == 0, let text = utf16(data, .utf16BigEndian) { return text }

        if let name = declaredEncoding(data.prefix(1024)), let encoding = encoding(named: name), encoding != .utf8,
           let text = String(data: data, encoding: encoding) {
            return text
        }
        let text = String(decoding: data, as: UTF8.self)
        // Битый UTF-8 видно по символам замены — только тогда пробуем windows-1251. Знак
        // замены бывает и в честном UTF-8: строгая проверка отделяет его от битых байтов.
        guard text.unicodeScalars.contains("\u{FFFD}"), String(data: data, encoding: .utf8) == nil,
              let cyrillic = String(data: data, encoding: .windowsCP1251) else { return text }
        let letters = cyrillic.unicodeScalars.filter { $0.value > 127 }
        let share = letters.isEmpty ? 0 : Double(letters.filter { (0x0400...0x04FF).contains($0.value) }.count) / Double(letters.count)
        return share > 0.7 ? cyrillic : text
    }

    /// Нечётный хвост (оборванный кусок файла) отбрасывается: иначе система не декодирует ничего.
    private static func utf16(_ data: Data, _ encoding: String.Encoding) -> String? {
        String(data: data.count % 2 == 0 ? data : data.dropLast(), encoding: encoding)
    }

    /// Имя кодировки из начала файла: `encoding="…"`, `charset=…` или `@charset "…"`.
    static func declaredEncoding(_ head: Data) -> String? {
        let text = String(decoding: head, as: UTF8.self)
        let pattern = #"(?:encoding|charset)\s*=?\s*["']?([A-Za-z0-9_.:\-]+)"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[range])
    }

    static func encoding(named name: String) -> String.Encoding? {
        let lowered = name.lowercased()
        if lowered == "utf-8" || lowered == "utf8" { return .utf8 }
        let cf = CFStringConvertIANACharSetNameToEncoding(name as CFString)
        guard cf != kCFStringEncodingInvalidId else { return nil }
        return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cf))
    }
}
