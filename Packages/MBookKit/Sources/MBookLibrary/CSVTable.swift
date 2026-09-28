import Foundation

/// Таблица CSV из экспорта сервисов чтения. Разбор терпимый: кодировка и
/// разделитель определяются сами, кавычки и переводы строк внутри полей — по
/// RFC 4180, кавычка посреди поля без кавычек — просто символ.
public struct CSVTable: Sendable, Equatable {
    public let header: [String]
    public let rows: [[String]]
    public let delimiter: Character

    public init(header: [String], rows: [[String]], delimiter: Character) {
        self.header = header
        self.rows = rows
        self.delimiter = delimiter
    }

    /// Разобрать файл: байты → текст → строки.
    public init(data: Data, delimiter: Character? = nil) {
        self.init(text: Self.decode(data), delimiter: delimiter)
    }

    public init(text: String, delimiter: Character? = nil) {
        let delimiter = delimiter ?? Self.detectDelimiter(text)
        var records = Self.records(text, delimiter: delimiter)
            .filter { !$0.allSatisfy { $0.trimmingCharacters(in: .whitespaces).isEmpty } }
        let header = records.isEmpty ? [] : records.removeFirst().map { $0.trimmingCharacters(in: .whitespaces) }
        self.init(header: header, rows: records, delimiter: delimiter)
    }

    /// Номер колонки по одному из имён — без регистра и пробелов по краям.
    public func column(_ names: [String]) -> Int? {
        let wanted = names.map { $0.lowercased() }
        return header.firstIndex { wanted.contains($0.lowercased()) }
    }

    /// Значение в строке по имени колонки: пустое — nil; Excel-обёртка
    /// `="0439023483"` (так Goodreads прячет ISBN от округления) снимается.
    public func value(_ row: [String], _ names: String...) -> String? {
        guard let index = column(names), index < row.count else { return nil }
        var value = row[index].trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("=\""), value.hasSuffix("\""), value.count >= 3 {
            value = String(value.dropFirst(2).dropLast())
        }
        return value.isEmpty ? nil : value
    }

    // MARK: - Кодировка

    /// UTF-8 (с BOM и без), UTF-16 с BOM; не UTF-8 — значит Windows-1251:
    /// так сохраняет CSV русский Excel, в ней же бывают старые выгрузки LiveLib.
    public static func decode(_ data: Data) -> String {
        let bytes = [UInt8](data.prefix(3))
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) {
            return String(decoding: data.dropFirst(3), as: UTF8.self)
        }
        if bytes.starts(with: [0xFF, 0xFE]) || bytes.starts(with: [0xFE, 0xFF]) {
            if let text = String(data: data, encoding: .utf16) { return text }
        }
        if let text = String(data: data, encoding: .utf8) { return text }
        if let text = String(data: data, encoding: .windowsCP1251) { return text }
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: - Разделитель

    /// Запятая, точка с запятой или табуляция — чего больше в первой строке
    /// (вне кавычек). При равенстве — запятая.
    static func detectDelimiter(_ text: String) -> Character {
        var counts: [Character: Int] = [",": 0, ";": 0, "\t": 0]
        var inQuotes = false
        for character in text {
            if character == "\"" { inQuotes.toggle(); continue }
            if !inQuotes, character == "\n" || character == "\r\n" || character == "\r" { break }
            if !inQuotes, counts[character] != nil { counts[character, default: 0] += 1 }
        }
        let best = counts.max { ($0.value, $0.key == "," ? 1 : 0) < ($1.value, $1.key == "," ? 1 : 0) }
        guard let best, best.value > 0 else { return "," }
        return best.key
    }

    // MARK: - Записи

    /// Поля по RFC 4180: `"` открывает поле в кавычках, `""` внутри — кавычка,
    /// перевод строки внутри кавычек — часть поля. `\r\n` в Swift — один символ.
    static func records(_ text: String, delimiter: Character) -> [[String]] {
        var result: [[String]] = []
        var record: [String] = []
        var field = ""
        var inQuotes = false
        var fieldStarted = false
        var iterator = text.makeIterator()
        var pending: Character? = iterator.next()

        func endField() {
            record.append(field)
            field = ""
            fieldStarted = false
        }

        while let character = pending {
            pending = iterator.next()
            if inQuotes {
                if character == "\"" {
                    if pending == "\"" {
                        field.append("\"")
                        pending = iterator.next()
                    } else {
                        inQuotes = false
                    }
                } else {
                    field.append(character)
                }
                continue
            }
            switch character {
            case "\"" where !fieldStarted:
                inQuotes = true
                fieldStarted = true
            case delimiter:
                endField()
            case "\n", "\r\n", "\r":
                endField()
                result.append(record)
                record = []
            default:
                field.append(character)
                fieldStarted = true
            }
        }
        if fieldStarted || !field.isEmpty || !record.isEmpty {
            endField()
            result.append(record)
        }
        return result
    }
}
