import Foundation
import MBookDomain
import MBookLibrary
import MBookTypeset

/// Новая версия книги, добавленная файлом (ADR-048): её файл становится файлом
/// прежней книги, а сама она уходит с полки. Как у обновления по ссылке
/// (`LibraryStore.replaceFile`), id остаётся прежним — вместе с ним остаются
/// статистика, словарик, коллекции, оценка, отзыв и связи с переводом и
/// аудиоверсией. А вот места в тексте проверяются заново: главы могли
/// переписать, и смещение, верное для старого файла, в новом указывает не туда.
/// Цитата и закладка ищутся по своему тексту, место чтения — по фразе, на
/// которой остановились, и только если её нет — по доле книги, как в `BookMerger`.
public struct BookVersionUpdater: Sendable {
    public struct Result: Sendable, Equatable {
        public var movedHighlights = 0
        /// Цитаты, которых в новом тексте не нашлось: остались на прежних смещениях.
        public var lostHighlights = 0
        public var movedBookmarks = 0
        /// Место чтения нашлось по тексту (или не сдвинулось).
        public var placeKept = true
    }

    private let store: LibraryStore

    public init(store: LibraryStore) {
        self.store = store
    }

    /// Обновить `existingID` файлом книги `incomingID`; вторая удаляется.
    @discardableResult
    public func update(_ existingID: UUID, with incomingID: UUID) async throws -> Result {
        guard let existing = await store.book(id: existingID), let incoming = await store.book(id: incomingID) else { return Result() }
        let oldDocument = try await store.open(existing)
        let newDocument = try await store.open(incoming)
        let oldSearch = BookSearchService(document: oldDocument, settings: ReaderSettings())
        let newSearch = BookSearchService(document: newDocument, settings: ReaderSettings())
        // Размеры глав — в тех же единицах, что смещения: по ним же и доля книги.
        let oldSizes = await Self.sizes(oldSearch, chapters: oldDocument.spine.count)
        let newSizes = await Self.sizes(newSearch, chapters: newDocument.spine.count)
        let chapters = newSizes.count

        // Текст прибавился — книга снова «читаю»; другая редакция — «прочитано» остаётся.
        let reopen = newSizes.count > oldSizes.count || Double(newSizes.reduce(0, +)) > Double(oldSizes.reduce(0, +)) * 1.02
        let file = await store.fileURL(for: incoming)
        guard try await store.replaceFile(bookID: existingID, with: file, reopen: reopen) != nil else { return Result() }
        var result = Result()

        func mapped(_ spine: Int, _ offset: Int) -> (spine: Int, offset: Int) {
            ParallelMapping.map(spine: spine, offset: offset, source: oldSizes, target: newSizes)
        }

        /// Тот же текст на том же месте — ничего не трогаем.
        func unchanged(_ text: String, spine: Int, offset: Int) async -> Bool {
            guard spine < chapters, !text.isEmpty else { return false }
            let found: String = await newSearch.chapterText(at: spine)
            let chapter = found as NSString
            let length = (text as NSString).length
            guard offset >= 0, offset + length <= chapter.length else { return false }
            return chapter.substring(with: NSRange(location: offset, length: length)) == text
        }

        let now = Date()
        /// Цитаты и закладки на новых местах; `count: false` — слои чужих заметок, в отчёт не идут.
        func relocate(_ annotations: inout BookAnnotations, count: Bool) async {
            for (index, highlight) in annotations.highlights.enumerated() {
                if await unchanged(highlight.text, spine: highlight.spineIndex, offset: highlight.startOffset) { continue }
                guard let found = await BookMerger.locate(highlight, near: mapped(highlight.spineIndex, highlight.startOffset).spine,
                                                          in: newSearch, chapters: chapters) else {
                    if count { result.lostHighlights += 1 }
                    continue
                }
                // Тот же id: синхронизация видит ту же цитату, свежая правка побеждает.
                var moved = Highlight(id: highlight.id, spineIndex: found.spine, startOffset: found.start, endOffset: found.end,
                                      text: highlight.text, color: highlight.color, note: highlight.note, createdAt: highlight.createdAt)
                moved.modifiedAt = now
                annotations.highlights[index] = moved
                if count { result.movedHighlights += 1 }
            }
            for (index, bookmark) in annotations.bookmarks.enumerated() {
                let snippet = await Self.snippet(in: oldSearch, spine: bookmark.spineIndex, offset: bookmark.characterOffset)
                if await unchanged(snippet, spine: bookmark.spineIndex, offset: bookmark.characterOffset) { continue }
                let target: (spine: Int, offset: Int)
                if let hit = await BookMerger.locate(text: snippet, near: mapped(bookmark.spineIndex, bookmark.characterOffset).spine,
                                                     in: newSearch, chapters: chapters) {
                    target = (hit.spine, hit.offset)
                } else {
                    target = mapped(bookmark.spineIndex, bookmark.characterOffset)
                }
                var moved = Bookmark(id: bookmark.id, spineIndex: target.spine, characterOffset: target.offset,
                                     preview: bookmark.preview, note: bookmark.note, createdAt: bookmark.createdAt)
                moved.modifiedAt = now
                annotations.bookmarks[index] = moved
                if count { result.movedBookmarks += 1 }
            }
        }
        var annotations = await store.annotations(for: existingID)
        await relocate(&annotations, count: true)
        // Слои чужих заметок (ADR-063) — те же места, тот же поиск по тексту.
        var layers = await store.layers(for: existingID)
        for index in layers.indices {
            var notes = layers[index].annotations
            await relocate(&notes, count: false)
            layers[index].annotations = notes
        }
        if !layers.isEmpty { try await store.saveLayers(layers, for: existingID) }
        // Слова словарика — по своему предложению: карточки и повторения при них.
        var movedWords = 0
        for (index, word) in annotations.words.enumerated() {
            if await unchanged(word.term, spine: word.spineIndex, offset: word.characterOffset) { continue }
            let near = mapped(word.spineIndex, word.characterOffset).spine
            let target: (spine: Int, offset: Int)
            if let hit = await BookMerger.locate(text: word.context, near: near, in: newSearch, chapters: chapters) {
                target = (hit.spine, hit.offset + (word.contextOffset ?? 0))
            } else if let hit = await BookMerger.locate(text: word.term, near: near, in: newSearch, chapters: chapters) {
                target = (hit.spine, hit.offset)
            } else {
                continue
            }
            var moved = VocabularyWord(id: word.id, term: word.term, context: word.context, contextOffset: word.contextOffset,
                                       spineIndex: target.spine, characterOffset: target.offset, language: word.language,
                                       translation: word.translation, card: word.card, createdAt: word.createdAt)
            moved.modifiedAt = now
            annotations.words[index] = moved
            movedWords += 1
        }
        if result.movedHighlights + result.movedBookmarks + movedWords > 0 { try await store.save(annotations, for: existingID) }

        // Место чтения — по фразе, на которой остановились.
        if let locator = existing.locator {
            let snippet = await Self.snippet(in: oldSearch, spine: locator.spineIndex, offset: locator.characterOffset)
            var target = (spine: locator.spineIndex, offset: locator.characterOffset)
            if !(await unchanged(snippet, spine: locator.spineIndex, offset: locator.characterOffset)) {
                if let hit = await BookMerger.locate(text: snippet, near: mapped(locator.spineIndex, locator.characterOffset).spine,
                                                     in: newSearch, chapters: chapters) {
                    target = (hit.spine, hit.offset)
                } else {
                    target = mapped(locator.spineIndex, locator.characterOffset)
                    result.placeKept = false
                }
            }
            let total = max(newSizes.reduce(0, +), 1)
            let before = newSizes.prefix(target.spine).reduce(0, +)
            let progression = min(Double(before + target.offset) / Double(total), reopen ? 0.96 : 1)
            await store.updateProgress(bookID: existingID, locator: ReadingLocator(
                spineIndex: target.spine, characterOffset: target.offset, progression: progression
            ))
        }

        // Источник — откуда пришла новая версия: оттуда же придёт следующая.
        if let source = incoming.sourceURL { await store.setSource(bookID: existingID, url: source) }
        if let chapters = incoming.sourceChapters { await store.setSourceChapters(bookID: existingID, count: chapters) }
        for collection in await store.collections() where collection.bookIDs.contains(incomingID) && !collection.bookIDs.contains(existingID) {
            try await store.setBook(existingID, in: collection.id, member: true)
        }
        await store.delete(incoming)
        PaginationCache().removeAll(book: incoming.contentHash)
        PaginationCache().removeAll(book: existing.contentHash)
        return result
    }

    /// Фраза с места в книге — чтобы найти это место в другом файле.
    static func snippet(in search: BookSearchService, spine: Int, offset: Int) async -> String {
        let text: String = await search.chapterText(at: spine)
        let chapter = text as NSString
        guard offset >= 0, offset < chapter.length else { return "" }
        let length = min(80, chapter.length - offset)
        return chapter.substring(with: NSRange(location: offset, length: length))
    }

    static func sizes(_ search: BookSearchService, chapters: Int) async -> [Int] {
        var sizes: [Int] = []
        for index in 0..<chapters {
            let text: String = await search.chapterText(at: index)
            sizes.append((text as NSString).length)
        }
        return sizes
    }
}
