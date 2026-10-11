import Foundation
import MBookLibrary
import MBookTypeset

/// Где пометка друга стоит в тексте этой копии книги (ADR-098). Тот же порядок, что
/// у присланных заметок ADR-063, но чистой функцией над текстом глав — её проверяют
/// тесты без книги: сначала как есть (тот же текст на том же месте), потом по тексту
/// с выбором среди одинаковых мест по окружению, у заметки без текста — по окружению,
/// и только потом по доле книги. Цитата, которой в этом тексте нет, места не получает:
/// повесить её на чужое место хуже, чем не показать.
public struct MarginAnchorResolver: Sendable {
    public struct Placement: Hashable, Sendable {
        public var spineIndex: Int
        public var startOffset: Int
        public var endOffset: Int
        /// false — место прикинуто по доле книги.
        public var exact: Bool
    }

    let texts: [String]
    let sizes: [Int]
    let sourceSizes: [Int]
    /// Тот же файл и та же нарезка: смещения верны, текст лишь сверяется.
    let sameFile: Bool

    public init(texts: [String], sourceSizes: [Int], sameFile: Bool) {
        self.texts = texts
        sizes = texts.map { ($0 as NSString).length }
        self.sourceSizes = sourceSizes
        self.sameFile = sameFile
    }

    var chapters: Int { texts.count }

    public func place(_ anchor: MarginAnchor) -> Placement? {
        guard chapters > 0 else { return nil }
        let text = anchor.text
        let length = (text as NSString).length
        if !text.isEmpty, matches(text, spine: anchor.spineIndex, start: anchor.startOffset) {
            return Placement(spineIndex: anchor.spineIndex, startOffset: anchor.startOffset, endOffset: anchor.startOffset + length, exact: true)
        }
        if text.isEmpty, sameFile, sizes.indices.contains(anchor.spineIndex) {
            let start = min(max(anchor.startOffset, 0), sizes[anchor.spineIndex])
            return Placement(spineIndex: anchor.spineIndex, startOffset: start, endOffset: start, exact: true)
        }
        let near = mapped(spine: anchor.spineIndex, offset: anchor.startOffset)
        let context = SharePackage.Context(before: anchor.before, after: anchor.after)
        if !text.isEmpty {
            guard let hit = locate(text, context: context, near: near.spine) else { return nil }
            let end = min(hit.offset + max(length, hit.length), sizes[hit.spine])
            return Placement(spineIndex: hit.spine, startOffset: hit.offset, endOffset: end, exact: true)
        }
        // Заметка без текста: по стыку окружения «…до|после…».
        let before = String(anchor.before.suffix(32)), after = String(anchor.after.prefix(32))
        let probe = before + after
        if probe.trimmingCharacters(in: .whitespacesAndNewlines).count >= 16,
           let hit = locate(probe, context: SharePackage.Context(before: "", after: ""), near: near.spine) {
            let offset = min(hit.offset + (before as NSString).length, sizes[hit.spine])
            return Placement(spineIndex: hit.spine, startOffset: offset, endOffset: offset, exact: true)
        }
        return Placement(spineIndex: near.spine, startOffset: near.offset, endOffset: near.offset, exact: false)
    }

    func mapped(spine: Int, offset: Int) -> (spine: Int, offset: Int) {
        guard !sourceSizes.isEmpty else {
            let index = min(max(spine, 0), chapters - 1)
            return (index, min(max(offset, 0), sizes[index]))
        }
        let result = ParallelMapping.map(spine: min(max(spine, 0), sourceSizes.count - 1), offset: offset, source: sourceSizes, target: sizes)
        let index = min(max(result.spine, 0), chapters - 1)
        return (index, min(max(result.offset, 0), sizes[index]))
    }

    func matches(_ text: String, spine: Int, start: Int) -> Bool {
        guard texts.indices.contains(spine) else { return false }
        let chapter = texts[spine] as NSString
        let length = (text as NSString).length
        guard start >= 0, start + length <= chapter.length else { return false }
        return chapter.substring(with: NSRange(location: start, length: length)) == text
    }

    /// Кусок текста — в ожидаемой главе, соседних, потом везде; среди одинаковых
    /// мест главы — с самым длинным совпадением окружения. По первым 200 знакам.
    func locate(_ text: String, context: SharePackage.Context, near spine: Int) -> (spine: Int, offset: Int, length: Int)? {
        let head = String(text.prefix(200))
        let needle = head.trimmingCharacters(in: .whitespacesAndNewlines)
        guard needle.count >= 2 else { return nil }
        let lead = head.prefix { $0.isWhitespace || $0.isNewline }.utf16.count
        let order = ([spine, spine - 1, spine + 1] + Array(0..<chapters)).filter { (0..<chapters).contains($0) }
        var seen = Set<Int>()
        for index in order where seen.insert(index).inserted {
            let hits = BookSearch.hits(in: texts[index], query: needle, spineIndex: index, limit: 16)
            guard var best = hits.first else { continue }
            if hits.count > 1, !(context.before.isEmpty && context.after.isEmpty) {
                let chapter = texts[index] as NSString
                var bestScore = -1
                for hit in hits {
                    let score = SharedNotesResolver.score(context, in: chapter, start: hit.characterOffset, end: hit.characterOffset + hit.length)
                    if score > bestScore { (best, bestScore) = (hit, score) }
                }
            }
            return (index, max(best.characterOffset - lead, 0), best.length + lead)
        }
        return nil
    }
}
