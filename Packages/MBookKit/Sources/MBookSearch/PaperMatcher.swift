import Foundation
import MBookDomain
import MBookTypeset

/// «Бумага ↔ экран» (ADR-097): кусок текста бумажной страницы (распознанный камерой,
/// с фото или введённый руками) → то же место в электронной книге.
///
/// Распознанный текст неточен: буквы путаются («н» ↔ «и», «rn» ↔ «m»), слова рвутся
/// переносом, колонтитул и номер страницы попадают в текст, другое издание расходится
/// в словах. Поэтому сравниваются не строки, а слова по основе (с допуском в одну
/// букву у длинных) и их пары подряд и через одно (шинглы): несколько ошибок
/// выбивают несколько пар, а не всё совпадение. Лучшее место — окно текста книги
/// длиной с фрагмент, где совпало больше всего.

/// Фрагмент бумажной страницы, разобранный для сравнения.
public struct PaperFragment: Sendable, Equatable {
    /// Основы слов по порядку.
    public let keys: [String]
    /// Исходный текст после склейки переносов.
    public let text: String

    /// Меньше слов — не искать: на пять слов найдётся что угодно.
    public static let minimumWords = 6

    public init(_ raw: String) {
        let joined = Self.joinHyphenation(Self.dropRunningHeads(raw))
        text = joined
        keys = SearchFolding.tokens(in: joined).compactMap { token in
            // Номер страницы и цифры колонтитула — не текст книги.
            guard token.folded.unicodeScalars.contains(where: { CharacterSet.letters.contains($0) }) else { return nil }
            return PaperMatcher.key(token.folded)
        }
    }

    public var isUsable: Bool { keys.count >= Self.minimumWords }

    /// Колонтитул и номер страницы — первая и последняя строки снимка, если они
    /// короткие и целиком прописные или из одних цифр («124 ГЛАВА ВТОРАЯ», «— 37 —»).
    static func dropRunningHeads(_ text: String) -> String {
        var lines = text.components(separatedBy: "\n")
        func isHead(_ line: String) -> Bool {
            let words = line.split(whereSeparator: \.isWhitespace)
            guard !words.isEmpty, words.count <= 6 else { return words.isEmpty }
            let letters = line.filter(\.isLetter)
            return letters.isEmpty || (letters.count >= 2 && letters.allSatisfy(\.isUppercase))
        }
        while lines.count > 1, let first = lines.first, isHead(first) { lines.removeFirst() }
        while lines.count > 1, let last = lines.last, isHead(last) { lines.removeLast() }
        return lines.joined(separator: "\n")
    }

    /// «сло-\nво» → «слово», «сло- во» тоже (так OCR иногда отдаёт перенос в строке).
    /// Дефис между буквами без разрыва строки («из-за») остаётся.
    static func joinHyphenation(_ text: String) -> String {
        let pattern = #"(\p{L})[-‐‑¬][ \t]*\r?\n[ \t]*(\p{Ll})"#
        let soft = text.replacingOccurrences(of: "\u{00AD}", with: "")
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return soft }
        let range = NSRange(location: 0, length: (soft as NSString).length)
        return regex.stringByReplacingMatches(in: soft, range: range, withTemplate: "$1$2")
    }

    /// Самые различающие слова — для отбора кандидатов в полнотекстовом индексе:
    /// длинные, без повторов. Коротких «что», «это» и так везде полно.
    public func queryStems(limit: Int = 14) -> [String] {
        var seen = Set<String>()
        let unique = keys.filter { $0.count >= 4 && seen.insert($0).inserted }
        // Длиннее — реже; при равной длине — порядок фрагмента.
        let ranked = unique.enumerated().sorted { ($0.element.count, -$0.offset) > ($1.element.count, -$1.offset) }
        return ranked.prefix(limit).map(\.element)
    }
}

