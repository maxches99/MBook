import Foundation
import MBookDomain
import MBookLibrary
import MBookTypeset

/// Места из одного файла книги — в другом файле той же книги. Общее у обновления
/// новой версией (`BookVersionUpdater`, ADR-048) и у слияния дубликатов
/// (`BookMerger`, ADR-077): смещение, верное для старого файла, в новом указывает
/// не туда, поэтому цитата ищется по своему тексту, закладка и место чтения — по
/// фразе в 80 символов с того места (якорь ADR-004 — глава и смещение, и только
/// текст связывает их между файлами), слово словарика — по своему предложению.
/// Тот же текст на том же месте не трогаем. Не нашлось — по доле книги
/// (`ParallelMapping`), и об этом говорит `exact: false`.
struct TextRelocator: Sendable {
    let oldSearch: BookSearchService
    let newSearch: BookSearchService
    /// Размеры глав — в тех же единицах, что смещения: по ним же и доля книги.
    let oldSizes: [Int]
    let newSizes: [Int]

    var chapters: Int { newSizes.count }

    static func make(old: any BookDocument, new: any BookDocument) async -> TextRelocator {
        let oldSearch = BookSearchService(document: old, settings: ReaderSettings())
        let newSearch = BookSearchService(document: new, settings: ReaderSettings())
        return TextRelocator(
            oldSearch: oldSearch, newSearch: newSearch,
            oldSizes: await sizes(oldSearch, chapters: old.spine.count),
            newSizes: await sizes(newSearch, chapters: new.spine.count)
        )
    }

    /// Текста стало больше: прибавились главы или слова.
    var grew: Bool {
        newSizes.count > oldSizes.count || Double(newSizes.reduce(0, +)) > Double(oldSizes.reduce(0, +)) * 1.02
    }

    func mapped(_ spine: Int, _ offset: Int) -> (spine: Int, offset: Int) {
        ParallelMapping.map(spine: spine, offset: offset, source: oldSizes, target: newSizes)
    }

    /// Тот же текст на том же месте в новом файле.
    func unchanged(_ text: String, spine: Int, offset: Int) async -> Bool {
        guard spine < chapters, !text.isEmpty else { return false }
        let found: String = await newSearch.chapterText(at: spine)
        let chapter = found as NSString
        let length = (text as NSString).length
        guard offset >= 0, offset + length <= chapter.length else { return false }
        return chapter.substring(with: NSRange(location: offset, length: length)) == text
    }

    /// Кусок текста (цитата, якорь рукописной заметки) — по самому тексту.
    /// nil — в новом файле его нет.
    func span(_ text: String, spine: Int, start: Int, end: Int) async -> (spine: Int, start: Int, end: Int, moved: Bool)? {
        if await unchanged(text, spine: spine, offset: start) { return (spine, start, end, false) }
        let near = mapped(spine, start).spine
        guard let hit = await BookMerger.locate(text: text, near: near, in: newSearch, chapters: chapters) else { return nil }
        let length = (text as NSString).length
        return (hit.spine, hit.offset, hit.offset + max(length, hit.length), true)
    }

    /// Точка (закладка, место чтения) — по фразе с этого места; `exact: false` —
    /// фразы в новом файле нет, место взято по доле книги.
    func point(spine: Int, offset: Int) async -> (spine: Int, offset: Int, exact: Bool, moved: Bool) {
        let snippet = await snippet(spine: spine, offset: offset)
        if await unchanged(snippet, spine: spine, offset: offset) { return (spine, offset, true, false) }
        if let hit = await BookMerger.locate(text: snippet, near: mapped(spine, offset).spine, in: newSearch, chapters: chapters) {
            return (hit.spine, hit.offset, true, true)
        }
        let target = mapped(spine, offset)
        return (target.spine, target.offset, false, true)
    }

    /// Слово словарика — по своему предложению, потом по самому слову; nil — не нашлось.
    func word(_ word: VocabularyWord) async -> (spine: Int, offset: Int, moved: Bool)? {
        if await unchanged(word.term, spine: word.spineIndex, offset: word.characterOffset) {
            return (word.spineIndex, word.characterOffset, false)
        }
        let near = mapped(word.spineIndex, word.characterOffset).spine
        if let hit = await BookMerger.locate(text: word.context, near: near, in: newSearch, chapters: chapters) {
            return (hit.spine, hit.offset + (word.contextOffset ?? 0), true)
        }
        if let hit = await BookMerger.locate(text: word.term, near: near, in: newSearch, chapters: chapters) {
            return (hit.spine, hit.offset, true)
        }
        return nil
    }

    /// Доля книги для места в новом файле.
    func progression(spine: Int, offset: Int) -> Double {
        let total = max(newSizes.reduce(0, +), 1)
        let before = newSizes.prefix(spine).reduce(0, +)
        return min(Double(before + offset) / Double(total), 1)
    }

    /// Фраза с места в старом файле — чтобы найти это место в новом.
    func snippet(spine: Int, offset: Int) async -> String {
        let text: String = await oldSearch.chapterText(at: spine)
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

extension TextRelocator {
    /// Что сдвинулось при переносе заметок книги.
    struct Moved: Sendable {
        var highlights = 0
        /// Цитаты, которых в новом тексте нет: остались на прежних смещениях.
        var lostHighlights: Set<UUID> = []
        var bookmarks = 0
        var words = 0
        var inks = 0
        var lostInks: Set<UUID> = []

        var any: Bool { highlights + bookmarks + words + inks > 0 }
    }

    /// Цитаты, закладки, слова словарика и рукописные заметки — на места в новом
    /// файле. id те же, а сдвинутые получают свежую `modifiedAt`: синхронизация
    /// видит правку, а не новую запись.
    func relocate(_ annotations: inout BookAnnotations, at now: Date) async -> Moved {
        var result = Moved()
        for (index, highlight) in annotations.highlights.enumerated() {
            guard let found = await span(highlight.text, spine: highlight.spineIndex,
                                         start: highlight.startOffset, end: highlight.endOffset) else {
                result.lostHighlights.insert(highlight.id)
                continue
            }
            guard found.moved else { continue }
            var moved = highlight.relocated(spineIndex: found.spine, startOffset: found.start, endOffset: found.end)
            moved.modifiedAt = now
            annotations.highlights[index] = moved
            result.highlights += 1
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
        // Слова словарика — по своему предложению: карточки и повторения при них.
        for (index, word) in annotations.words.enumerated() {
            guard let target = await self.word(word), target.moved else { continue }
            var moved = VocabularyWord(id: word.id, term: word.term, context: word.context, contextOffset: word.contextOffset,
                                       spineIndex: target.spine, characterOffset: target.offset, language: word.language,
                                       translation: word.translation, card: word.card, createdAt: word.createdAt)
            moved.modifiedAt = now
            annotations.words[index] = moved
            result.words += 1
        }
        // Рукописная заметка держится за свой текст, как цитата (ADR-054).
        for (index, ink) in annotations.inks.enumerated() {
            guard let found = await span(ink.text, spine: ink.spineIndex, start: ink.startOffset, end: ink.endOffset) else {
                result.lostInks.insert(ink.id)
                continue
            }
            guard found.moved else { continue }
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
}
