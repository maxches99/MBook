import Foundation
import MBookLibrary

/// Словарик → Anki: текстовый файл, который Anki импортирует сам (Файл → Импорт).
/// Колонки: слово; предложение со словом, выделенным `<b>`; перевод; книга.
/// Заголовки `#separator` и `#html` понимает Anki 2.1.54 и новее — в старых
/// разделитель выбирается в окне импорта, а строки с «#» пропускаются.
/// `.apkg` не делаем: это база SQLite в архиве, а текст Anki читает не хуже.
public enum AnkiExporter {
    public enum Separator: Sendable {
        case tab, comma, semicolon

        var character: String {
            switch self {
            case .tab: "\t"
            case .comma: ","
            case .semicolon: ";"
            }
        }

        var header: String {
            switch self {
            case .tab: "tab"
            case .comma: "comma"
            case .semicolon: "semicolon"
            }
        }

        public var fileExtension: String { self == .tab ? "tsv" : "csv" }
    }

    public struct Entry: Sendable {
        public let word: VocabularyWord
        public let bookTitle: String

        public init(word: VocabularyWord, bookTitle: String) {
            self.word = word
            self.bookTitle = bookTitle
        }
    }

    public static func text(_ entries: [Entry], separator: Separator = .tab) -> String {
        var lines = ["#separator:\(separator.header)", "#html:true"]
        for entry in entries {
            let fields = [
                html(entry.word.term),
                context(entry.word),
                html(entry.word.translation ?? ""),
                html(entry.bookTitle),
            ]
            lines.append(fields.map { field($0, separator: separator) }.joined(separator: separator.character))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// Цитата для карточки Anki: лицо — цитата, оборот — заметка и книга; теги цитаты
    /// становятся тегами карточки (ADR-072).
    public struct Quote: Sendable {
        public let highlight: Highlight
        public let bookTitle: String
        public let author: String

        public init(highlight: Highlight, bookTitle: String, author: String) {
            self.highlight = highlight
            self.bookTitle = bookTitle
            self.author = author
        }
    }

    /// Цитаты: колонки — цитата, заметка, «книга — автор», теги. Последнюю колонку
    /// заголовок `#tags column:4` отдаёт Anki как теги карточки.
    public static func quotes(_ quotes: [Quote], separator: Separator = .tab) -> String {
        var lines = ["#separator:\(separator.header)", "#html:true", "#tags column:4"]
        for quote in quotes {
            let source = quote.author.isEmpty ? quote.bookTitle : "\(quote.bookTitle) — \(quote.author)"
            let fields = [
                html(quote.highlight.text),
                html(quote.highlight.note ?? ""),
                html(source),
                quote.highlight.tags.map(tag).joined(separator: " "),
            ]
            lines.append(fields.map { field($0, separator: separator) }.joined(separator: separator.character))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// Тег Anki: теги в поле разделяются пробелами, поэтому пробелы внутри — «_».
    static func tag(_ tag: String) -> String {
        tag.split(whereSeparator: \.isWhitespace).joined(separator: "_")
    }

    /// Файл цитат во временной папке — для «Поделиться».
    public static func quotesFile(_ quotes: [Quote], name: String, separator: Separator = .tab, date: Date = Date()) throws -> URL {
        let stamp = date.formatted(.iso8601.year().month().day())
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("Anki", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let cleaned = name.components(separatedBy: CharacterSet(charactersIn: "/\\:*?\"<>|#")).joined(separator: " ")
        let url = directory.appendingPathComponent("MBook-\(cleaned)-\(stamp).\(separator.fileExtension)")
        try Self.quotes(quotes, separator: separator).write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    /// Предложение со словом в `<b>`: остальной текст экранирован, чтобы
    /// «<» из книги не стал тегом.
    static func context(_ word: VocabularyWord) -> String {
        let context = word.context as NSString
        guard let range = word.termRangeInContext else { return html(word.context) }
        let before = context.substring(to: range.location)
        let term = context.substring(with: range)
        let after = context.substring(from: range.location + range.length)
        return html(before) + "<b>" + html(term) + "</b>" + html(after)
    }

    /// Экранирование HTML: при `#html:true` Anki читает поля как разметку.
    static func html(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\r\n", with: "<br>")
            .replacingOccurrences(of: "\n", with: "<br>")
            .replacingOccurrences(of: "\u{2028}", with: "<br>")
    }

    /// Поле CSV: в кавычки, если внутри разделитель, кавычка или перевод строки;
    /// кавычки внутри удваиваются (RFC 4180, так же читает Anki).
    static func field(_ text: String, separator: Separator) -> String {
        let special = text.contains(separator.character) || text.contains("\"") || text.contains("\n")
            || text.contains("\r") || text.hasPrefix("#")
        guard special else { return text }
        return "\"" + text.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    /// Файл во временной папке — чтобы отдать его в «Поделиться».
    public static func file(_ entries: [Entry], separator: Separator = .tab, date: Date = Date()) throws -> URL {
        let stamp = date.formatted(.iso8601.year().month().day())
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("Anki", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("MBook-\(String(localized: "словарик"))-\(stamp).\(separator.fileExtension)")
        try text(entries, separator: separator).write(to: url, atomically: true, encoding: .utf8)
        return url
    }
}
