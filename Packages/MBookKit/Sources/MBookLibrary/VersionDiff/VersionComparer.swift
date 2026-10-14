import Foundation

/// Глава версии для сравнения: заголовок (из оглавления) и текст без переносов —
/// в тех же единицах, что смещения цитат и места чтения.
public struct VersionChapterInput: Sendable {
    public var title: String
    public var text: String

    public init(title: String, text: String) {
        self.title = title
        self.text = text
    }
}

/// Сравнение двух версий целиком: то, что сохраняется (`diff`), и то, что нужно,
/// пока обе версии открыты, — какой абзац прежней стал каким абзацем новой. По
/// этому выравниванию переносятся цитаты, закладки и место чтения
/// (`VersionComparison.map`).
public struct VersionComparison: Sendable {
    public let diff: VersionDiff
    let old: [VersionComparer.Chapter]
    let new: [VersionComparer.Chapter]
    /// Прежняя глава → новая.
    let chapterMap: [Int?]
    /// Для каждой прежней главы — что стало с каждым её абзацем.
    let links: [[VersionComparer.Link]]
}

/// Сравнение версий по абзацам (ADR-111): главы выравниваются (`ChapterAlignment`),
/// в паре глав — абзацы по хешам нормализованного текста (`SequenceDiff`), среди
/// разошедшихся абзацев — правки только в пунктуации, потом пары похожих
/// (изменён или переписан), остальное вставлено или удалено; в изменённых — слова.
public enum VersionComparer {
    /// Больше этой доли слов абзаца поменялось — «переписан», иначе «изменён».
    public static let rewriteThreshold = 0.5
    /// Удалённый и вставленный абзацы в одном месте — один изменённый, если общих
    /// слов хотя бы столько (коэффициент Дайса по набору слов).
    public static let pairThreshold = 0.3
    /// Больше пар абзацев в одном промежутке не сопоставляем (O(k·l)): такой
    /// промежуток — переписанный кусок, удалённое и вставленное.
    static let pairingBudget = 4096

    enum Link: Sendable, Equatable {
        case same(Int)
        case minor(Int)
        case modified(Int)
        case rewritten(Int)
        case deleted

        var target: Int? {
            switch self {
            case .same(let j), .minor(let j), .modified(let j), .rewritten(let j): j
            case .deleted: nil
            }
        }
    }

    struct Chapter: Sendable {
        let title: String
        let titleKey: String
        let units: [UInt16]
        let paragraphs: [VersionText.Paragraph]
        let content: UInt64
        /// Знаков в абзацах — база для доли изменённого.
        let textLength: Int

        init(_ input: VersionChapterInput) {
            title = input.title.trimmingCharacters(in: .whitespacesAndNewlines)
            titleKey = VersionText.normalized(title).lowercased()
            units = Array(input.text.utf16)
            paragraphs = VersionText.paragraphs(units)
            var content = VersionText.fnvOffset
            var length = 0
            for paragraph in paragraphs {
                VersionText.combine(&content, paragraph.key)
                length += paragraph.length
            }
            self.content = content
            textLength = length
        }

        /// Хеш первого абзаца, если это заголовок главы (тот же текст, что в оглавлении).
        var headingKey: UInt64? {
            guard let first = paragraphs.first, !title.isEmpty, first.key == VersionText.key(title) else { return nil }
            return first.key
        }

        func text(_ paragraph: VersionText.Paragraph) -> String {
            String(decoding: units[paragraph.start..<paragraph.end], as: UTF16.self)
        }

        func tokens(_ paragraph: VersionText.Paragraph) -> [VersionText.Token] {
            VersionText.tokens(units, in: paragraph.start..<paragraph.end)
        }

