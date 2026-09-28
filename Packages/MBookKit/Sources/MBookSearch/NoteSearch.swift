import Foundation
import MBookLibrary

/// Совпадение в цитате или заметке. Цитат и заметок на полке сотни, а не
/// миллионы абзацев: ищем прямо по файлам аннотаций тем же разбором запроса,
/// без индекса, — и выдача всегда свежая, даже если цитату выделили минуту назад.
public struct NoteMatch: Sendable, Identifiable, Hashable {
    public enum Kind: Sendable, Hashable {
        case highlight(Highlight)
        case bookmark(Bookmark)
    }

    public let bookID: UUID
    public let kind: Kind
    /// Текст цитаты или начало страницы закладки — с подсветкой.
    public let text: String
    public let textHighlights: [NSRange]
    public let note: String?
    public let noteHighlights: [NSRange]
    public let date: Date

    public var id: UUID {
        switch kind {
        case .highlight(let highlight): highlight.id
        case .bookmark(let bookmark): bookmark.id
        }
    }
}

public enum NoteSearch {
    /// Цитаты и закладки одной книги, где встретились все слова запроса
    /// (в тексте и заметке вместе).
    public static func matches(_ query: LibraryQuery, in annotations: BookAnnotations, bookID: UUID) -> [NoteMatch] {
        guard !query.isEmpty else { return [] }
        var result: [NoteMatch] = []
        func check(_ kind: NoteMatch.Kind, text: String, note: String?, date: Date) {
            // Текст и заметка — одна строка, чтобы слова запроса могли быть и там и там.
            let separator = "\n"
            let joined = note.map { text + separator + $0 } ?? text
            let found = query.matches(in: joined)
            guard !found.isEmpty else { return }
            let textLength = (text as NSString).length
            let noteStart = textLength + (separator as NSString).length
            result.append(NoteMatch(
                bookID: bookID, kind: kind, text: text,
                textHighlights: found.filter { $0.location + $0.length <= textLength },
                note: note,
                noteHighlights: found.filter { $0.location >= noteStart }
                    .map { NSRange(location: $0.location - noteStart, length: $0.length) },
                date: date
            ))
        }
        for highlight in annotations.highlights {
            check(.highlight(highlight), text: highlight.text, note: highlight.note, date: highlight.createdAt)
        }
        // Закладка без заметки — просто место; ищем только по заметкам.
        for bookmark in annotations.bookmarks where !(bookmark.note ?? "").isEmpty {
            check(.bookmark(bookmark), text: bookmark.preview, note: bookmark.note, date: bookmark.createdAt)
        }
        return result
    }

    /// По всей полке, свежие — первыми.
    public static func search(_ query: LibraryQuery, store: LibraryStore, books: [BookRecord], limit: Int = 200) async -> [NoteMatch] {
        guard !query.isEmpty else { return [] }
        var result: [NoteMatch] = []
        for book in books {
            if Task.isCancelled { return [] }
            result += matches(query, in: await store.annotations(for: book.id), bookID: book.id)
        }
        return Array(result.sorted { $0.date > $1.date }.prefix(limit))
    }
}
