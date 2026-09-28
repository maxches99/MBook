import Foundation
import MBookDomain
import MBookFormatFB2
import MBookTypeset

/// Перенос сохранённых мест в новую нарезку FB2 на главы (ADR-061). Раньше глава
/// была секцией верхнего уровня; теперь большая секция режется на вложенные, и
/// «глава 2, смещение 500 000» становится «глава 71, смещение 3 200». Текст старой
/// главы — это ровно тексты её новых кусков подряд, поэтому перенос — арифметика:
/// из смещения вычитается начало куска. Начала ищутся по тексту, а не складываются
/// длинами, — если где-то на стыке окажется лишний перевод строки, место не уедет.
struct SpineUpgrade: Sendable {
    /// Старая глава → начала её кусков в её тексте и номер первого куска.
    private var starts: [Int: (first: Int, offsets: [Int], lengths: [Int])] = [:]

    /// Начала кусков для старых глав `chapters` (только тех, где что-то сохранено:
    /// текст главы — это сборка строки, на толстой книге сотни миллисекунд).
    static func build(legacy: FB2Document, current: FB2Document, chapters: Set<Int>) async -> SpineUpgrade {
        var result = SpineUpgrade()
        let oldText = BookSearchService(document: legacy, settings: ReaderSettings())
        let newText = BookSearchService(document: current, settings: ReaderSettings())
        for chapter in chapters.sorted() where current.legacyChapters.indices.contains(chapter) {
            let pieces = current.legacyChapters[chapter]
            guard pieces.count > 1 else {
                result.starts[chapter] = (pieces.lowerBound, [0], [.max])
                continue
            }
            let wholeText: String = await oldText.chapterText(at: chapter)
            let whole = wholeText as NSString
            var offsets: [Int] = []
            var lengths: [Int] = []
            var cursor = 0
            for piece in pieces {
                let pieceText: String = await newText.chapterText(at: piece)
                let text = pieceText as NSString
                let probe = text.substring(to: min(text.length, 64))
                var start = cursor
                if !probe.isEmpty, cursor < whole.length {
                    let found = whole.range(of: probe, options: .literal,
                                            range: NSRange(location: cursor, length: whole.length - cursor))
                    if found.location != NSNotFound { start = found.location }
                }
                offsets.append(start)
                lengths.append(text.length)
                cursor = start + text.length
            }
            result.starts[chapter] = (pieces.lowerBound, offsets, lengths)
        }
        return result
    }

    /// Место в старой нарезке → место в новой. Глава, которой нет в таблице, не
    /// резалась — у неё меняется только номер.
    func map(spine: Int, offset: Int, legacyChapters: [Range<Int>]) -> (spine: Int, offset: Int) {
        guard legacyChapters.indices.contains(spine) else { return (spine, offset) }
        guard let entry = starts[spine] else { return (legacyChapters[spine].lowerBound, offset) }
        let piece = max(0, (entry.offsets.lastIndex { $0 <= offset }) ?? 0)
        let local = min(max(0, offset - entry.offsets[piece]), entry.lengths[piece])
        return (entry.first + piece, local)
    }

    /// Все места книги: позиция чтения, закладки, цитаты, словарик, рукописные заметки.
    static func chapters(in annotations: BookAnnotations, locator: ReadingLocator?) -> Set<Int> {
        var result = Set(annotations.bookmarks.map(\.spineIndex))
        result.formUnion(annotations.highlights.map(\.spineIndex))
        result.formUnion(annotations.words.map(\.spineIndex))
        result.formUnion(annotations.inks.map(\.spineIndex))
        if let locator { result.insert(locator.spineIndex) }
        return result
    }

    func apply(to annotations: BookAnnotations, legacyChapters: [Range<Int>]) -> BookAnnotations {
        func place(_ spine: Int, _ offset: Int) -> (spine: Int, offset: Int) {
            map(spine: spine, offset: offset, legacyChapters: legacyChapters)
        }
        /// Конец диапазона — в том же куске, что начало: цитата через стык кусков
        /// обрезается по концу куска (такие стыки — между главами романа).
        func range(_ spine: Int, _ start: Int, _ end: Int) -> (spine: Int, start: Int, end: Int) {
            let from = place(spine, start)
            let to = place(spine, max(start, end - 1))
            let local = to.spine == from.spine ? to.offset + 1 : Int.max
            let limit = starts[spine].map { $0.lengths[from.spine - $0.first] } ?? Int.max
            return (from.spine, from.offset, max(from.offset, min(local, limit)))
        }
        var result = annotations
        result.bookmarks = annotations.bookmarks.map { mark in
            let moved = place(mark.spineIndex, mark.characterOffset)
            var copy = Bookmark(id: mark.id, spineIndex: moved.spine, characterOffset: moved.offset, elementID: mark.elementID,
                                preview: mark.preview, note: mark.note, createdAt: mark.createdAt)
            copy.modifiedAt = mark.modifiedAt
            return copy
        }
        result.highlights = annotations.highlights.map { highlight in
            let moved = range(highlight.spineIndex, highlight.startOffset, highlight.endOffset)
            var copy = Highlight(id: highlight.id, spineIndex: moved.spine, startOffset: moved.start, endOffset: moved.end,
                                 text: highlight.text, color: highlight.color, note: highlight.note, createdAt: highlight.createdAt)
            copy.modifiedAt = highlight.modifiedAt
            return copy
        }
        result.words = annotations.words.map { word in
            let moved = place(word.spineIndex, word.characterOffset)
            var copy = VocabularyWord(id: word.id, term: word.term, context: word.context, contextOffset: word.contextOffset,
                                      spineIndex: moved.spine, characterOffset: moved.offset, language: word.language,
                                      translation: word.translation, card: word.card, createdAt: word.createdAt)
            copy.modifiedAt = word.modifiedAt
            return copy
        }
        result.inks = annotations.inks.map { ink in
            var copy = ink
            let moved = range(ink.spineIndex, ink.startOffset, ink.endOffset)
            copy.spineIndex = moved.spine
            copy.startOffset = moved.start
            copy.endOffset = moved.end
            return copy
        }
        return result
    }
}
