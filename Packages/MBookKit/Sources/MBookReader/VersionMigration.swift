import Foundation
import MBookDomain
import MBookLibrary
import MBookTypeset

/// Новая версия той же книги (ADR-111): сравнение по абзацам и перенос всего, что
/// держится за смещения, по этому сравнению. Общее у обновления по ссылке
/// (`UpdateCenter`) и у новой версии файлом (`BookVersionUpdater`).
///
/// Порядок для цитаты: по выравниванию абзацев — тот же текст на новом месте; нет —
/// поиск по тексту (`TextRelocator`, ближние главы сначала: главу могли разрезать);
/// нет и там — цитата встаёт туда, где был её текст, и помечается «текст изменён»
/// или «текст удалён» (`Highlight.versionNote`), а не теряется. Закладки, место
/// чтения и рукописные заметки — по выравниванию, и только если прежней главы нет
/// ни в каком виде — прежним поиском по фразе и долей книги.
public struct VersionMigration: Sendable {
    public let comparison: VersionComparison
    let relocator: TextRelocator

    public var diff: VersionDiff { comparison.diff }

    /// Сравнить версии: текст глав без переносов (смещения читателя), заголовки — из
    /// оглавления. Тот же поиск, что ищет цитаты по тексту, — текст глав разбирается
    /// один раз на обе задачи.
    public static func make(old: any BookDocument, oldHash: String, new: any BookDocument, newHash: String) async -> VersionMigration {
        let oldSearch = BookSearchService(document: old, settings: ReaderSettings())
        let newSearch = BookSearchService(document: new, settings: ReaderSettings())
        let oldInput = await inputs(old, search: oldSearch)
        let newInput = await inputs(new, search: newSearch)
        let comparison = VersionComparer.compare(old: oldInput, new: newInput, oldHash: oldHash, newHash: newHash)
        VersionDiffCache.save(comparison.diff)
        let relocator = TextRelocator(
            oldSearch: oldSearch, newSearch: newSearch,
            oldSizes: oldInput.map { ($0.text as NSString).length }, newSizes: newInput.map { ($0.text as NSString).length }
        )
        return VersionMigration(comparison: comparison, relocator: relocator)
    }

    /// Только сводка — для плашки обновления и листа «новая версия»: из кэша по паре
    /// хешей, иначе сравнение.
    public static func diff(old: any BookDocument, oldHash: String, new: any BookDocument, newHash: String) async -> VersionDiff {
        if let cached = VersionDiffCache.load(old: oldHash, new: newHash) { return cached }
        return await make(old: old, oldHash: oldHash, new: new, newHash: newHash).diff
    }

    /// Сводка для книги полки и скачанного файла её новой версии.
    public static func diff(for record: BookRecord, file: URL, store: LibraryStore) async -> VersionDiff? {
        guard let opened = try? await open(file) else { return nil }
        if let cached = VersionDiffCache.load(old: record.contentHash, new: opened.hash) { return cached }
        guard let old = try? await store.open(record) else { return nil }
        return await diff(old: old, oldHash: record.contentHash, new: opened.document, newHash: opened.hash)
    }

    /// Файл новой версии — документ и хеш, как их посчитает `LibraryStore.replaceFile`.
    static func open(_ file: URL) async throws -> (document: any BookDocument, hash: String) {
        let (data, name) = try BookOpener.unpacked(Data(contentsOf: file), name: file.lastPathComponent)
        let format = try BookFormatDetector.detect(url: file.deletingLastPathComponent().appendingPathComponent(name), data: data)
        let (document, _) = try await BookOpener.open(data: data, format: format)
        return (document, LibraryStore.contentHash(of: data))
    }

    static func inputs(_ document: any BookDocument, search: BookSearchService) async -> [VersionChapterInput] {
        var titles: [Int: String] = [:]
        func walk(_ entries: [TOCEntry]) {
            for entry in entries {
                if titles[entry.spineIndex] == nil { titles[entry.spineIndex] = entry.title }
                walk(entry.children)
            }
        }
        walk(document.toc)
        var result: [VersionChapterInput] = []
        for item in document.spine {
            result.append(VersionChapterInput(title: titles[item.index] ?? "", text: await search.chapterText(at: item.index)))
        }
        return result
    }