/// Кусок текста книги, где может быть фрагмент: несколько соседних кусков индекса
/// одной главы. `segments` — смещение в тексте главы (как `ReadingLocator`) и текст.
public struct PaperPassage: Sendable, Equatable {
    public let bookID: UUID
    public let spineIndex: Int
    public let segments: [TextChunk]

    public init(bookID: UUID, spineIndex: Int, segments: [TextChunk]) {
        self.bookID = bookID
        self.spineIndex = spineIndex
        self.segments = segments.sorted { $0.start < $1.start }
    }
}

/// Найденное место.
public struct PaperMatch: Sendable, Hashable, Identifiable {
    public let bookID: UUID
    public let spineIndex: Int
    /// Начало совпавшего куска в тексте главы и его длина.
    public let characterOffset: Int
    public let length: Int
    /// 0…1: доля слов и пар слов фрагмента, нашедшихся подряд в окне книги.
    public let score: Double
    /// Текст книги вокруг места, совпавшее — `highlight`.
    public let context: String
    public let highlight: NSRange

    public var id: String { "\(bookID):\(spineIndex):\(characterOffset)" }

    /// Для перехода в читалке: подсветка начала совпавшего — как у поиска.
    public var searchHit: SearchHit {
        SearchHit(spineIndex: spineIndex, characterOffset: characterOffset, length: min(length, 400), snippet: context, highlight: highlight)
    }
}

public enum PaperMatcher {
    /// Итог поиска.
    public enum Verdict: Sendable, Equatable {
        /// Уверенно: одно место заметно лучше остальных.
        case found(PaperMatch)
        /// Не уверены — 2–3 места на выбор, лучшее первым.
        case candidates([PaperMatch])
        case notFound
    }

    /// Уверенно — от этой оценки и с отрывом от второго места.
    static let confidentScore = 0.5
    static let confidentMargin = 0.15
    /// Кандидат — от этой оценки: ниже — совпали случайные слова.
    static let candidateScore = 0.2
    static let candidateLimit = 3

    /// Основа слова для сравнения: та же, что у поиска по библиотеке, но не короче
    /// трёх букв и обрезанная до семи — разные окончания и суффиксы не мешают.
    static func key(_ folded: String) -> String {
        let stem = folded.count > 4 ? LibraryQuery.stem(folded) : folded
        return String(stem.prefix(7))
    }

    // MARK: - Сопоставление

    /// Места кандидатов, лучшие первыми; одно место из перекрывающихся кусков — один раз.
    public static func rank(_ fragment: PaperFragment, in passages: [PaperPassage]) -> [PaperMatch] {
        guard fragment.isUsable else { return [] }
        let model = FragmentModel(fragment.keys)
        var matches: [PaperMatch] = []
        for passage in passages {
            if let match = bestWindow(model, in: passage) { matches.append(match) }
        }
        matches.sort { $0.score > $1.score }
        var result: [PaperMatch] = []
        for match in matches where !result.contains(where: { overlaps($0, match) }) {
            result.append(match)
        }
        return result
    }

    /// Ранжирование и решение: уверенно, на выбор или ничего.
    public static func verdict(_ fragment: PaperFragment, in passages: [PaperPassage]) -> Verdict {
        verdict(rank(fragment, in: passages))
    }

    public static func verdict(_ ranked: [PaperMatch]) -> Verdict {
        let good = ranked.filter { $0.score >= candidateScore }
        guard let best = good.first else { return .notFound }
        let second = good.dropFirst().first?.score ?? 0
        if best.score >= confidentScore, best.score - second >= confidentMargin { return .found(best) }
        return .candidates(Array(good.prefix(candidateLimit)))
    }

    static func overlaps(_ a: PaperMatch, _ b: PaperMatch) -> Bool {
        guard a.bookID == b.bookID, a.spineIndex == b.spineIndex else { return false }
        let gap = max(a.length, b.length, 200)
        return abs(a.characterOffset - b.characterOffset) < gap
    }

