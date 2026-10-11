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
/// Перенос мест — `TextRelocator`: цитата по своему тексту, закладка и место
/// чтения — по фразе, на которой остановились, и только если её нет — по доле книги.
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
        let relocator = await TextRelocator.make(old: try await store.open(existing), new: try await store.open(incoming))

        // Текст прибавился — книга снова «читаю»; другая редакция — «прочитано» остаётся.
        let reopen = relocator.grew
        let file = await store.fileURL(for: incoming)
        guard try await store.replaceFile(bookID: existingID, with: file, reopen: reopen) != nil else { return Result() }
        var result = Result()

        let now = Date()
        var annotations = await store.annotations(for: existingID)
        let moved = await relocator.relocate(&annotations, at: now)
        result.movedHighlights = moved.highlights
        result.lostHighlights = moved.lostHighlights.count
        result.movedBookmarks = moved.bookmarks
        // Заметки, сделанные уже в новой копии (её читали, пока она стояла рядом), —
        // файл у прежней теперь тот же, смещения верны как есть (ADR-077).
        let incomingNotes = await store.annotations(for: incomingID)
        let ownNotes = !(incomingNotes.highlights.isEmpty && incomingNotes.bookmarks.isEmpty
            && incomingNotes.words.isEmpty && incomingNotes.inks.isEmpty)
        if ownNotes { BookMerger.absorb(incomingNotes, into: &annotations) }
        if moved.any || ownNotes { try await store.save(annotations, for: existingID) }
        // Слои чужих заметок (ADR-063) — те же места, тот же поиск по тексту; в отчёт не идут.
        var layers = await store.layers(for: existingID)
        for index in layers.indices {
            var notes = layers[index].annotations
            _ = await relocator.relocate(&notes, at: now)
            layers[index].annotations = notes
        }
        if !layers.isEmpty { try await store.saveLayers(layers, for: existingID) }

        // Место чтения — по фразе, на которой остановились; в новой копии читали
        // дальше — её место, оно уже в этом файле.
        if let locator = incoming.locator, incoming.progression > existing.progression + 0.001 {
            await store.updateProgress(bookID: existingID, locator: locator)
        } else if let locator = existing.locator {
            let target = await relocator.point(spine: locator.spineIndex, offset: locator.characterOffset)
            result.placeKept = target.exact
            let progression = min(relocator.progression(spine: target.spine, offset: target.offset), reopen ? 0.96 : 1)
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
        await store.adoptRecord(from: incomingID, into: existingID)
        await store.delete(incoming)
        PaginationCache().removeAll(book: incoming.contentHash)
        PaginationCache().removeAll(book: existing.contentHash)
        return result
    }
}
