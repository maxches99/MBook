import Foundation
import MBookDomain
import MBookFormats
import MBookTypeset
import PDFKit

/// Текст книги подряд в смещениях читателя (ADR-004): главы одна за другой.
struct BookText: Sendable {
    let units: [UInt16]
    let starts: [Int]
    let lengths: [Int]
    /// Страница PDF → её начало в тексте (по якорям `pdf-page-N`, у вёрстки PDF).
    let pageStarts: [Int: Int]

    static func make(_ document: any BookDocument) async -> BookText {
        let search = BookSearchService(document: document, settings: ReaderSettings())
        var units: [UInt16] = []
        var starts: [Int] = []
        var lengths: [Int] = []
        var pages: [Int: Int] = [:]
        let reflow = document is PDFReflowDocument || (document as? CleanedDocument)?.base is PDFReflowDocument
        for index in document.spine.indices {
            starts.append(units.count)
            let text: String
            if reflow {
                let chapter = await search.chapterAnchors(at: index)
                text = chapter.text
                for (anchor, offset) in chapter.anchors {
                    if let page = ReflowBook.page(ofAnchor: anchor), pages[page] == nil { pages[page] = units.count + offset }
                }
            } else {
                text = await search.chapterText(at: index)
            }
            let chapter = Array(text.utf16)
            lengths.append(chapter.count)
            units += chapter
        }
        return BookText(units: units, starts: starts, lengths: lengths, pageStarts: pages)
    }

    var total: Int { units.count }

    func global(spine: Int, offset: Int) -> Int {
        guard starts.indices.contains(spine) else { return spine < 0 ? 0 : total }
        return starts[spine] + min(max(offset, 0), lengths[spine])
    }

    func local(_ global: Int) -> (spine: Int, offset: Int) {
        guard !starts.isEmpty else { return (0, 0) }
        let position = min(max(global, 0), total)
        let spine = (starts.lastIndex { $0 <= position }) ?? 0
        return (spine, position - starts[spine])
    }

    /// Начало страницы PDF: её якорь, а нет — ближайшей следующей.
    func start(ofPage page: Int) -> Int {
        if let exact = pageStarts[page] { return exact }
        return pageStarts.filter { $0.key > page }.min { $0.key < $1.key }?.value ?? total
    }

    /// Страница PDF, на которой лежит место текста.
    func page(at global: Int) -> Int {
        pageStarts.filter { $0.value <= global }.max { $0.value != $1.value ? $0.value < $1.value : $0.key < $1.key }?.key ?? 0
    }

    /// Кусок текста около места: точно, а нет — по первым 24 знакам.
    func find(_ text: String, near position: Int, before: Int = 400, after: Int = 30_000) -> Int? {
        let needle = Array(text.utf16)
        guard !needle.isEmpty else { return nil }
        for probe in [needle, Array(needle.prefix(24))] where probe.count >= min(needle.count, 6) {
            let from = max(0, position - before)
            let to = min(total - probe.count, position + after)
            guard from <= to else { continue }
            var index = from
            while index <= to {
                if units[index] == probe[0], Array(units[index..<(index + probe.count)]) == probe { return index }
                index += 1
            }
        }
        return nil
    }
}

/// Перенос мест между состояниями слоя текста (ADR-109). Три случая:
/// - текст → текст (чистка включена, выключена, другая; вёрстка PDF пересобрана): тексты
///   почти одинаковы, места переходят по `TextOffsetMap` — до знака;
/// - страницы PDF → вёрстка: начало страницы — её якорь; цитата и слово ищутся своим текстом
///   от начала страницы;
/// - вёрстка → страницы: страница — по последнему якорю до места; цитата ищется в тексте
///   страницы (своём или распознанном).
struct TextLayerRelocation {
    enum Mode {
        case text(old: BookText, new: BookText, alignment: TextOffsetMap)
        case toReflow(new: BookText)
        case toPages(old: BookText, pageCount: Int, pageText: @Sendable (Int) -> String)
        case same
    }

    let mode: Mode
    let newSizes: [Int]

    static func make(old: any BookDocument, new: any BookDocument, pdfData: Data?, hash: String) async -> TextLayerRelocation {
        let oldPages = old is PDFBookDocument
        let newPages = new is PDFBookDocument
        switch (oldPages, newPages) {
        case (true, true):
            return TextLayerRelocation(mode: .same, newSizes: new.spine.map(\.characterCount))
        case (true, false):
            let text = await BookText.make(new)
            return TextLayerRelocation(mode: .toReflow(new: text), newSizes: text.lengths)
        case (false, true):
            let text = await BookText.make(old)
            let pdf = LockedPDF(pdfData.flatMap(PDFDocument.init(data:)))
            let pageText: @Sendable (Int) -> String = { page in
                let native = pdf.text(of: page)
                if PDFTextExtractor.hasText(native) { return native ?? "" }
                return ScanTextHook.shared.text(hash: hash, index: page) ?? ""
            }
            return TextLayerRelocation(mode: .toPages(old: text, pageCount: new.spine.count, pageText: pageText),
                                       newSizes: new.spine.map(\.characterCount))
        case (false, false):
            let oldText = await BookText.make(old)
            let newText = await BookText.make(new)
            let alignment = TextOffsetMap(old: oldText.units, new: newText.units)
            return TextLayerRelocation(mode: .text(old: oldText, new: newText, alignment: alignment), newSizes: newText.lengths)
        }
    }