    // MARK: - Перенос

    /// Что сдвинулось при переносе.
    public struct Moved: Sendable, Equatable {
        public var highlights = 0
        /// Цитаты, чьего текста в новой версии нет: стоят, где он был, с пометкой.
        public var changedHighlights = 0
        public var removedHighlights = 0
        /// Цитаты, которым не нашлось места вовсе (книги без общих глав).
        public var lostHighlights: Set<UUID> = []
        public var bookmarks = 0
        public var words = 0
        public var inks = 0
        public var lostInks: Set<UUID> = []

        public var any: Bool { highlights + changedHighlights + removedHighlights + bookmarks + words + inks > 0 }
    }

    /// Точка (закладка, место чтения) — по выравниванию; `exact: false` — её слово или
    /// абзац исчезли, место ближайшее.
    public func point(spine: Int, offset: Int) async -> (spine: Int, offset: Int, exact: Bool, moved: Bool) {
        if let mapped = comparison.map(spine: spine, offset: offset) {
            return (mapped.spine, mapped.offset, mapped.exact, mapped.spine != spine || mapped.offset != offset)
        }
        return await relocator.point(spine: spine, offset: offset)
    }

    /// Кусок текста (цитата, рукописная заметка) — и что с ним стало.
    func span(text: String, spine: Int, start: Int, end: Int)
        async -> (spine: Int, start: Int, end: Int, status: VersionComparison.SpanStatus)? {
        let mapped = comparison.map(spine: spine, start: start, end: end, text: text)
        switch mapped?.status {
        case .same?, .moved?:
            return mapped.map { ($0.spine, $0.start, $0.end, $0.status) }
        default:
            // По выравниванию текста нет — может, его перенесли в другую главу.
            if let found = await relocator.span(text, spine: spine, start: start, end: end) {
                return (found.spine, found.start, found.end, found.moved ? .moved : .same)
            }
            return mapped.map { ($0.spine, $0.start, $0.end, $0.status) }
        }
    }

    /// Цитаты, закладки, слова словарика и рукописные заметки — на места в новой
    /// версии. id те же, сдвинутые получают свежую `modifiedAt`: синхронизация
    /// видит правку, а не новую запись.
    public func relocate(_ annotations: inout BookAnnotations, at now: Date) async -> Moved {
        var result = Moved()
        for (index, highlight) in annotations.highlights.enumerated() {
            guard let found = await span(text: highlight.text, spine: highlight.spineIndex,
                                         start: highlight.startOffset, end: highlight.endOffset) else {
                result.lostHighlights.insert(highlight.id)
                continue
            }
            let note: HighlightVersionNote? = switch found.status {
            case .same, .moved: nil
            case .changed: .changed
            case .removed: .removed
            }
            guard found.status != .same || highlight.versionNote != nil else { continue }
            var moved = highlight.relocated(spineIndex: found.spine, startOffset: found.start, endOffset: max(found.end, found.start))
            moved.versionNote = note
            moved.modifiedAt = now
            annotations.highlights[index] = moved
            switch note {
            case .changed?: result.changedHighlights += 1
            case .removed?: result.removedHighlights += 1
            case nil: result.highlights += 1
            }
        }
        for (index, bookmark) in annotations.bookmarks.enumerated() {
            let target = await point(spine: bookmark.spineIndex, offset: bookmark.characterOffset)
            guard target.moved else { continue }
            var moved = Bookmark(id: bookmark.id, spineIndex: target.spine, characterOffset: target.offset,
                                 preview: bookmark.preview, note: bookmark.note, createdAt: bookmark.createdAt)
            moved.modifiedAt = now
            annotations.bookmarks[index] = moved
            result.bookmarks += 1
        }
        // Слово словарика — по выравниванию, если там то же слово; иначе по своему предложению.
        for (index, word) in annotations.words.enumerated() {
            var target: (spine: Int, offset: Int, moved: Bool)?
            if let mapped = comparison.map(spine: word.spineIndex, offset: word.characterOffset), mapped.exact {
                target = (mapped.spine, mapped.offset, mapped.spine != word.spineIndex || mapped.offset != word.characterOffset)
            } else {
                target = await relocator.word(word)
            }
            guard let target, target.moved else { continue }
            var moved = VocabularyWord(id: word.id, term: word.term, context: word.context, contextOffset: word.contextOffset,
                                       spineIndex: target.spine, characterOffset: target.offset, language: word.language,
                                       translation: word.translation, card: word.card, createdAt: word.createdAt)
            moved.modifiedAt = now
            annotations.words[index] = moved
            result.words += 1
        }
        // Рукописная заметка держится за свой текст, как цитата (ADR-054); пометки
        // у неё нет — не нашлась по тексту, остаётся на месте и считается.
        for (index, ink) in annotations.inks.enumerated() {
            guard let found = await span(text: ink.text, spine: ink.spineIndex, start: ink.startOffset, end: ink.endOffset),
                  found.status == .same || found.status == .moved else {
                result.lostInks.insert(ink.id)
                continue
            }
            guard found.status == .moved else { continue }
            var moved = ink
            moved.spineIndex = found.spine
            moved.startOffset = found.start
            moved.endOffset = found.end
            moved.modifiedAt = now
            annotations.inks[index] = moved
            result.inks += 1
        }
        return result
    }