        /// Черепица — хеши четырёх слов подряд по всей главе.
        func shingles() -> Set<UInt64> {
            var words: [UInt64] = []
            for paragraph in paragraphs {
                VersionText.tokenize(units, in: paragraph.start..<paragraph.end) { if $0.isWord { words.append($0.key) } }
            }
            guard words.count >= 4 else {
                guard !words.isEmpty else { return [] }
                var hash = VersionText.fnvOffset
                for word in words { VersionText.combine(&hash, word) }
                return [hash]
            }
            var set = Set<UInt64>(minimumCapacity: words.count)
            for start in 0...(words.count - 4) {
                var hash = VersionText.fnvOffset
                for word in words[start..<(start + 4)] { VersionText.combine(&hash, word) }
                set.insert(hash)
            }
            return set
        }
    }

    // MARK: - Книга

    public static func compare(old: [VersionChapterInput], new: [VersionChapterInput],
                               oldHash: String = "", newHash: String = "") -> VersionComparison {
        let oldChapters = old.map(Chapter.init)
        let newChapters = new.map(Chapter.init)
        let alignment = ChapterAlignment.align(
            old: oldChapters.map { chapter in .init(title: chapter.titleKey, content: chapter.content, shingles: { chapter.shingles() }) },
            new: newChapters.map { chapter in .init(title: chapter.titleKey, content: chapter.content, shingles: { chapter.shingles() }) }
        )
        var stats = VersionDiffStats()
        var changes: [VersionChapterChange] = []
        var links: [[Link]] = Array(repeating: [], count: oldChapters.count)
        var source = [Int?](repeating: nil, count: newChapters.count)
        for (oldIndex, newIndex) in alignment.map.enumerated() {
            if let newIndex { source[newIndex] = oldIndex }
        }

        for (newIndex, chapter) in newChapters.enumerated() {
            guard let oldIndex = source[newIndex] else {
                // Новая глава — пустую (обложка, разделитель) не считаем.
                guard chapter.textLength > 0 else { continue }
                stats.addedChapters += 1
                stats.addedCharacters += chapter.textLength
                changes.append(VersionChapterChange(spine: newIndex, oldSpine: nil, title: chapter.title, kind: .added,
                                                    share: 1, paragraphs: []))
                continue
            }
            let previous = oldChapters[oldIndex]
            let result = diffChapter(old: previous, new: chapter)
            links[oldIndex] = result.links
            stats.modifiedParagraphs += result.count(.modified)
            stats.rewrittenParagraphs += result.count(.rewritten)
            stats.insertedParagraphs += result.count(.inserted)
            stats.deletedParagraphs += result.count(.deleted)
            stats.minorEdits += result.count(.minor)
            stats.addedCharacters += result.added
            stats.removedCharacters += result.removed

            let moved = alignment.moved.contains(oldIndex)
            let renamed = !previous.titleKey.isEmpty && !chapter.titleKey.isEmpty && previous.titleKey != chapter.titleKey
            if moved { stats.movedChapters += 1 }
            if renamed { stats.renamedChapters += 1 }
            let significant = result.changes.contains { !$0.isMinor }
            let base = max(previous.textLength, chapter.textLength, 1)
            let share = min(Double(max(result.added, result.removed)) / Double(base), 1)
            let kind: VersionChapterChange.Kind
            if significant {
                kind = share >= rewriteThreshold ? .rewritten : .changed
                if kind == .rewritten { stats.rewrittenChapters += 1 } else { stats.changedChapters += 1 }
            } else if !result.changes.isEmpty {
                kind = .minor
            } else if moved || renamed {
                kind = .changed
            } else {
                continue
            }
            changes.append(VersionChapterChange(
                spine: newIndex, oldSpine: oldIndex, title: chapter.title, oldTitle: renamed ? previous.title : nil,
                kind: kind, moved: moved, share: significant ? share : 0, paragraphs: result.changes
            ))
        }

        // Удалённые главы — и перед какой новой они стояли.
        var removed: [VersionRemovedChapter] = []
        for (oldIndex, target) in alignment.map.enumerated() where target == nil {
            let chapter = oldChapters[oldIndex]
            guard chapter.textLength > 0 else { continue }
            let before = alignment.map[(oldIndex + 1)...].lazy.compactMap { $0 }.first
            stats.removedChapters += 1
            stats.removedCharacters += chapter.textLength
            removed.append(VersionRemovedChapter(
                oldSpine: oldIndex, title: chapter.title, preview: preview(chapter), length: chapter.textLength, before: before
            ))
        }

        let diff = VersionDiff(oldHash: oldHash, newHash: newHash, chapters: changes, removed: removed, stats: stats,
                               newChapterCount: newChapters.count)
        return VersionComparison(diff: diff, old: oldChapters, new: newChapters, chapterMap: alignment.map, links: links)
    }