    /// Фрагмент в виде словаря: номер каждой основы, сколько раз встречается каждая
    /// основа и каждая пара (подряд и через одно слово).
    struct FragmentModel {
        let ids: [Int]
        let vocabulary: [String: Int]
        /// Основы по длине — для нестрогого сравнения.
        let byLength: [Int: [(key: String, id: Int)]]
        let unigramCount: [Int: Int]
        let pairCount: [Int: Int]
        let totalPairs: Int

        init(_ keys: [String]) {
            var vocabulary: [String: Int] = [:]
            ids = keys.map { key in
                if let id = vocabulary[key] { return id }
                let id = vocabulary.count
                vocabulary[key] = id
                return id
            }
            self.vocabulary = vocabulary
            byLength = Dictionary(grouping: vocabulary.map { (key: $0.key, id: $0.value) }, by: { $0.key.count })
            unigramCount = ids.reduce(into: [:]) { $0[$1, default: 0] += 1 }
            var pairs: [Int: Int] = [:]
            for i in ids.indices {
                if i + 1 < ids.count { pairs[Self.pair(ids[i], ids[i + 1]), default: 0] += 1 }
                if i + 2 < ids.count { pairs[Self.pair(ids[i], ids[i + 2]), default: 0] += 1 }
            }
            pairCount = pairs
            totalPairs = pairs.values.reduce(0, +)
        }

        static func pair(_ a: Int, _ b: Int) -> Int { a << 20 | b }

        /// Слово книги → номер основы фрагмента: точно, а у длинных — с одной ошибкой
        /// распознавания (буква лишняя, пропущенная или другая).
        func id(of key: String) -> Int? {
            if let id = vocabulary[key] { return id }
            guard key.count >= 5 else { return nil }
            for length in (key.count - 1)...(key.count + 1) {
                for candidate in byLength[length] ?? [] where PaperMatcher.withinOneEdit(candidate.key, key) {
                    return candidate.id
                }
            }
            return nil
        }
    }

