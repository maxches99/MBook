import Foundation
import MBookLibrary

/// Заметки книги для Obsidian: свойства в YAML-шапке, цитаты — выносками
/// `> [!quote]` с якорями `^mbook-…`, на которые можно сослаться из других заметок.
public enum ObsidianExporter {
    public static func markdown(_ document: NotesDocument, exportedAt: Date = Date()) -> String {
        let record = document.record
        var lines = ["---"]
        lines.append("title: \(yaml(record.title))")
        if !record.authors.isEmpty { lines.append("author: [\(record.authors.map(yaml).joined(separator: ", "))]") }
        if let series = record.series {
            lines.append("series: \(yaml(series))")
            if let index = record.seriesIndex { lines.append("series_index: \(index == index.rounded() ? String(Int(index)) : String(index))") }
        }
        if let rating = record.rating { lines.append("rating: \(rating)") }
        if let finished = record.finishedAt { lines.append("finished: \(day(finished))") }
        lines.append("progress: \(Int((record.progression * 100).rounded()))")
        // Теги цитат — и тегами заметки книги: так книга находится в Obsidian по тегу.
        var tags = ["книги", "mbook"]
        for tag in document.tags.compactMap(obsidianTag) where !tags.contains(tag) { tags.append(tag) }
        lines.append("tags: [\(tags.joined(separator: ", "))]")
        lines.append("exported: \(day(exportedAt))")
        lines.append("---")
        lines.append("")
        lines.append("# \(record.title)")
        if !record.authors.isEmpty { lines.append("**\(record.authorLine)**") }
        if let review = record.review {
            lines.append("")
            lines.append(review)
        }

        for chapter in document.chapters {
            lines.append("")
            lines.append("## \(chapter.title)")
            for highlight in chapter.highlights {
                lines.append("")
                lines.append("> [!quote]")
                for line in highlight.text.replacingOccurrences(of: "\u{2028}", with: "\n").split(separator: "\n", omittingEmptySubsequences: false) {
                    lines.append("> \(line)")
                }
                if let note = highlight.note?.trimmingCharacters(in: .whitespacesAndNewlines), !note.isEmpty {
                    lines.append(">")
                    lines.append(String(localized: "> **Заметка:** \(note)"))
                }
                let tags = highlight.tags.compactMap(obsidianTag)
                if !tags.isEmpty {
                    lines.append(">")
                    lines.append("> " + tags.map { "#" + $0 }.joined(separator: " "))
                }
                lines.append("^mbook-\(highlight.id.uuidString.prefix(8).lowercased())")
            }
        }

        let bookmarks = document.annotations.sortedBookmarks
        if !bookmarks.isEmpty {
            lines.append("")
            lines.append(String(localized: "## Закладки"))
            lines.append("")
            for bookmark in bookmarks {
                // Закладка аудиокниги (ADR-117): подпись и так «Глава · время».
                var line = bookmark.isAudio
                    ? "- **\(bookmark.preview)**"
                    : "- **\(document.chapterTitle(bookmark.spineIndex))** — \(bookmark.preview)"
                if let note = bookmark.note?.trimmingCharacters(in: .whitespacesAndNewlines), !note.isEmpty { line += " — _\(note)_" }
                if bookmark.voice != nil { line += " " + String(localized: "· голосом") }
                lines.append(line)
            }
        }
        if let state = document.activeReading {
            lines += ActiveReadingMarkdown.lines(state, chapterTitle: document.chapterTitle)
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// Имя файла из названия: без символов, которые Obsidian или файловая
    /// система не любят.
    public static func fileName(for record: BookRecord) -> String {
        let forbidden = CharacterSet(charactersIn: "/\\:*?\"<>|#^[]")
        let cleaned = record.title.components(separatedBy: forbidden).joined(separator: " ")
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return String((cleaned.isEmpty ? String(localized: "Книга") : cleaned).prefix(120)) + ".md"
    }

    /// Записать в папку хранилища. Файл перезаписывается целиком: правки внутри
    /// него — дело Obsidian, источник истины — цитаты в MBook.
    @discardableResult
    public static func write(_ document: NotesDocument, to folder: URL) throws -> URL {
        let url = folder.appendingPathComponent(fileName(for: document.record))
        let text = markdown(document)
        // Если изменилась только дата экспорта — не трогаем файл.
        if let old = try? String(contentsOf: url, encoding: .utf8), strippingDate(old) == strippingDate(text) { return url }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    static func strippingDate(_ text: String) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: false).filter { !$0.hasPrefix("exported: ") }.joined(separator: "\n")
    }

    /// Тег в синтаксисе Obsidian: без пробелов (они становятся «-»), только буквы, цифры,
    /// «_», «-» и «/»; из одних цифр тег не бывает — к такому впереди «_».
    static func obsidianTag(_ tag: String) -> String? {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_-/"))
        let words = tag.split(whereSeparator: \.isWhitespace).map { word in
            String(String.UnicodeScalarView(word.unicodeScalars.filter { allowed.contains($0) }))
        }
        let joined = words.filter { !$0.isEmpty }.joined(separator: "-")
        guard !joined.isEmpty else { return nil }
        return joined.allSatisfy(\.isNumber) ? "_" + joined : joined
    }

    static func yaml(_ value: String) -> String {
        "\"" + value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    static func day(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }
}