    static func preview(_ chapter: Chapter) -> String {
        var text = ""
        for paragraph in chapter.paragraphs {
            text += (text.isEmpty ? "" : " ") + chapter.text(paragraph)
            if text.count > 240 { break }
        }
        return text.count > 240 ? String(text.prefix(240)) + "…" : text
    }

    // MARK: - Глава

    struct ChapterResult {
        var links: [Link]
        var changes: [VersionParagraphChange]
        /// Знаков вставлено и удалено (слова изменённых абзацев, абзацы целиком).
        var added = 0
        var removed = 0

        func count(_ kind: VersionParagraphChange.Kind) -> Int { changes.reduce(0) { $0 + ($1.kind == kind ? 1 : 0) } }
    }

    /// Абзацы пары глав: что стало с каждым прежним и что изменилось в новой.
    static func diffChapter(old: Chapter, new: Chapter) -> ChapterResult {
        var result = ChapterResult(links: Array(repeating: .deleted, count: old.paragraphs.count), changes: [])
        let same = SequenceDiff.matches(old.paragraphs.map(\.key), new.paragraphs.map(\.key))
        var lowOld = 0, lowNew = 0
        for (i, j) in same + [(old.paragraphs.count, new.paragraphs.count)] {
            gap(old: old, lowOld..<i, new: new, lowNew..<j, into: &result)
            if i < old.paragraphs.count { result.links[i] = .same(j) }
            lowOld = i + 1
            lowNew = j + 1
        }
        // Удалённый абзац стоит там, где начинается следующий уцелевший.
        var next = new.paragraphs.last?.end ?? 0
        var deletedAt: [Int: Int] = [:]
        for index in old.paragraphs.indices.reversed() {
            if let target = result.links[index].target {
                next = new.paragraphs[target].start
            } else {
                deletedAt[index] = next
            }
        }
        for index in old.paragraphs.indices where result.links[index] == .deleted {
            result.changes.append(VersionParagraphChange(kind: .deleted, start: deletedAt[index] ?? 0, length: 0,
                                                         old: old.text(old.paragraphs[index])))
        }
        // Заголовок главы в её тексте (первый абзац, равный заголовку оглавления):
        // его правка — переименование главы, оно в сводке отдельно; «Глава 3» →
        // «Глава 4» после вставленной главы — не правка текста.
        let oldHeading = old.headingKey, newHeading = new.headingKey
        result.changes.removeAll { change in
            let atTop = change.start == (new.paragraphs.first?.start ?? 0)
            let wasHeading = oldHeading != nil && change.old.map(VersionText.key) == oldHeading
            switch change.kind {
            case .deleted: return wasHeading && atTop
            case .inserted: return newHeading != nil && atTop
            case .modified, .rewritten, .minor: return newHeading != nil && wasHeading && atTop
            }
        }
        for change in result.changes {
            switch change.kind {
            case .inserted:
                result.added += change.length
            case .deleted:
                result.removed += (change.old as NSString?)?.length ?? 0
            case .rewritten:
                result.added += change.length
                result.removed += (change.old as NSString?)?.length ?? 0
            case .modified:
                result.added += change.newMarks.reduce(0) { $0 + $1.length }
                result.removed += change.oldMarks.reduce(0) { $0 + $1.length }
            case .minor:
                break
            }
        }
        // По порядку в новой главе; удалённый — перед абзацем, на месте которого стоял.
        result.changes.sort { ($0.start, $0.kind == .deleted ? 0 : 1) < ($1.start, $1.kind == .deleted ? 0 : 1) }
        return result
    }

