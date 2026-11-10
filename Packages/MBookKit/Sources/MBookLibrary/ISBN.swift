import Foundation

/// ISBN со штрихкода, снимка или ввода руками (ADR-119): проверка контрольной цифры,
/// ISBN-10 → ISBN-13. `BookMatching.normalizedISBN` контрольную цифру не проверяет — он
/// сравнивает записи, где ISBN уже кем-то вписан; здесь ISBN только что прочитан камерой,
/// и одна неверно распознанная цифра должна давать «не ISBN», а не чужую книгу.
public enum ISBN {
    /// Строка с ISBN — с дефисами, пробелами, приставкой «ISBN», «X» в конце ISBN-10 —
    /// в виде ISBN-13. nil — не ISBN или контрольная цифра не сходится.
    public static func parse(_ text: String) -> String? {
        let raw = String(text.uppercased().filter { ("0"..."9").contains($0) || $0 == "X" })
        switch raw.count {
        case 13: return isValid13(raw) ? raw : nil
        case 10: return isValid10(raw) ? convert(raw) : nil
        default: return nil
        }
    }

    /// Содержимое штрихкода EAN-13. Книжные коды — «Bookland»: 978 и 979; 979-0 — ноты
    /// (ISMN), 977 — журналы (ISSN), остальное — штрихкоды товаров, не книг.
    /// Пятизначная цена рядом со штрихкодом — отдельный код, сюда не попадает.
    public static func fromBarcode(_ payload: String) -> String? {
        let digits = payload.trimmingCharacters(in: .whitespacesAndNewlines)
        guard digits.count == 13, digits.allSatisfy({ ("0"..."9").contains($0) }) else { return nil }
        return isValid13(digits) ? digits : nil
    }

    /// ISBN-13: 13 цифр, приставка 978 или 979 (не 979-0), контрольная цифра по модулю 10.
    public static func isValid13(_ digits: String) -> Bool {
        let values = digits.compactMap(\.wholeNumberValue)
        guard values.count == 13, digits.count == 13, digits.hasPrefix("978") || digits.hasPrefix("979"),
              !digits.hasPrefix("9790") else { return false }
        let sum = values.prefix(12).enumerated().reduce(0) { $0 + $1.element * ($1.offset % 2 == 0 ? 1 : 3) }
        return (10 - sum % 10) % 10 == values[12]
    }

    /// ISBN-10: девять цифр и контрольная цифра или X, взвешенная сумма делится на 11.
    public static func isValid10(_ text: String) -> Bool {
        let characters = Array(text.uppercased())
        guard characters.count == 10, characters.prefix(9).allSatisfy({ ("0"..."9").contains($0) }) else { return false }
        let last = characters[9] == "X" ? 10 : characters[9].wholeNumberValue
        guard let last, ("0"..."9").contains(characters[9]) || characters[9] == "X" else { return false }
        let sum = characters.prefix(9).enumerated().reduce(0) { $0 + ($1.element.wholeNumberValue ?? 0) * (10 - $1.offset) }
        return (sum + last) % 11 == 0
    }

    /// ISBN-10 → ISBN-13 с новой контрольной цифрой.
    static func convert(_ isbn10: String) -> String {
        let core = "978" + isbn10.prefix(9)
        let sum = core.compactMap(\.wholeNumberValue).enumerated().reduce(0) { $0 + $1.element * ($1.offset % 2 == 0 ? 1 : 3) }
        return core + String((10 - sum % 10) % 10)
    }

    /// ISBN-13 → ISBN-10 — для показа и поиска у сервисов, где издание записано по-старому.
    /// Только для 978: у 979 десятизначного вида нет.
    public static func isbn10(_ isbn13: String) -> String? {
        guard isValid13(isbn13), isbn13.hasPrefix("978") else { return nil }
        let core = Array(isbn13.dropFirst(3).prefix(9))
        let sum = core.enumerated().reduce(0) { $0 + ($1.element.wholeNumberValue ?? 0) * (10 - $1.offset) }
        let check = (11 - sum % 11) % 11
        return String(core) + (check == 10 ? "X" : String(check))
    }

    /// ISBN в распознанном тексте — выходные данные на обороте титула, задняя обложка:
    /// «ISBN 978-5-17-084407-4», «ISBN 5-17-025476-8». Только с верной контрольной цифрой,
    /// без повторов, в порядке появления.
    public static func find(in text: String) -> [String] {
        let pattern = #"(?:97[89][\s\-‐‑–]?)?(?:\d[\s\-‐‑–]?){9}[\dXxХх]"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        var result: [String] = []
        for match in regex.matches(in: text, range: range) {
            guard let span = Range(match.range, in: text) else { continue }
            // Кириллическая «Х» вместо X — частая путаница распознавания.
            let candidate = text[span].replacingOccurrences(of: "Х", with: "X").replacingOccurrences(of: "х", with: "X")
            if let isbn = parse(candidate), !result.contains(isbn) { result.append(isbn) }
        }
        return result
    }
}
