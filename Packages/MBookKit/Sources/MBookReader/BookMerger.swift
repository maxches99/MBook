import Foundation
import MBookDomain
import MBookLibrary
import MBookTypeset

/// Объединение дубликатов: одна книга остаётся, из другой в неё переезжает
/// всё, что читатель в ней оставил. Смещения в разных файлах разные, поэтому
/// цитаты ищутся по тексту, а закладки и место чтения переносятся по доле книги.
public struct BookMerger: Sendable {
    public struct Result: Sendable, Equatable {
        public var movedHighlights = 0
        public var lostHighlights = 0
        public var movedBookmarks = 0
    }

    private let store: LibraryStore

    public init(store: LibraryStore) {
        self.store = store
    }

    public func merge(keep keepID: UUID, remove removeID: UUID) async throws -> Result {
        guard let keep = await store.book(id: keepID), let remove = await store.book(id: removeID) else { return Result() }
        let keepDocument = try await store.open(keep)
        let removeDocument = try await store.open(remove)
        let keepSizes = keepDocument.spine.map(\.characterCount)
        let removeSizes = removeDocument.spine.map(\.characterCount)
        let search = BookSearchService(document: keepDocument, settings: ReaderSettings())
        var result = Result()

        func mapped(_ spine: Int, _ offset: Int) -> (spine: Int, offset: Int) {
            ParallelMapping.map(spine: spine, offset: offset, source: removeSizes, target: keepSizes)
        }

        var kept = await store.annotations(for: keepID)
        let incoming = await store.annotations(for: removeID)
        for highlight in incoming.highlights {
            guard let found = await Self.locate(highlight, near: mapped(highlight.spineIndex, highlight.startOffset).spine,
                                                in: search, chapters: keepSizes.count) else {
                result.lostHighlights += 1
                continue
            }
            if kept.highlights.contains(where: { $0.overlaps(spineIndex: found.spine, start: found.start, end: found.end) }) { continue }
            var moved = Highlight(spineIndex: found.spine, startOffset: found.start, endOffset: found.end, text: highlight.text,
                                  color: highlight.color, note: highlight.note, createdAt: highlight.createdAt)
            moved.modifiedAt = highlight.modifiedAt
            kept.highlights.append(moved)
            result.movedHighlights += 1
        }
        for bookmark in incoming.bookmarks {
            let target = mapped(bookmark.spineIndex, bookmark.characterOffset)
            kept.bookmarks.append(Bookmark(spineIndex: target.spine, characterOffset: target.offset,
                                           preview: bookmark.preview, note: bookmark.note, createdAt: bookmark.createdAt))
            result.movedBookmarks += 1
        }
        try await store.save(kept, for: keepID)

        // Место чтения — где читали позже.
        if let locator = remove.locator,
           (remove.progressUpdatedAt ?? .distantPast) > (keep.progressUpdatedAt ?? keep.openedAt ?? .distantPast) {
            let target = mapped(locator.spineIndex, locator.characterOffset)
            await store.updateProgress(bookID: keepID, locator: ReadingLocator(
                spineIndex: target.spine, characterOffset: target.offset, progression: locator.progression
            ))
        }
        // Отзыв и «прочитано» — свежие; источник — если у оставляемой его нет.
        if (remove.reviewUpdatedAt ?? .distantPast) > (keep.reviewUpdatedAt ?? .distantPast), remove.reviewUpdatedAt != nil {
            await store.applySyncedReview(bookID: keepID, finishedAt: remove.finishedAt, rating: remove.rating,
                                          review: remove.review, at: remove.reviewUpdatedAt ?? Date())
        }
        if keep.sourceURL == nil, let source = remove.sourceURL { await store.setSource(bookID: keepID, url: source) }
        for collection in await store.collections() where collection.bookIDs.contains(removeID) && !collection.bookIDs.contains(keepID) {
            try await store.setBook(keepID, in: collection.id, member: true)
        }
        await store.delete(remove)
        PaginationCache().removeAll(book: remove.contentHash)
        return result
    }

    /// Цитата в другой книге: сначала в ожидаемой главе и соседних, потом везде.
    static func locate(_ highlight: Highlight, near spine: Int, in search: BookSearchService, chapters: Int)
        async -> (spine: Int, start: Int, end: Int)? {
        guard let hit = await locate(text: highlight.text, near: spine, in: search, chapters: chapters) else { return nil }
        let length = (highlight.text as NSString).length
        return (hit.spine, hit.offset, hit.offset + max(length, hit.length))
    }

    /// Кусок текста в книге — ближайший к ожидаемой главе. Ищется по первым
    /// 200 символам: длинная цитата с поправленным хвостом всё равно найдётся.
    static func locate(text: String, near spine: Int, in search: BookSearchService, chapters: Int)
        async -> (spine: Int, offset: Int, length: Int)? {
        let head = String(text.prefix(200))
        let needle = head.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return nil }
        // Пробелы в начале поиск отбрасывает — место начинается раньше найденного.
        let lead = head.prefix { $0.isWhitespace || $0.isNewline }.utf16.count
        let order = ([spine, spine - 1, spine + 1] + Array(0..<chapters)).filter { (0..<chapters).contains($0) }
        var seen = Set<Int>()
        for index in order where seen.insert(index).inserted {
            let chapter = await search.chapterText(at: index)
            if let hit = BookSearch.hits(in: chapter, query: needle, spineIndex: index, limit: 1).first {
                return (index, max(hit.characterOffset - lead, 0), hit.length + lead)
            }
        }
        return nil
    }
}

extension ParallelMapping {
    /// Смещение в главе одной книги — в смещение другой по доле текста.
    static func map(spine: Int, offset: Int, source: [Int], target: [Int]) -> (spine: Int, offset: Int) {
        let size = max(source.indices.contains(spine) ? source[spine] : 1, 1)
        let mapped = map(spine: spine, fraction: Double(offset) / Double(size), source: source, target: target)
        let targetSize = target.indices.contains(mapped.spine) ? target[mapped.spine] : 0
        return (mapped.spine, Int(Double(targetSize) * mapped.fraction))
    }
}
