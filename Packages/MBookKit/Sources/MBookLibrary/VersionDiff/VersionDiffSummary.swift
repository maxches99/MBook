import Foundation

/// Сводка «Что изменилось» (ADR-111) — коротко для плашки обновления и списка
/// версий и по главам для карточки книги. Как у `VersionRelation.summary`:
/// склонение — прямо здесь, двумя языками, чтобы проверялось тестами.
extension VersionDiff {
    public var headline: String { headline(russian: Self.russian) }
    public var details: [String] { details(russian: Self.russian) }

    static var russian: Bool { Locale.preferredLanguages.first?.hasPrefix("ru") ?? true }

    /// Одной строкой: «+2 главы · переписано глав: 1 · правки в 3 главах · удалено глав: 1».
    public func headline(russian: Bool) -> String {
        var parts: [String] = []
        let s = stats
        if s.addedChapters > 0 {
            parts.append(russian ? "+\(s.addedChapters) \(VersionRelation.chapters(s.addedChapters))"
                : (s.addedChapters == 1 ? "+1 chapter" : "+\(s.addedChapters) chapters"))
        }
        if s.rewrittenChapters > 0 {
            parts.append(russian ? "переписано глав: \(s.rewrittenChapters)" : "\(s.rewrittenChapters) rewritten")
        }
        if s.changedChapters > 0 {
            parts.append(russian ? "правки в \(s.changedChapters) \(Self.chaptersLocative(s.changedChapters))"
                : (s.changedChapters == 1 ? "edits in 1 chapter" : "edits in \(s.changedChapters) chapters"))
        }
        if s.removedChapters > 0 {
            parts.append(russian ? "удалено глав: \(s.removedChapters)" : "\(s.removedChapters) removed")
        }
        if parts.isEmpty, s.movedChapters > 0 {
            parts.append(russian ? "главы переставлены" : "chapters reordered")
        }
        if parts.isEmpty, s.renamedChapters > 0 {
            parts.append(russian ? "главы переименованы" : "chapters renamed")
        }
        if parts.isEmpty {
            return s.minorEdits > 0 ? (russian ? "только мелкие правки" : "minor edits only")
                : (russian ? "текст не изменился" : "no changes in text")
        }
        return parts.joined(separator: " · ")
    }

    /// По строке на вид изменения: какие главы, сколько изменено, счётчики абзацев.
    public func details(russian: Bool) -> [String] {
        var lines: [String] = []
        func list(_ titles: [String]) -> String {
            let quoted = titles.prefix(5).map { "«\($0)»" }
            let more = titles.count > 5 ? (russian ? " и ещё \(titles.count - 5)" : " and \(titles.count - 5) more") : ""
            return quoted.joined(separator: ", ") + more
        }
        func title(_ chapter: VersionChapterChange) -> String {
            chapter.title.isEmpty ? (russian ? "глава \(chapter.spine + 1)" : "chapter \(chapter.spine + 1)") : chapter.title
        }
        func percent(_ share: Double) -> String { "\(max(Int((share * 100).rounded()), 1))%" }

        let added = chapters.filter { $0.kind == .added }
        if !added.isEmpty { lines.append((russian ? "Новые главы: " : "New chapters: ") + list(added.map(title))) }
        let rewritten = chapters.filter { $0.kind == .rewritten }
        if !rewritten.isEmpty {
            lines.append((russian ? "Переписаны: " : "Rewritten: ") + list(rewritten.map { "\(title($0)) — \(percent($0.share))" }))
        }
        let changed = chapters.filter { $0.kind == .changed && $0.share > 0 }
        if !changed.isEmpty {
            lines.append((russian ? "Правки: " : "Edited: ") + list(changed.map { "\(title($0)) — \(percent($0.share))" }))
        }
        if !removed.isEmpty {
            let titles = removed.map { $0.title.isEmpty ? (russian ? "глава \($0.oldSpine + 1)" : "chapter \($0.oldSpine + 1)") : $0.title }
            lines.append((russian ? "Удалены: " : "Removed: ") + list(titles))
        }
        let renamed = chapters.filter { $0.oldTitle != nil }
        if !renamed.isEmpty {
            lines.append((russian ? "Переименованы: " : "Renamed: ")
                + renamed.prefix(5).map { "«\($0.oldTitle ?? "")» → «\($0.title)»" }.joined(separator: ", "))
        }
        let moved = chapters.filter(\.moved)
        if !moved.isEmpty { lines.append((russian ? "Переставлены: " : "Moved: ") + list(moved.map(title))) }

        let s = stats
        var counts: [String] = []
        if s.modifiedParagraphs > 0 { counts.append(russian ? "изменено \(s.modifiedParagraphs)" : "\(s.modifiedParagraphs) edited") }
        if s.rewrittenParagraphs > 0 { counts.append(russian ? "переписано \(s.rewrittenParagraphs)" : "\(s.rewrittenParagraphs) rewritten") }
        if s.insertedParagraphs > 0 { counts.append(russian ? "добавлено \(s.insertedParagraphs)" : "\(s.insertedParagraphs) added") }
        if s.deletedParagraphs > 0 { counts.append(russian ? "удалено \(s.deletedParagraphs)" : "\(s.deletedParagraphs) removed") }
        if !counts.isEmpty { lines.append((russian ? "Абзацы в прежних главах: " : "Paragraphs in existing chapters: ") + counts.joined(separator: ", ")) }
        if s.minorEdits > 0 {
            lines.append(russian ? "Мелких правок (пунктуация): \(s.minorEdits) — по умолчанию не показываются"
                : "Minor edits (punctuation): \(s.minorEdits) — hidden by default")
        }
        return lines
    }

    /// «в 1 главе / 2 главах / 5 главах».
    static func chaptersLocative(_ n: Int) -> String {
        let tail = n % 100
        if (11...14).contains(tail) { return "главах" }
        return n % 10 == 1 ? "главе" : "главах"
    }
}