    /// Точка; `text` — что должно стоять с этого места (цитата, слово), для поиска между режимами.
    func point(spine: Int, offset: Int, text: String? = nil) -> (spine: Int, offset: Int) {
        switch mode {
        case .same:
            return (spine, offset)
        case let .text(old, new, alignment):
            return new.local(alignment.map(old.global(spine: spine, offset: offset)))
        case let .toReflow(new):
            let start = new.start(ofPage: spine)
            if let text, let found = new.find(text, near: start) { return new.local(found) }
            return new.local(start)
        case let .toPages(old, pageCount, pageText):
            let global = old.global(spine: spine, offset: offset)
            let page = min(old.page(at: global), max(pageCount - 1, 0))
            guard let text, !text.isEmpty else { return (page, 0) }
            // Цитата могла начаться на этой странице или перейти на следующую.
            for candidate in [page, page + 1] where candidate < pageCount {
                let content = pageText(candidate) as NSString
                var found = content.range(of: text)
                if found.location == NSNotFound, text.count > 24 { found = content.range(of: String(text.prefix(24))) }
                if found.location != NSNotFound { return (candidate, found.location) }
            }
            return (page, 0)
        }
    }

    func range(spine: Int, start: Int, end: Int, text: String?) -> (spine: Int, start: Int, end: Int) {
        let from = point(spine: spine, offset: start, text: text)
        switch mode {
        case .same:
            return (spine, start, end)
        case .text:
            let to = point(spine: spine, offset: max(start, end - 1))
            if to.spine != from.spine {
                return (from.spine, from.offset, max(from.offset, newSizes.indices.contains(from.spine) ? newSizes[from.spine] : from.offset))
            }
            return (from.spine, from.offset, max(from.offset, to.offset + 1))
        case .toReflow, .toPages:
            let length = text.map { ($0 as NSString).length } ?? max(end - start, 0)
            return (from.spine, from.offset, from.offset + length)
        }
    }

    func locator(_ old: ReadingLocator?) -> ReadingLocator? {
        guard let old else { return nil }
        let place = point(spine: old.spineIndex, offset: old.characterOffset)
        let progression: Double
        switch mode {
        case .toPages(_, let count, _):
            progression = Double(place.spine + 1) / Double(max(count, 1))
        default:
            let total = max(newSizes.reduce(0, +), 1)
            progression = min(max(Double(newSizes.prefix(place.spine).reduce(0, +) + place.offset) / Double(total), 0), 1)
        }
        // Якорь элемента в другом тексте ничего не значит — место по смещению.
        return ReadingLocator(spineIndex: place.spine, characterOffset: place.offset, elementID: nil,
                              progression: progression, normalizerVersion: old.normalizerVersion)
    }

    func apply(to annotations: BookAnnotations) -> BookAnnotations {
        var result = annotations
        for (index, mark) in annotations.bookmarks.enumerated() {
            let moved = point(spine: mark.spineIndex, offset: mark.characterOffset)
            var copy = Bookmark(id: mark.id, spineIndex: moved.spine, characterOffset: moved.offset, elementID: nil,
                                preview: mark.preview, note: mark.note, createdAt: mark.createdAt)
            copy.modifiedAt = mark.modifiedAt
            result.bookmarks[index] = copy
        }
        for (index, highlight) in annotations.highlights.enumerated() {
            let moved = range(spine: highlight.spineIndex, start: highlight.startOffset, end: highlight.endOffset, text: highlight.text)
            result.highlights[index] = highlight.relocated(spineIndex: moved.spine, startOffset: moved.start, endOffset: moved.end)
        }
        for (index, word) in annotations.words.enumerated() {
            let moved = point(spine: word.spineIndex, offset: word.characterOffset, text: word.term)
            var copy = VocabularyWord(id: word.id, term: word.term, context: word.context, contextOffset: word.contextOffset,
                                      spineIndex: moved.spine, characterOffset: moved.offset, language: word.language,
                                      translation: word.translation, card: word.card, createdAt: word.createdAt)
            copy.modifiedAt = word.modifiedAt
            result.words[index] = copy
        }
        for (index, ink) in annotations.inks.enumerated() {
            let moved = range(spine: ink.spineIndex, start: ink.startOffset, end: ink.endOffset, text: nil)
            result.inks[index].spineIndex = moved.spine
            result.inks[index].startOffset = moved.start
            result.inks[index].endOffset = moved.end
        }
        return result
    }
}

/// PDFKit не рассчитан на обращения из разных потоков — документ под замком.
final class LockedPDF: @unchecked Sendable {
    private let document: PDFDocument?
    private let lock = NSLock()

    init(_ document: PDFDocument?) {
        self.document = document
    }

    func text(of page: Int) -> String? {
        lock.withLock { document?.page(at: page)?.string }
    }
}
