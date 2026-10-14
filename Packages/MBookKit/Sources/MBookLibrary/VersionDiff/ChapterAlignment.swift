import Foundation

/// Какая глава новой версии получилась из какой главы прежней (ADR-111). Главы
/// могут вставить в середину, переставить, переименовать, переписать; номер
/// главы ничего не значит, а заголовок «Глава 3» после вставленной главы — уже
/// чужой. Поэтому по порядку надёжности:
/// 1. тот же текст (с точностью до шума) — та же глава, как бы она ни называлась;
/// 2. текст в основном общий (черепица из четырёх слов, коэффициент Дайса ≥ 0,5);
/// 3. тот же заголовок — среди оставшихся, если он у них единственный: глава
///    переписана целиком, но осталась на своём месте в оглавлении;
/// 4. общего текста заметно (Дайс ≥ 0,2 или половина меньшей главы — в большей:
///    главу дописали втрое);
/// 5. одна непарная глава между двумя сопоставленными в обеих версиях, и общий
///    текст у них хоть какой-то (Дайс ≥ 0,05) — та же, переписанная.
/// Остальное — добавлено или удалено. Перестановка — пары, выпадающие из самой
/// длинной цепочки, идущей в обеих версиях по порядку.
public enum ChapterAlignment {
    public struct Sketch: Sendable {
        /// Заголовок, нормализованный (`VersionText.normalized`, без регистра).
        public var title: String
        /// Хеш всего текста главы.
        public var content: UInt64
        /// Черепица — хеши четырёх слов подряд; считается только для глав без точной пары.
        public var shingles: @Sendable () -> Set<UInt64>

        public init(title: String, content: UInt64, shingles: @escaping @Sendable () -> Set<UInt64>) {
            self.title = title
            self.content = content
            self.shingles = shingles
        }
    }

    public struct Result: Sendable, Equatable {
        /// Для каждой прежней главы — новая (или nil: глава удалена).
        public var map: [Int?]
        /// Прежние главы, сопоставленные не по порядку (переставлены).
        public var moved: Set<Int>
    }

    static let strong = 0.5
    static let weak = 0.2
    static let contained = 0.5

    public static func align(old: [Sketch], new: [Sketch]) -> Result {
        var map = [Int?](repeating: nil, count: old.count)
        var taken = [Bool](repeating: false, count: new.count)

        // 1. Тот же текст.
        var byContent: [UInt64: [Int]] = [:]
        for (index, sketch) in new.enumerated() { byContent[sketch.content, default: []].append(index) }
        for (index, sketch) in old.enumerated() {
            guard let candidates = byContent[sketch.content],
                  let free = candidates.first(where: { !taken[$0] }) else { continue }
            map[index] = free
            taken[free] = true
        }

        // Черепица — только тем, кому пары не нашлось.
        var oldShingles: [Int: Set<UInt64>] = [:]
        var newShingles: [Int: Set<UInt64>] = [:]
        for index in old.indices where map[index] == nil { oldShingles[index] = old[index].shingles() }
        for index in new.indices where !taken[index] { newShingles[index] = new[index].shingles() }
        let scores = similarity(oldShingles, newShingles)

        func greedy(_ accept: (Score) -> Bool) {
            for score in scores where accept(score) && map[score.old] == nil && !taken[score.new] {
                map[score.old] = score.new
                taken[score.new] = true
            }
        }
        // 2. Текст в основном общий.
        greedy { $0.dice >= strong }

        // 3. Заголовок — единственный среди оставшихся с обеих сторон.
        var oldTitles: [String: [Int]] = [:]
        var newTitles: [String: [Int]] = [:]
        for index in old.indices where map[index] == nil && !old[index].title.isEmpty {
            oldTitles[old[index].title, default: []].append(index)
        }
        for index in new.indices where !taken[index] && !new[index].title.isEmpty {
            newTitles[new[index].title, default: []].append(index)
        }
        for (title, olds) in oldTitles where olds.count == 1 {
            guard let news = newTitles[title], news.count == 1 else { continue }
            map[olds[0]] = news[0]
            taken[news[0]] = true
        }

        // 4. Общего текста заметно.
        greedy { $0.dice >= weak || $0.containment >= contained }

        // 5. Одна на одну между сопоставленными соседями.
        var overlap = Set<Int>()
        for score in scores where score.dice >= 0.05 || score.containment >= 0.1 { overlap.insert(score.old &* 1_000_003 &+ score.new) }
        fillSingleGaps(&map, taken: &taken, newCount: new.count) { overlap.contains($0 &* 1_000_003 &+ $1) }

        return Result(map: map, moved: moved(map))
    }

    struct Score {
        let old: Int
        let new: Int
        let dice: Double
        let containment: Double
    }

    /// Пары глав с общей черепицей — по убыванию сходства. Черепица, что есть больше
    /// чем в восьми главах (шапка «Примечание автора», подпись), не считается.
    static func similarity(_ old: [Int: Set<UInt64>], _ new: [Int: Set<UInt64>]) -> [Score] {
        guard !old.isEmpty, !new.isEmpty else { return [] }
        var index: [UInt64: [Int]] = [:]
        for (chapter, shingles) in new {
            for shingle in shingles { index[shingle, default: []].append(chapter) }
        }
        var scores: [Score] = []
        for (chapter, shingles) in old where !shingles.isEmpty {
            var common: [Int: Int] = [:]
            for shingle in shingles {
                guard let chapters = index[shingle], chapters.count <= 8 else { continue }
                for other in chapters { common[other, default: 0] += 1 }
            }
            for (other, count) in common {
                let a = shingles.count, b = new[other]?.count ?? 0
                guard a + b > 0 else { continue }
                scores.append(Score(old: chapter, new: other, dice: 2 * Double(count) / Double(a + b),
                                    containment: Double(count) / Double(max(min(a, b), 1))))
            }
        }
        return scores.sorted { ($0.dice, $1.old, $1.new) > ($1.dice, $0.old, $0.new) }
    }

    /// Между двумя сопоставленными по порядку парами осталось ровно по одной главе с
    /// каждой стороны — это одна и та же глава.
    static func fillSingleGaps(_ map: inout [Int?], taken: inout [Bool], newCount: Int, related: (Int, Int) -> Bool) {
        var anchors: [(Int, Int)] = [(-1, -1)]
        for (old, new) in map.enumerated() {
            guard let new else { continue }
            if new > anchors.last!.1 { anchors.append((old, new)) }
        }
        anchors.append((map.count, newCount))
        for index in 1..<anchors.count {
            let (oldLow, newLow) = anchors[index - 1]
            let (oldHigh, newHigh) = anchors[index]
            let olds = ((oldLow + 1)..<max(oldHigh, oldLow + 1)).filter { map[$0] == nil }
            let news = ((newLow + 1)..<max(newHigh, newLow + 1)).filter { !taken[$0] }
            guard olds.count == 1, news.count == 1 else { continue }
            // Внутри промежутка не должно быть пар, ушедших в другое место.
            let span = (oldLow + 1)..<oldHigh
            guard span.allSatisfy({ map[$0] == nil }), related(olds[0], news[0]) else { continue }
            map[olds[0]] = news[0]
            taken[news[0]] = true
        }
    }

    /// Пары не из самой длинной цепочки по порядку — переставлены.
    static func moved(_ map: [Int?]) -> Set<Int> {
        let pairs = map.enumerated().compactMap { old, new in new.map { (old, $0) } }
        let chain = Set(SequenceDiff.longestIncreasing(pairs).map(\.0))
        return Set(pairs.map(\.0).filter { !chain.contains($0) })
    }
}
