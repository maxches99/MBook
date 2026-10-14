import Foundation
import MBookDomain
import MBookLibrary
import MBookTypeset

/// Кусок ленты «Только изменения» (ADR-111): изменённый абзац с соседними.
public struct VersionFeedItem: Identifiable, Sendable {
    public let stop: VersionChangesReader.Stop
    public let chapterTitle: String
    /// nil — глава новая целиком.
    public let kind: VersionParagraphChange.Kind?
    /// Абзац перед изменением — для контекста.
    public let before: String?
    /// Текст в новой версии (у удалённого — пусто).
    public let text: String
    /// Вставленные слова — диапазоны в `text`.
    public let marks: [NSRange]
    public let old: String?
    /// Удалённые слова — диапазоны в `old`.
    public let oldMarks: [NSRange]
    public let after: String?
    public var id: String { stop.id }
}

extension ReaderViewModel {
    /// Полосы изменений текущей главы — в позициях строки вёрстки.
    func recomputeVersionBars(_ typeset: TypesetChapter?) {
        guard let typeset else {
            versionChanges.bars = []
            return
        }
        let bars = versionChanges.makeBars(spine: position.spineIndex) { typeset.indices(forPlainOffsets: $0) }
        if bars != versionChanges.bars { versionChanges.bars = bars }
    }

    /// Изменённый абзац текущей главы по id полосы — для поповера «было».
    public func versionChange(id: Int) -> VersionParagraphChange? {
        versionChanges.change(spine: position.spineIndex, id: id)
    }

    /// Новая глава текущей главы целиком — у полосы id -1.
    public var isAddedChapter: Bool {
        versionChanges.diff?.chapter(spine: position.spineIndex)?.kind == .added
    }

    /// К изменению — с возвратом «Назад».
    public func go(toChange stop: VersionChangesReader.Stop) async {
        versionChanges.current = stop
        await go(to: ReadingLocator(spineIndex: stop.spine, characterOffset: stop.offset))
    }

    /// «Читать с первого изменения»: внизу появляются «‹ ›» к соседним.
    public func goToFirstChange() async {
        guard let first = versionChanges.stops.first else { return }
        versionChanges.isNavigating = true
        await go(toChange: first)
    }

    /// Номер изменения, у которого стоим, и сколько их всего.
    public var changePosition: (index: Int, count: Int)? {
        let stops = versionChanges.stops
        guard !stops.isEmpty else { return nil }
        guard let current = versionChanges.current, let index = stops.firstIndex(of: current) else { return (0, stops.count) }
        return (index + 1, stops.count)
    }

    /// Следующее или предыдущее изменение относительно экрана.
    public func goToAdjacentChange(forward: Bool) async {
        let stops = versionChanges.stops
        guard !stops.isEmpty else { return }
        var target: VersionChangesReader.Stop?
        if let chapter, let range = visibleRange {
            let spine = position.spineIndex
            let start = chapter.typeset.plainOffset(for: range.location)
            let end = chapter.typeset.plainOffset(for: NSMaxRange(range))
            func key(_ stop: VersionChangesReader.Stop) -> (Int, Int) { (stop.spine, stop.offset) }
            if forward {
                // Изменение на этом экране, после текущего, — тоже «следующее».
                if let current = versionChanges.current, let index = stops.firstIndex(of: current),
                   index + 1 < stops.count, key(stops[index + 1]) < (spine, end) {
                    target = stops[index + 1]
                } else {
                    target = stops.first { key($0) >= (spine, end) }
                }
            } else {
                if let current = versionChanges.current, let index = stops.firstIndex(of: current), index > 0,
                   key(current) >= (spine, start), key(current) < (spine, end) {
                    target = stops[index - 1]
                } else {
                    target = stops.last { key($0) < (spine, start) }
                }
            }
        } else {
            target = forward ? stops.first : stops.last
        }
        guard let target else { return }
        await go(toChange: target)
    }

    /// Лента «Только изменения»: каждое изменение с абзацами вокруг, по порядку книги.
    public func changeFeed() async -> [VersionFeedItem] {
        guard let diff = versionChanges.diff else { return [] }
        var items: [VersionFeedItem] = []
        for stop in versionChanges.stops {
            let raw: String = await search.chapterText(at: stop.spine)
            let text = raw as NSString
            let chapter = diff.chapter(spine: stop.spine)
            let title = chapter.map { $0.title.isEmpty ? self.title(forSpineIndex: stop.spine) : $0.title } ?? ""
            let paragraphs = Self.paragraphRanges(text)
            guard stop.index >= 0, let change = chapter?.paragraphs[stop.index] else {
                // Новая глава: начало текста.
                let preview = paragraphs.prefix(3).map { text.substring(with: $0) }.joined(separator: "\n")
                items.append(VersionFeedItem(stop: stop, chapterTitle: title, kind: nil, before: nil, text: preview,
                                             marks: [], old: nil, oldMarks: [], after: nil))
                continue
            }
            let here = paragraphs.firstIndex { NSLocationInRange(change.start, $0) || $0.location >= change.start }
            let body = change.length > 0 ? text.substring(with: NSRange(location: change.start, length: min(change.length, text.length - change.start))) : ""
            let beforeIndex = here.map { $0 - 1 } ?? paragraphs.count - 1
            let afterIndex = change.kind == .deleted ? here : here.map { $0 + 1 }
            let before = paragraphs.indices.contains(beforeIndex) ? text.substring(with: paragraphs[beforeIndex]) : nil
            let after = afterIndex.flatMap { paragraphs.indices.contains($0) ? text.substring(with: paragraphs[$0]) : nil }
            let marks = change.newMarks.compactMap { span -> NSRange? in
                let local = span.start - change.start
                guard local >= 0, local + span.length <= (body as NSString).length else { return nil }
                return NSRange(location: local, length: span.length)
            }
            items.append(VersionFeedItem(
                stop: stop, chapterTitle: title, kind: change.kind, before: before, text: body, marks: marks,
                old: change.kind == .inserted ? nil : change.old,
                oldMarks: change.oldMarks.map { NSRange(location: $0.start, length: $0.length) }, after: after
            ))
        }
        return items
    }

    /// Непустые абзацы текста главы.
    static func paragraphRanges(_ text: NSString) -> [NSRange] {
        var result: [NSRange] = []
        text.enumerateSubstrings(in: NSRange(location: 0, length: text.length), options: .byParagraphs) { value, range, _, _ in
            if let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { result.append(range) }
        }
        return result
    }
}