    /// Лучшее окно в куске книги: длиной с фрагмент (с запасом на вставки и пропуски),
    /// скользит по словам; оценка — полусумма долей совпавших слов и пар.
    static func bestWindow(_ model: FragmentModel, in passage: PaperPassage) -> PaperMatch? {
        // Слова куска с их местом в главе.
        struct Word { let id: Int?; let start: Int; let end: Int; let segment: Int }
        var words: [Word] = []
        var cache: [String: Int?] = [:]
        for (segmentIndex, segment) in passage.segments.enumerated() {
            for token in SearchFolding.tokens(in: segment.text) {
                let key = Self.key(token.folded)
                let id: Int?
                if let cached = cache[key] {
                    id = cached
                } else {
                    id = model.id(of: key)
                    cache[key] = id
                }
                words.append(Word(id: id, start: segment.start + token.range.location,
                                  end: segment.start + token.range.location + token.range.length, segment: segmentIndex))
            }
        }
        guard !words.isEmpty, words.contains(where: { $0.id != nil }) else { return nil }

        let n = model.ids.count
        let width = min(words.count, n + max(3, n / 4))
        // Пары, начинающиеся в позиции i.
        func pairs(at i: Int) -> [Int] {
            guard let a = words[i].id else { return [] }
            var result: [Int] = []
            if i + 1 < words.count, let b = words[i + 1].id { result.append(FragmentModel.pair(a, b)) }
            if i + 2 < words.count, let b = words[i + 2].id { result.append(FragmentModel.pair(a, b)) }
            return result
        }

        var uni: [Int: Int] = [:]
        var bi: [Int: Int] = [:]
        var matchedUni = 0
        var matchedBi = 0
        func addWord(_ i: Int, _ sign: Int) {
            guard let id = words[i].id else { return }
            let limit = model.unigramCount[id] ?? 0
            let before = min(uni[id, default: 0], limit)
            uni[id, default: 0] += sign
            matchedUni += min(uni[id, default: 0], limit) - before
            for pair in pairs(at: i) {
                guard let limit = model.pairCount[pair] else { continue }
                let before = min(bi[pair, default: 0], limit)
                bi[pair, default: 0] += sign
                matchedBi += min(bi[pair, default: 0], limit) - before
            }
        }
        func score() -> Double {
            let u = Double(matchedUni) / Double(max(n, 1))
            let b = Double(matchedBi) / Double(max(model.totalPairs, 1))
            return 0.4 * u + 0.6 * b
        }

        for i in 0..<width { addWord(i, 1) }
        var best = (score: score(), start: 0)
        var start = 0
        while start + width < words.count {
            addWord(start, -1)
            addWord(start + width, 1)
            start += 1
            let value = score()
            if value > best.score { best = (value, start) }
        }
        guard best.score > 0 else { return nil }

        // Совпавшее — от первого до последнего слова окна, стоящего в совпавшей паре:
        // одиночное общее слово на краю окна («глава» из колонтитула, «и» из соседнего
        // абзаца) границу не сдвигает.
        let range = best.start..<min(best.start + width, words.count)
        var anchored: [Int] = []
        for i in range {
            guard let a = words[i].id else { continue }
            for step in 1...2 where i + step < range.upperBound {
                if let b = words[i + step].id, model.pairCount[FragmentModel.pair(a, b)] != nil {
                    anchored.append(i)
                    anchored.append(i + step)
                }
            }
        }
        let mapped = range.filter { words[$0].id != nil }
        guard let firstIndex = anchored.min() ?? mapped.first, let lastIndex = anchored.max() ?? mapped.last else { return nil }
        let first = words[firstIndex], last = words[lastIndex]
        let (context, highlight) = Self.context(passage, from: first.start, to: last.end)
        return PaperMatch(
            bookID: passage.bookID, spineIndex: passage.spineIndex, characterOffset: first.start,
            length: last.end - first.start, score: min(best.score, 1), context: context, highlight: highlight
        )
    }

    /// Текст куска вокруг совпавшего: немного до, начало совпавшего — для списка кандидатов.
    static func context(_ passage: PaperPassage, from start: Int, to end: Int) -> (String, NSRange) {
        var text = ""
        var offsets: [(chapter: Int, local: Int)] = []
        for segment in passage.segments {
            if !text.isEmpty {
                text += " "
            }
            offsets.append((segment.start, (text as NSString).length))
            text += segment.text.replacingOccurrences(of: "\n", with: " ")
        }
        func local(_ chapterOffset: Int) -> Int {
            let segment = offsets.last { $0.chapter <= chapterOffset } ?? offsets[0]
            return segment.local + chapterOffset - segment.chapter
        }
        let string = text as NSString
        let matchStart = min(max(local(start), 0), string.length)
        let matchEnd = min(max(local(end), matchStart), string.length)
        let shown = NSRange(location: matchStart, length: min(matchEnd - matchStart, 160))
        let around = SearchSnippet.make(text: text, around: shown, highlights: [shown])
        return (around.text, around.highlights.first ?? NSRange(location: 0, length: 0))
    }

    /// Расстояние Левенштейна не больше единицы — без матрицы.
    static func withinOneEdit(_ a: String, _ b: String) -> Bool {
        let x = Array(a.unicodeScalars), y = Array(b.unicodeScalars)
        if abs(x.count - y.count) > 1 { return false }
        var i = 0, j = 0, edits = 0
        while i < x.count, j < y.count {
            if x[i] == y[j] {
                i += 1
                j += 1
                continue
            }
            edits += 1
            if edits > 1 { return false }
            if x.count > y.count {
                i += 1
            } else if x.count < y.count {
                j += 1
            } else {
                i += 1
                j += 1
            }
        }
        return edits + (x.count - i) + (y.count - j) <= 1
    }
}
