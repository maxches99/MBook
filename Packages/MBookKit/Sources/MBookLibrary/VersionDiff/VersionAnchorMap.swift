import Foundation

/// Перенос мест из прежней версии в новую по выравниванию абзацев (ADR-111).
/// Место — глава и смещение в тексте главы без переносов. Внутри абзаца, который
/// не менялся или изменён, место идёт за своим словом; у удалённого абзаца — на
/// начало следующего уцелевшего; у удалённой главы — на начало следующей
/// уцелевшей главы.
extension VersionComparison {
    public struct Point: Sendable, Equatable {
        public var spine: Int
        public var offset: Int
        /// Слово под местом нашлось в новой версии. false — место приблизительное:
        /// его абзац или главу удалили, или само слово переписано.
        public var exact: Bool

        public init(spine: Int, offset: Int, exact: Bool) {
            self.spine = spine
            self.offset = offset
            self.exact = exact
        }
    }

    public enum SpanStatus: Sendable, Equatable {
        /// Тот же текст на том же месте.
        case same
        /// Тот же текст, но место другое.
        case moved
        /// Абзац есть, а текст под цитатой изменён.
        case changed
        /// Текста больше нет: абзац или глава удалены.
        case removed
    }

    public struct Span: Sendable, Equatable {
        public var spine: Int
        public var start: Int
        public var end: Int
        public var status: SpanStatus
    }

    /// Точка прежней версии — в новой. nil — главы такой нет или в новой версии
    /// не уцелело ни одной главы.
    public func map(spine: Int, offset: Int) -> Point? {
        guard old.indices.contains(spine) else { return nil }
        guard let target = chapterMap[spine] else {
            // Глава удалена — начало следующей уцелевшей, иначе конец предыдущей.
            if let next = chapterMap[(spine + 1)...].lazy.compactMap({ $0 }).first {
                return Point(spine: next, offset: 0, exact: false)
            }
            if let previous = chapterMap[..<spine].reversed().lazy.compactMap({ $0 }).first {
                return Point(spine: previous, offset: new[previous].units.count, exact: false)
            }
            return nil
        }
        let chapter = old[spine]
        let fresh = new[target]
        guard !chapter.paragraphs.isEmpty else { return Point(spine: target, offset: 0, exact: offset == 0) }
        let index = paragraphIndex(chapter.paragraphs, offset: offset)
        let paragraph = chapter.paragraphs[index]
        let inside = min(max(offset - paragraph.start, 0), paragraph.length)
        let link = links[spine].indices.contains(index) ? links[spine][index] : .deleted
        guard let other = link.target else {
            // Абзац удалён: начало следующего уцелевшего абзаца главы.
            if let next = links[spine][(index + 1)...].lazy.compactMap({ $0.target }).first {
                return Point(spine: target, offset: fresh.paragraphs[next].start, exact: false)
            }
            if let previous = links[spine][..<index].reversed().lazy.compactMap({ $0.target }).first {
                return Point(spine: target, offset: fresh.paragraphs[previous].end, exact: false)
            }
            return Point(spine: target, offset: 0, exact: false)
        }
        let mapped = mapInside(chapter, paragraph, fresh, fresh.paragraphs[other], offset: inside)
        return Point(spine: target, offset: mapped.offset, exact: mapped.exact)
    }

    /// Кусок прежней версии (цитата) — в новой: начало и конец по словам, и
    /// проверка, тот ли там текст.
    public func map(spine: Int, start originalStart: Int, end originalEnd: Int, text: String) -> Span? {
        guard old.indices.contains(spine) else { return nil }
        // Пробелы по краям цитаты — не её текст: конец ищется по последнему знаку.
        let units = old[spine].units
        var start = min(max(originalStart, 0), units.count)
        var end = min(max(originalEnd, start), units.count)
        while start < end, VersionText.normalize(units[start]).map({ $0 == 0x20 }) ?? true { start += 1 }
        while end > start, VersionText.normalize(units[end - 1]).map({ $0 == 0x20 }) ?? true { end -= 1 }
        guard let first = map(spine: spine, offset: start) else { return nil }
        let last = map(spine: spine, offset: max(end - 1, start))
        var newEnd = last.map { $0.spine == first.spine ? $0.offset + 1 : new[first.spine].units.count } ?? first.offset
        let fresh = new[first.spine].units
        newEnd = min(max(newEnd, first.offset), fresh.count)
        let key = VersionText.key(text)
        let there = String(decoding: fresh[first.offset..<newEnd], as: UTF16.self)
        if key != 0, VersionText.key(there) == key {
            if first.spine == spine, first.offset == start, newEnd == end {
                return Span(spine: spine, start: originalStart, end: originalEnd, status: .same)
            }
            return Span(spine: first.spine, start: first.offset, end: newEnd, status: .moved)
        }
        // Текста нет: все абзацы под цитатой удалены — «удалён», иначе «изменён».
        if removedEntirely(spine: spine, start: start, end: end) {
            return Span(spine: first.spine, start: first.offset, end: first.offset, status: .removed)
        }
        if newEnd <= first.offset {
            newEnd = min(first.offset + (text as NSString).length, fresh.count)
        }
        return Span(spine: first.spine, start: first.offset, end: newEnd, status: .changed)
    }

    /// Все абзацы прежней главы под куском удалены (или вся глава).
    func removedEntirely(spine: Int, start: Int, end: Int) -> Bool {
        guard old.indices.contains(spine), chapterMap[spine] != nil else { return true }
        let paragraphs = old[spine].paragraphs
        guard !paragraphs.isEmpty else { return true }
        let first = paragraphIndex(paragraphs, offset: start)
        let last = paragraphIndex(paragraphs, offset: max(end - 1, start))
        return (first...max(first, last)).allSatisfy { links[spine][$0] == .deleted }
    }

    /// Абзац, в котором смещение (или ближайший перед ним).
    func paragraphIndex(_ paragraphs: [VersionText.Paragraph], offset: Int) -> Int {
        var low = 0, high = paragraphs.count
        while low < high {
            let mid = (low + high) / 2
            if paragraphs[mid].start <= offset { low = mid + 1 } else { high = mid }
        }
        return max(low - 1, 0)
    }

    /// Смещение внутри абзаца — за своим словом.
    func mapInside(_ oldChapter: VersionComparer.Chapter, _ a: VersionText.Paragraph,
                   _ newChapter: VersionComparer.Chapter, _ b: VersionText.Paragraph, offset: Int) -> (offset: Int, exact: Bool) {
        // Тот же текст до последнего знака — то же смещение.
        if a.length == b.length, oldChapter.units[a.start..<a.end].elementsEqual(newChapter.units[b.start..<b.end]) {
            return (b.start + offset, true)
        }
        let left = oldChapter.tokens(a), right = newChapter.tokens(b)
        guard !left.isEmpty, !right.isEmpty else { return (b.start, false) }
        let matches = SequenceDiff.matches(left.map(\.key), right.map(\.key))
        var partner = [Int](repeating: -1, count: left.count)
        for (i, j) in matches { partner[i] = j }
        let position = a.start + offset
        // Токен под местом или первый после него.
        let index = left.firstIndex { $0.end > position } ?? left.count
        if index < left.count, partner[index] >= 0 {
            let token = left[index], other = right[partner[index]]
            let inside = max(position - token.start, 0)
            return (min(other.start + inside, other.end), true)
        }
        // Слово переписано — к следующему уцелевшему слову, иначе к концу абзаца.
        if let next = (index..<left.count).first(where: { partner[$0] >= 0 }) {
            return (right[partner[next]].start, false)
        }
        return (b.end, false)
    }
}