    /// Доля книги для места в новой версии.
    public func progression(spine: Int, offset: Int) -> Double {
        relocator.progression(spine: spine, offset: offset)
    }

    /// Текста стало больше: прибавились главы или слова.
    public var grew: Bool { relocator.grew }

    // MARK: - Обновление записи

    /// Обновление по ссылке: файл книги `bookID` заменяется скачанной версией, всё
    /// остальное переносится по сравнению.
    @discardableResult
    public static func update(bookID: UUID, with file: URL, store: LibraryStore) async throws -> Outcome {
        guard let record = await store.book(id: bookID) else { return Outcome() }
        let old = try await store.open(record)
        let opened = try await open(file)
        let migration = await make(old: old, oldHash: record.contentHash, new: opened.document, newHash: opened.hash)
        guard try await store.replaceFile(bookID: bookID, with: file, reopen: migration.grew) != nil else { return Outcome() }
        let outcome = try await migration.migrate(bookID: bookID, previousLocator: record.locator, store: store)
        PaginationCache().removeAll(book: record.contentHash)
        return outcome
    }

    /// Итог для отчёта.
    public struct Outcome: Sendable, Equatable {
        public var moved = Moved()
        /// Место чтения нашлось по своему слову (или не сдвинулось).
        public var placeKept = true
        public var diff: VersionDiff?
    }

    /// Всё, что у книги `bookID` держится за смещения прежней версии, — в новую:
    /// цитаты и прочее, слои чужих заметок, место чтения; сводка «Что изменилось»
    /// ложится к книге. Вызывать после того, как файл книги заменён.
    public func migrate(bookID: UUID, previousLocator: ReadingLocator?, store: LibraryStore, at now: Date = Date()) async throws -> Outcome {
        var outcome = Outcome()
        var annotations = await store.annotations(for: bookID)
        outcome.moved = await relocate(&annotations, at: now)
        if outcome.moved.any { try await store.save(annotations, for: bookID) }
        // Слои чужих заметок (ADR-063) — тем же переносом; в отчёт не идут.
        var layers = await store.layers(for: bookID)
        for index in layers.indices {
            var notes = layers[index].annotations
            _ = await relocate(&notes, at: now)
            layers[index].annotations = notes
        }
        if !layers.isEmpty { try await store.saveLayers(layers, for: bookID) }

        if let locator = previousLocator {
            let target = await point(spine: locator.spineIndex, offset: locator.characterOffset)
            outcome.placeKept = target.exact
            let progression = min(self.progression(spine: target.spine, offset: target.offset), grew ? 0.96 : 1)
            await store.updateProgress(bookID: bookID, locator: ReadingLocator(
                spineIndex: target.spine, characterOffset: target.offset, progression: progression
            ))
        }
        let diff = comparison.diff
        await store.setVersionChanges(diff.stats.significant + diff.stats.minorEdits > 0 ? diff : nil, for: bookID)
        outcome.diff = diff
        return outcome
    }
}
