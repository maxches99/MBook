import Foundation
import MBookDomain
import MBookLibrary
import MBookTypeset

/// Объединение дубликатов: одна книга остаётся, из другой в неё переезжает
/// всё, что читатель в ней оставил (ADR-077). Смещения в разных файлах разные,
/// поэтому места переносятся тем же `TextRelocator`, что и при обновлении новой
/// версией (ADR-048): цитата и рукописная заметка — по своему тексту, закладка и
/// место чтения — по фразе с того места, слово словарика — по своему предложению.
/// Не нашлось — по доле книги: заметка не теряется, но стоит приблизительно.
/// Статистика, теги, связи и коллекции — по id (`LibraryStore.adoptRecord`).
public struct BookMerger: Sendable {
    public struct Result: Sendable, Equatable {
        public var movedHighlights = 0
        /// Цитаты, которых в тексте оставленной не нашлось: стоят по доле книги.
        public var lostHighlights = 0
        public var movedBookmarks = 0
        public var movedWords = 0
        public var movedInks = 0
        /// Место чтения переехало: в удаляемой читали дальше.
        public var placeMoved = false
        /// Место нашлось по тексту; false — фразы нет, место взято по доле книги.
        public var placeExact = true

        public init() {}
    }

    private let store: LibraryStore

    public init(store: LibraryStore) {
        self.store = store
    }

    /// Перенести всё из `removeID` в `keepID` и удалить `removeID`. `dryRun` —
    /// только посчитать, что переедет и найдётся ли место чтения: для предупреждения
    /// до удаления.
    @discardableResult
    public func merge(keep keepID: UUID, remove removeID: UUID, dryRun: Bool = false) async throws -> Result {
        guard let keep = await store.book(id: keepID), let remove = await store.book(id: removeID) else { return Result() }
        var incoming = await store.annotations(for: removeID)
        var layers = await store.layers(for: removeID)
        // Место переносим, только если в удаляемой читали дальше.
        let movesPlace = remove.locator != nil && (keep.locator == nil || remove.progression > keep.progression + 0.001)
        let hasNotes = !(incoming.highlights.isEmpty && incoming.bookmarks.isEmpty && incoming.words.isEmpty && incoming.inks.isEmpty)
        var result = Result()

        // Тексты нужны, только если есть что искать: выгруженную без заметок не скачиваем.
        if hasNotes || !layers.isEmpty || movesPlace {
            let relocator = await TextRelocator.make(old: try await store.open(remove), new: try await store.open(keep))
            let now = Date()
            let moved = await relocator.relocate(&incoming, at: now)
            result.movedHighlights = incoming.highlights.count
            result.lostHighlights = moved.lostHighlights.count
            result.movedBookmarks = incoming.bookmarks.count
            result.movedWords = incoming.words.count
            result.movedInks = incoming.inks.count
            // Не нашлось в тексте — по доле книги, чтобы не потерять.
            Self.approximate(&incoming, lost: moved.lostHighlights.union(moved.lostInks), relocator: relocator, at: now)

            var place: ReadingLocator?
            if movesPlace, let locator = remove.locator {
                let target = await relocator.point(spine: locator.spineIndex, offset: locator.characterOffset)
                result.placeMoved = true
                result.placeExact = target.exact
                place = ReadingLocator(spineIndex: target.spine, characterOffset: target.offset,
                                       progression: relocator.progression(spine: target.spine, offset: target.offset))
            }
            if dryRun { return result }

            var kept = await store.annotations(for: keepID)
            Self.absorb(incoming, into: &kept)
            try await store.save(kept, for: keepID)
            // Слои чужих заметок (ADR-063) — туда же; тот же слой у обеих сливается.
            if !layers.isEmpty {
                var keptLayers = await store.layers(for: keepID)
                for index in layers.indices {
                    var notes = layers[index].annotations
                    _ = await relocator.relocate(&notes, at: now)
                    layers[index].annotations = notes
                    if let same = keptLayers.firstIndex(where: { $0.id == layers[index].id }) {
                        keptLayers[same].annotations = BookAnnotations.merged(keptLayers[same].annotations, notes)
                    } else {
                        keptLayers.append(layers[index])
                    }
                }
                try await store.saveLayers(keptLayers, for: keepID)
            }
            if let place { await store.updateProgress(bookID: keepID, locator: place) }
        } else if dryRun {
            return result
        }

        // Отзыв и «прочитано» — свежие.
        if (remove.reviewUpdatedAt ?? .distantPast) > (keep.reviewUpdatedAt ?? .distantPast), remove.reviewUpdatedAt != nil {
            await store.applySyncedReview(bookID: keepID, finishedAt: remove.finishedAt, rating: remove.rating,
                                          review: remove.review, at: remove.reviewUpdatedAt ?? Date())
        }
        for collection in await store.collections() where collection.bookIDs.contains(removeID) && !collection.bookIDs.contains(keepID) {
            try await store.setBook(keepID, in: collection.id, member: true)
        }
        await store.adoptRecord(from: removeID, into: keepID)
        await store.delete(remove)
        PaginationCache().removeAll(book: remove.contentHash)
        return result
    }

