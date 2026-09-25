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
            let size = max(removeSizes.indices.contains(spine) ? removeSizes[spine] : 1, 1)
            let target = ParallelMapping.map(spine: spine, fraction: Double(offset) / Double(size), source: removeSizes, target: keepSizes)
            let targetSize = keepSizes.indices.contains(target.spine) ? keepSizes[target.spine] : 0
            return (target.spine, Int(Double(targetSize) * target.fraction))
        }

        var kept = await store.annotations(for: keepID)
        let incoming = await store.annotations(for: removeID)
        for highlight in incoming.highlights {
            guard let found = await locate(highlight, near: mapped(highlight.spineIndex, highlight.startOffset).spine,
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
    private func locate(_ highlight: Highlight, near spine: Int, in search: BookSearchService, chapters: Int)
        async -> (spine: Int, start: Int, end: Int)? {
        let needle = String(highlight.text.prefix(200))
        let order = ([spine, spine - 1, spine + 1] + Array(0..<chapters)).filter { (0..<chapters).contains($0) }
        var seen = Set<Int>()
        for index in order where seen.insert(index).inserted {
            let text = await search.chapterText(at: index)
            if let hit = BookSearch.hits(in: text, query: needle, spineIndex: index, limit: 1).first {
                let length = (highlight.text as NSString).length
                return (index, hit.characterOffset, hit.characterOffset + max(length, hit.length))
            }
        }
        return nil
    }
}
