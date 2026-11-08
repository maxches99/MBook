import Foundation
import MBookLibrary

/// Всё, что нужно экспорту: книга, её цитаты и названия глав.
public struct NotesDocument: Sendable {
    public let record: BookRecord
    public let annotations: BookAnnotations
    /// Название главы по номеру в spine.
    public let chapterTitles: [Int: String]
    /// Вопросы, ответы и карта аргументов (ADR-110); nil — активное чтение не включали.
    public let activeReading: ActiveReadingState?

    public init(record: BookRecord, annotations: BookAnnotations, chapterTitles: [Int: String], activeReading: ActiveReadingState? = nil) {
        self.record = record
        self.annotations = annotations
        self.chapterTitles = chapterTitles
        self.activeReading = activeReading
    }

    public func chapterTitle(_ index: Int) -> String { chapterTitles[index] ?? String(localized: "Глава \(index + 1)") }

    public var isEmpty: Bool {
        annotations.highlights.isEmpty && annotations.bookmarks.isEmpty && (activeReading?.isEmpty ?? true)
    }

    /// Цитаты по главам в порядке чтения.
    var chapters: [(title: String, highlights: [Highlight])] {
        var result: [(String, [Highlight])] = []
        for highlight in annotations.sortedHighlights {
            let title = chapterTitle(highlight.spineIndex)
            if result.last?.0 == title { result[result.count - 1].1.append(highlight) } else { result.append((title, [highlight])) }
        }
        return result
    }

    /// Теги всех цитат книги — без повторов, по алфавиту (ADR-072).
    public var tags: [String] { HighlightTags.normalized(annotations.highlights.flatMap(\.tags)) }

    /// Отпечаток содержимого: экспорт не повторяется, если ничего не менялось.
    public var fingerprint: String {
        let parts = annotations.sortedHighlights.map {
            "\($0.id)|\($0.color.rawValue)|\($0.note ?? "")" + ($0.tags.isEmpty ? "" : "|" + $0.tags.joined(separator: "\u{1E}"))
        }
            + annotations.sortedBookmarks.map { "\($0.id)|\($0.note ?? "")" + ($0.voice == nil ? "" : "|voice") }
            + [record.title, record.authorLine, String(record.rating ?? 0), record.review ?? ""]
            + (activeReading.map { [ActiveReadingMarkdown.fingerprint($0)] } ?? [])
        // FNV-1a: Hasher в Swift со случайным зерном, а отпечаток должен жить между запусками.
        return String(parts.joined(separator: "\n").utf8.reduce(UInt64(1469598103934665603)) { ($0 ^ UInt64($1)) &* 1099511628211 }, radix: 16)
    }
}
