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
    /// Теги цитаты (ADR-072) и те из них, где нашлось слово запроса.
    public let tags: [String]
    public let matchedTags: [String]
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
        func check(_ kind: NoteMatch.Kind, text: String, note: String?, tags: [String] = [], date: Date) {
            // Текст, заметка и теги — одна строка, чтобы слова запроса могли быть и там и там:
            // «смерть философия» найдёт цитату о смерти с тегом «философия».
            let separator = "\n"
            let notePart = note ?? ""
            let joined = text + separator + notePart + separator + tags.joined(separator: separator)
            let found = query.matches(in: joined)
            guard !found.isEmpty else { return }
            let textLength = (text as NSString).length
            let noteStart = textLength + (separator as NSString).length
            let noteEnd = noteStart + (notePart as NSString).length
            var tagRanges: [(tag: String, range: NSRange)] = []
            var location = noteEnd + (separator as NSString).length
            for tag in tags {
                let length = (tag as NSString).length
                tagRanges.append((tag, NSRange(location: location, length: length)))
                location += length + (separator as NSString).length
            }
            let matchedTags = tagRanges.filter { tag in found.contains { NSIntersectionRange($0, tag.range).length > 0 } }.map(\.tag)
            result.append(NoteMatch(
                bookID: bookID, kind: kind, text: text,
                textHighlights: found.filter { $0.location + $0.length <= textLength },
                note: note,
                noteHighlights: found.filter { $0.location >= noteStart && $0.location + $0.length <= noteEnd }
                    .map { NSRange(location: $0.location - noteStart, length: $0.length) },
                tags: tags,
                matchedTags: matchedTags,
                date: date
            ))
        }
        for highlight in annotations.highlights {
            check(.highlight(highlight), text: highlight.text, note: highlight.note, tags: highlight.tags, date: highlight.createdAt)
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

/// Запись дневника чтения, где нашлись все слова запроса (ADR-094).
public struct DiaryMatch: Sendable, Identifiable, Hashable {
    public let note: DayNote
    public let highlights: [NSRange]
    public var id: UUID { note.id }
}

extension NoteSearch {
    /// Записи дневника по тексту — свежие дни первыми.
    public static func diaryMatches(_ query: LibraryQuery, in notes: [DayNote]) -> [DiaryMatch] {
        guard !query.isEmpty else { return [] }
        return notes.compactMap { note in
            let found = query.matches(in: note.text)
            return found.isEmpty ? nil : DiaryMatch(note: note, highlights: found)
        }
        .sorted { $0.note.day > $1.note.day }
    }
}
