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
/// Перенос мест — `VersionMigration` (ADR-111): по выравниванию абзацев двух
/// версий, цитата — с проверкой своего текста и поиском по нему.
public struct BookVersionUpdater: Sendable {
    public struct Result: Sendable, Equatable {
        public var movedHighlights = 0
        /// Цитаты, которым не нашлось места вовсе: остались на прежних смещениях.
        public var lostHighlights = 0
        /// Цитаты, чьего текста в новой версии нет (ADR-111): стоят, где он был, с пометкой.
        public var changedHighlights = 0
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
        // Сравнение по абзацам (ADR-111): по нему переносятся цитаты, закладки и место,
        // и оно же остаётся у книги сводкой «Что изменилось».
        let migration = await VersionMigration.make(
            old: try await store.open(existing), oldHash: existing.contentHash,
            new: try await store.open(incoming), newHash: incoming.contentHash
        )

        // Текст прибавился — книга снова «читаю»; другая редакция — «прочитано» остаётся.
        let reopen = migration.grew
        let file = await store.fileURL(for: incoming)
        guard try await store.replaceFile(bookID: existingID, with: file, reopen: reopen) != nil else { return Result() }
        var result = Result()

        // Место чтения — по своему слову; в новой копии читали дальше — её место, оно
        // уже в этом файле.
        let readFurther = incoming.locator != nil && incoming.progression > existing.progression + 0.001
        let outcome = try await migration.migrate(bookID: existingID, previousLocator: readFurther ? nil : existing.locator, store: store)
        result.movedHighlights = outcome.moved.highlights
        result.changedHighlights = outcome.moved.changedHighlights + outcome.moved.removedHighlights
        result.lostHighlights = outcome.moved.lostHighlights.count
        result.movedBookmarks = outcome.moved.bookmarks
        result.placeKept = outcome.placeKept
        if readFurther, let locator = incoming.locator { await store.updateProgress(bookID: existingID, locator: locator) }

        // Заметки, сделанные уже в новой копии (её читали, пока она стояла рядом), —
        // файл у прежней теперь тот же, смещения верны как есть (ADR-077).
        let incomingNotes = await store.annotations(for: incomingID)
        if !(incomingNotes.highlights.isEmpty && incomingNotes.bookmarks.isEmpty && incomingNotes.words.isEmpty && incomingNotes.inks.isEmpty) {
            var annotations = await store.annotations(for: existingID)
            BookMerger.absorb(incomingNotes, into: &annotations)
            try await store.save(annotations, for: existingID)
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