    /// Цитаты и рукописные заметки, которых в тексте нет, — на место по доле книги.
    static func approximate(_ notes: inout BookAnnotations, lost: Set<UUID>, relocator: TextRelocator, at now: Date) {
        guard !lost.isEmpty else { return }
        for (index, highlight) in notes.highlights.enumerated() where lost.contains(highlight.id) {
            let start = relocator.mapped(highlight.spineIndex, highlight.startOffset)
            let length = max(highlight.endOffset - highlight.startOffset, 0)
            var moved = highlight.relocated(spineIndex: start.spine, startOffset: start.offset, endOffset: start.offset + length)
            moved.modifiedAt = now
            notes.highlights[index] = moved
        }
        for (index, ink) in notes.inks.enumerated() where lost.contains(ink.id) {
            let start = relocator.mapped(ink.spineIndex, ink.startOffset)
            var moved = ink
            moved.endOffset = start.offset + max(ink.endOffset - ink.startOffset, 0)
            moved.startOffset = start.offset
            moved.spineIndex = start.spine
            moved.modifiedAt = now
            notes.inks[index] = moved
        }
    }

    /// Заметки удаляемой — в заметки оставленной. Та же цитата, что уже есть,
    /// не удваивается: у неё объединяются теги, а заметка берётся, если своей нет.
    /// id сохраняются — кроме занятых или удалённых в оставленной.
    static func absorb(_ incoming: BookAnnotations, into kept: inout BookAnnotations) {
        func free(_ id: UUID, _ taken: Set<UUID>) -> UUID {
            taken.contains(id) || kept.deleted[id] != nil ? UUID() : id
        }
        var taken = Set(kept.highlights.map(\.id))
        for highlight in incoming.highlights {
            if let same = kept.highlights.firstIndex(where: {
                $0.overlaps(spineIndex: highlight.spineIndex, start: highlight.startOffset, end: highlight.endOffset)
            }) {
                var existing = kept.highlights[same]
                if !highlight.tags.isEmpty { existing.setTags(existing.tags + highlight.tags) }
                if (existing.note ?? "").isEmpty, let note = highlight.note, !note.isEmpty {
                    existing.note = note
                    existing.modifiedAt = Date()
                }
                kept.highlights[same] = existing
                continue
            }
            let id = free(highlight.id, taken)
            taken.insert(id)
            kept.highlights.append(highlight.relocated(id: id, spineIndex: highlight.spineIndex,
                                                       startOffset: highlight.startOffset, endOffset: highlight.endOffset))
        }
        taken = Set(kept.bookmarks.map(\.id))
        for bookmark in incoming.bookmarks {
            if kept.bookmarks.contains(where: { $0.spineIndex == bookmark.spineIndex && abs($0.characterOffset - bookmark.characterOffset) < 40 }) {
                continue
            }
            let id = free(bookmark.id, taken)
            taken.insert(id)
            // Записи голоса лежат в папке уходящей книги — переезжает только текст (ADR-117).
            kept.bookmarks.append(bookmark.relocated(id: id, spineIndex: bookmark.spineIndex, characterOffset: bookmark.characterOffset,
                                                     elementID: nil, voiceRecordings: false))
        }
        taken = Set(kept.words.map(\.id))
        for word in incoming.words {
            if kept.words.contains(where: { $0.term == word.term && $0.spineIndex == word.spineIndex && $0.characterOffset == word.characterOffset }) {
                continue
            }
            let id = free(word.id, taken)
            taken.insert(id)
            var copy = VocabularyWord(id: id, term: word.term, context: word.context, contextOffset: word.contextOffset,
                                      spineIndex: word.spineIndex, characterOffset: word.characterOffset, language: word.language,
                                      translation: word.translation, card: word.card, createdAt: word.createdAt)
            copy.modifiedAt = word.modifiedAt
            kept.words.append(copy)
        }
        taken = Set(kept.inks.map(\.id))
        for ink in incoming.inks {
            let id = free(ink.id, taken)
            taken.insert(id)
            var copy = InkNote(id: id, spineIndex: ink.spineIndex, startOffset: ink.startOffset, endOffset: ink.endOffset,
                               text: ink.text, placement: ink.placement, drawing: ink.drawing, createdAt: ink.createdAt)
            copy.modifiedAt = ink.modifiedAt
            kept.inks.append(copy)
        }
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