    /// Промежуток между одинаковыми абзацами: сначала правки только в пунктуации
    /// (те же слова), потом пары похожих, остальное — вставлено и удалено.
    static func gap(old: Chapter, _ olds: Range<Int>, new: Chapter, _ news: Range<Int>, into result: inout ChapterResult) {
        guard !olds.isEmpty || !news.isEmpty else { return }
        guard !olds.isEmpty, !news.isEmpty else {
            pair(old: old, Array(olds), new: new, Array(news), into: &result)
            return
        }
        // Абзац без слов («* * *») правкой пунктуации не бывает — только тем же.
        func wordsKey(_ paragraph: VersionText.Paragraph) -> UInt64 {
            paragraph.words > 0 ? paragraph.wordsKey : paragraph.key ^ 0x5bd1_e995
        }
        let minor = SequenceDiff.matches(old.paragraphs[olds].map(wordsKey), new.paragraphs[news].map(wordsKey))
        var lowOld = olds.lowerBound, lowNew = news.lowerBound
        for (a, b) in minor + [(olds.count, news.count)] {
            let i = olds.lowerBound + a, j = news.lowerBound + b
            pair(old: old, Array(lowOld..<i), new: new, Array(lowNew..<j), into: &result)
            if a < olds.count {
                let words = wordDiff(old: old, old.paragraphs[i], new: new, new.paragraphs[j])
                result.links[i] = .minor(j)
                result.changes.append(VersionParagraphChange(
                    kind: .minor, start: new.paragraphs[j].start, length: new.paragraphs[j].length,
                    old: old.text(old.paragraphs[i]), oldMarks: words.oldMarks, newMarks: words.newMarks
                ))
            }
            lowOld = i + 1
            lowNew = j + 1
        }
    }

    /// Похожие абзацы промежутка — парами по порядку (наибольшая сумма сходства),
    /// пара — изменённый или переписанный абзац. Один на один — пара в любом случае:
    /// абзац на том же месте переписали.
    static func pair(old: Chapter, _ olds: [Int], new: Chapter, _ news: [Int], into result: inout ChapterResult) {
        var pairs: [(Int, Int)] = []
        if olds.count == 1, news.count == 1 {
            pairs = [(olds[0], news[0])]
        } else if !olds.isEmpty, !news.isEmpty, olds.count * news.count <= pairingBudget {
            let oldBags = olds.map { bag(old, old.paragraphs[$0]) }
            let newBags = news.map { bag(new, new.paragraphs[$0]) }
            let rows = olds.count + 1, columns = news.count + 1
            var best = [Double](repeating: 0, count: rows * columns)
            var score = [Double](repeating: 0, count: rows * columns)
            for i in 1..<rows {
                for j in 1..<columns {
                    let s = dice(oldBags[i - 1], newBags[j - 1])
                    score[i * columns + j] = s
                    var value = max(best[(i - 1) * columns + j], best[i * columns + j - 1])
                    if s >= pairThreshold { value = max(value, best[(i - 1) * columns + j - 1] + s) }
                    best[i * columns + j] = value
                }
            }
            var i = rows - 1, j = columns - 1
            while i > 0, j > 0 {
                let s = score[i * columns + j]
                if s >= pairThreshold, best[i * columns + j] == best[(i - 1) * columns + j - 1] + s {
                    pairs.append((olds[i - 1], news[j - 1]))
                    i -= 1
                    j -= 1
                } else if best[(i - 1) * columns + j] >= best[i * columns + j - 1] {
                    i -= 1
                } else {
                    j -= 1
                }
            }
            pairs.reverse()
        }
        let paired = Set(news.filter { j in pairs.contains { $0.1 == j } })
        for (i, j) in pairs {
            let a = old.paragraphs[i], b = new.paragraphs[j]
            let words = wordDiff(old: old, a, new: new, b)
            let rewritten = words.share > rewriteThreshold
            result.links[i] = rewritten ? .rewritten(j) : .modified(j)
            result.changes.append(VersionParagraphChange(
                kind: rewritten ? .rewritten : .modified, start: b.start, length: b.length, old: old.text(a),
                oldMarks: words.oldMarks, newMarks: words.newMarks
            ))
        }
        for j in news where !paired.contains(j) {
            let paragraph = new.paragraphs[j]
            result.changes.append(VersionParagraphChange(kind: .inserted, start: paragraph.start, length: paragraph.length))
        }
        // Непарные прежние остаются `.deleted` — их место считается в конце главы.
    }

