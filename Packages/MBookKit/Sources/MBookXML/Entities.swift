import Foundation

/// Декодирование сущностей. XML-набор плюс HTML-сущности, которые в EPUB встречаются
/// без объявления в DTD и валидатор бы на них ругался, а читателю всё равно.
public enum Entities {
    static let named: [String: String] = [
        "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'",
        "nbsp": "\u{00A0}", "ndash": "–", "mdash": "—", "hellip": "…",
        "laquo": "«", "raquo": "»", "ldquo": "\u{201C}", "rdquo": "\u{201D}",
        "lsquo": "\u{2018}", "rsquo": "\u{2019}", "bdquo": "„", "sbquo": "‚",
        "copy": "©", "reg": "®", "trade": "™", "deg": "°", "plusmn": "±",
        "times": "×", "divide": "÷", "frac12": "½", "middot": "·", "bull": "•",
        "dagger": "†", "Dagger": "‡", "prime": "′", "Prime": "″", "shy": "\u{00AD}",
        "ensp": "\u{2002}", "emsp": "\u{2003}", "thinsp": "\u{2009}", "euro": "€",
        "pound": "£", "sect": "§", "para": "¶", "larr": "←", "rarr": "→",
    ]

    public static func decode(_ input: String) -> String {
        // По байтам, а не по графемам: проверка идёт на каждом текстовом узле книги.
        guard input.utf8.contains(UInt8(ascii: "&")) else { return input }
        var result = ""
        result.reserveCapacity(input.count)
        var rest = Substring(input)

        while let ampersand = rest.firstIndex(of: "&") {
            result += rest[rest.startIndex..<ampersand]
            let afterAmpersand = rest.index(after: ampersand)
            guard let semicolon = rest[afterAmpersand...].firstIndex(of: ";"),
                  rest.distance(from: afterAmpersand, to: semicolon) <= 10,
                  let decoded = decodeEntity(String(rest[afterAmpersand..<semicolon]))
            else {
                result.append("&")
                rest = rest[afterAmpersand...]
                continue
            }
            result += decoded
            rest = rest[rest.index(after: semicolon)...]
        }
        result += rest
        return result
    }

    private static func decodeEntity(_ body: String) -> String? {
        if body.hasPrefix("#") {
            let digits = body.dropFirst()
            let value: UInt32?
            if digits.hasPrefix("x") || digits.hasPrefix("X") {
                value = UInt32(digits.dropFirst(), radix: 16)
            } else {
                value = UInt32(digits)
            }
            guard let value, let scalar = Unicode.Scalar(value) else { return nil }
            return String(Character(scalar))
        }
        return named[body]
    }
}
