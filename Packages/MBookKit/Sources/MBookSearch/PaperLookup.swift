import Foundation
import MBookDomain
import MBookLibrary
import MBookOCR

/// Поиск места по бумажной странице (ADR-097): кандидаты — из полнотекстового индекса
/// библиотеки (ADR-051), решение — `PaperMatcher`. У открытой книги, которой ещё нет
/// в индексе целиком, текст глав читается напрямую: индексировать её на ходу нельзя —
/// фоновая сверка индекса может как раз писать ту же книгу.
public struct PaperLookup: Sendable {
    public let index: LibraryTextIndex
    public let ocr: OCRPageStore

    public init(index: LibraryTextIndex = LibraryTextIndex(), ocr: OCRPageStore = .shared) {
        self.index = index
        self.ocr = ocr
    }

    /// По всей библиотеке (`bookID == nil`) или в одной книге — только по индексу.
    public func find(_ fragment: PaperFragment, bookID: UUID? = nil) async -> [PaperMatch] {
        guard fragment.isUsable else { return [] }
        let passages = await index.paperPassages(stems: fragment.queryStems(), bookID: bookID)
        return PaperMatcher.rank(fragment, in: passages)
    }

    /// Книга в индексе целиком и в той же версии, что на полке.
    public func isIndexed(_ record: BookRecord) async -> Bool {
        guard let state = await index.state(of: record.id) else { return false }
        let key = LibraryIndexer.indexKey(record, ocrStamp: LibraryIndexer.ocrStamp(for: record, in: ocr))
        return state.status == .done && state.contentHash == key && state.version == LibraryTextIndex.extractorVersion
    }

    /// В открытой книге: из индекса, если она там есть, иначе — по тексту глав.
    public func find(_ fragment: PaperFragment, record: BookRecord, document: any BookDocument) async -> [PaperMatch] {
        guard fragment.isUsable else { return [] }
        if await isIndexed(record) {
            return await find(fragment, bookID: record.id)
        }
        return await scan(fragment, bookID: record.id, contentHash: record.contentHash, document: document)
    }

    /// Проход по главам без индекса: куски, где есть хоть одно различающее слово,
    /// вместе с соседями — в сопоставление.
    func scan(_ fragment: PaperFragment, bookID: UUID, contentHash: String, document: any BookDocument) async -> [PaperMatch] {
        let source = BookTextSource(document: document, contentHash: contentHash, ocr: ocr)
        guard case .text = source.kind else { return [] }
        let stems = fragment.queryStems()
        var passages: [PaperPassage] = []
        for spine in 0..<source.count {
            if Task.isCancelled { return [] }
            let chunks = TextChunker.chunks(of: await source.text(at: spine))
            let hits = chunks.indices.filter { index in
                SearchFolding.tokens(in: chunks[index].text).contains { token in stems.contains { token.folded.hasPrefix($0) } }
            }
            passages += Self.passages(around: hits, in: chunks, bookID: bookID, spine: spine)
            await Task.yield()
        }
        return PaperMatcher.rank(fragment, in: passages)
    }

    /// Найденные куски с двумя соседями с каждой стороны; касающиеся — одним куском.
    static func passages(around hits: [Int], in chunks: [TextChunk], bookID: UUID, spine: Int, radius: Int = 2) -> [PaperPassage] {
        var ranges: [ClosedRange<Int>] = []
        for hit in hits {
            let range = max(hit - radius, 0)...min(hit + radius, chunks.count - 1)
            if let last = ranges.last, last.upperBound + 1 >= range.lowerBound {
                ranges[ranges.count - 1] = last.lowerBound...max(last.upperBound, range.upperBound)
            } else {
                ranges.append(range)
            }
        }
        // Слитый кусок не длиннее ~12 абзацев: иначе в окно попадёт полглавы и
        // оценка размажется; длинный — режется с нахлёстом.
        var result: [PaperPassage] = []
        for range in ranges {
            var start = range.lowerBound
            while start <= range.upperBound {
                let end = min(start + 11, range.upperBound)
                result.append(PaperPassage(bookID: bookID, spineIndex: spine, segments: Array(chunks[start...end])))
                if end == range.upperBound { break }
                start = end - 2
            }
        }
        return result
    }
}