    // MARK: - Слова

    static func bag(_ chapter: Chapter, _ paragraph: VersionText.Paragraph) -> [UInt64: Int] {
        var bag: [UInt64: Int] = [:]
        VersionText.tokenize(chapter.units, in: paragraph.start..<paragraph.end) { if $0.isWord { bag[$0.key, default: 0] += 1 } }
        return bag
    }

    static func dice(_ a: [UInt64: Int], _ b: [UInt64: Int]) -> Double {
        let total = a.values.reduce(0, +) + b.values.reduce(0, +)
        guard total > 0 else { return 0 }
        let (small, large) = a.count <= b.count ? (a, b) : (b, a)
        var common = 0
        for (key, count) in small { common += min(count, large[key] ?? 0) }
        return 2 * Double(common) / Double(total)
    }

    struct WordDiff {
        /// Доля изменённых слов, 0…1.
        var share: Double
        /// Удалённое — от начала прежнего абзаца.
        var oldMarks: [VersionSpan]
        /// Вставленное — в тексте новой главы.
        var newMarks: [VersionSpan]
    }

    /// Пословное сравнение двух абзацев: что ушло из прежнего, что пришло в новый.
    static func wordDiff(old: Chapter, _ a: VersionText.Paragraph, new: Chapter, _ b: VersionText.Paragraph) -> WordDiff {
        let left = old.tokens(a), right = new.tokens(b)
        let matches = SequenceDiff.matches(left.map(\.key), right.map(\.key))
        var keptLeft = [Bool](repeating: false, count: left.count)
        var keptRight = [Bool](repeating: false, count: right.count)
        var commonWords = 0, common = 0
        for (i, j) in matches {
            keptLeft[i] = true
            keptRight[j] = true
            common += 1
            if left[i].isWord { commonWords += 1 }
        }
        let wordsLeft = left.reduce(0) { $0 + ($1.isWord ? 1 : 0) }
        let wordsRight = right.reduce(0) { $0 + ($1.isWord ? 1 : 0) }
        let share: Double
        if wordsLeft + wordsRight > 0 {
            share = 1 - 2 * Double(commonWords) / Double(wordsLeft + wordsRight)
        } else {
            share = left.count + right.count > 0 ? 1 - 2 * Double(common) / Double(left.count + right.count) : 0
        }
        return WordDiff(share: share,
                        oldMarks: spans(left, kept: keptLeft, base: a.start),
                        newMarks: spans(right, kept: keptRight, base: 0))
    }

    /// Подряд идущие непарные токены — один кусок.
    static func spans(_ tokens: [VersionText.Token], kept: [Bool], base: Int) -> [VersionSpan] {
        var result: [VersionSpan] = []
        var index = 0
        while index < tokens.count {
            guard !kept[index] else {
                index += 1
                continue
            }
            let start = tokens[index].start
            var end = tokens[index].end
            while index + 1 < tokens.count, !kept[index + 1] {
                index += 1
                end = tokens[index].end
            }
            result.append(VersionSpan(start: start - base, length: end - start))
            index += 1
        }
        return result
    }
}
