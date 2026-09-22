import Foundation
import MBookDomain

/// Цвет цитаты. Хранится номером: так файл не зависит от того, как цвет
/// выглядит в конкретной теме.
public enum HighlightColor: Int, Codable, CaseIterable, Sendable {
    case yellow, green, blue, pink

    public var title: String {
        switch self {
        case .yellow: "Жёлтый"
        case .green: "Зелёный"
        case .blue: "Синий"
        case .pink: "Розовый"
        }
    }
}

/// Закладка на место в книге. Позиция — как у `ReadingLocator`: смещение в тексте
/// главы, не номер страницы, поэтому закладка переживает смену кегля.
public struct Bookmark: Codable, Hashable, Identifiable, Sendable {
    public let id: UUID
    public let spineIndex: Int
    public let characterOffset: Int
    public let elementID: String?
    /// Первые слова страницы — чтобы в списке было понятно, что это за место.
    public let preview: String
    public var note: String?
    public let createdAt: Date

    public init(
        id: UUID = UUID(),
        spineIndex: Int,
        characterOffset: Int,
        elementID: String? = nil,
        preview: String,
        note: String? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.spineIndex = spineIndex
        self.characterOffset = characterOffset
        self.elementID = elementID
        self.preview = preview
        self.note = note
        self.createdAt = createdAt
    }

    public var locator: ReadingLocator {
        ReadingLocator(spineIndex: spineIndex, characterOffset: characterOffset, elementID: elementID)
    }
}

/// Цитата — выделенный кусок текста. Текст хранится копией: цитата должна
/// пережить и смену парсера, и удаление книги из библиотеки (ARCHITECTURE §6).
public struct Highlight: Codable, Hashable, Identifiable, Sendable {
    public let id: UUID
    public let spineIndex: Int
    /// Смещения в тексте главы без мягких переносов — те же единицы, что у локатора.
    public let startOffset: Int
    public let endOffset: Int
    public let text: String
    public var color: HighlightColor
    public var note: String?
    public let createdAt: Date

    public init(
        id: UUID = UUID(),
        spineIndex: Int,
        startOffset: Int,
        endOffset: Int,
        text: String,
        color: HighlightColor = .yellow,
        note: String? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.spineIndex = spineIndex
        self.startOffset = startOffset
        self.endOffset = endOffset
        self.text = text
        self.color = color
        self.note = note
        self.createdAt = createdAt
    }

    public var locator: ReadingLocator {
        ReadingLocator(spineIndex: spineIndex, characterOffset: startOffset)
    }

    public func overlaps(spineIndex: Int, start: Int, end: Int) -> Bool {
        self.spineIndex == spineIndex && startOffset < end && start < endOffset
    }
}

public struct BookAnnotations: Codable, Hashable, Sendable {
    public var bookmarks: [Bookmark] = []
    public var highlights: [Highlight] = []

    public init(bookmarks: [Bookmark] = [], highlights: [Highlight] = []) {
        self.bookmarks = bookmarks
        self.highlights = highlights
    }

    /// Порядок чтения: глава, затем место в ней.
    public var sortedBookmarks: [Bookmark] {
        bookmarks.sorted { ($0.spineIndex, $0.characterOffset) < ($1.spineIndex, $1.characterOffset) }
    }

    public var sortedHighlights: [Highlight] {
        highlights.sorted { ($0.spineIndex, $0.startOffset) < ($1.spineIndex, $1.startOffset) }
    }
}

/// Цитаты и закладки в Markdown — чтобы унести их в заметки, не завися от приложения.
public enum AnnotationExporter {
    public static func markdown(
        title: String,
        authors: [String],
        annotations: BookAnnotations,
        chapterTitle: (Int) -> String
    ) -> String {
        var lines: [String] = ["# \(title)"]
        if !authors.isEmpty { lines.append("_\(authors.joined(separator: ", "))_") }

        let highlights = annotations.sortedHighlights
        if !highlights.isEmpty {
            lines.append("")
            lines.append("## Цитаты")
            var currentChapter: Int?
            for highlight in highlights {
                if highlight.spineIndex != currentChapter {
                    currentChapter = highlight.spineIndex
                    lines.append("")
                    lines.append("### \(chapterTitle(highlight.spineIndex))")
                }
                lines.append("")
                let quoted = highlight.text
                    .replacingOccurrences(of: "\u{2028}", with: "\n")
                    .split(separator: "\n", omittingEmptySubsequences: false)
                    .map { "> \($0)" }
                lines.append(contentsOf: quoted)
                if let note = highlight.note, !note.trimmed.isEmpty {
                    lines.append("")
                    lines.append("Заметка: \(note.trimmed)")
                }
            }
        }

        let bookmarks = annotations.sortedBookmarks
        if !bookmarks.isEmpty {
            lines.append("")
            lines.append("## Закладки")
            lines.append("")
            for bookmark in bookmarks {
                var line = "- **\(chapterTitle(bookmark.spineIndex))** — \(bookmark.preview)"
                if let note = bookmark.note, !note.trimmed.isEmpty { line += " _(\(note.trimmed))_" }
                lines.append(line)
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }
}
