import Foundation

// MARK: - Подстрочник: выравнивание слово ↔ слово (ADR-107)

/// Откуда глосса: нашлась в переводе предложения (форма из контекста), взята из перевода
/// слова отдельно (словарная форма — значение может быть не то) или дала модель на устройстве.
public enum GlossSource: String, Sendable, Codable, Hashable {
    case aligned = "a"
    case dictionary = "d"
    case model = "m"
}

/// Единица подстрочника: слово или выражение, над которым стоит одна глосса.
public struct GlossUnit: Sendable, Hashable, Codable {
    /// Номера слов предложения.
    public var tokens: [Int]
    /// Что переводить отдельно: лемма слова или словарная форма выражения.
    public var lookup: String
    public var phrase: GlossPhrase.Kind?
    public var wordClass: GlossWordClass

    public init(tokens: [Int], lookup: String, phrase: GlossPhrase.Kind? = nil, wordClass: GlossWordClass) {
        self.tokens = tokens
        self.lookup = lookup
        self.phrase = phrase
        self.wordClass = wordClass
    }

    /// Ключ в кэше переводов слов (общем с Word Wise), «знаю» и словарике.
    public var key: String { WordWiseKey.make(lookup) }
    public var isPhrase: Bool { phrase != nil }
}

/// Глосса единицы.
public struct GlossEntry: Sendable, Hashable, Codable {
    public var text: String
    public var source: GlossSource

    public init(text: String, source: GlossSource) {
        self.text = text
        self.source = source
    }
}

/// Выравнивание без модели. Системный переводчик не говорит, какое слово перевода
/// соответствует какому слову оригинала, поэтому опора — перевод каждого слова
/// отдельно: ищем его в переводе предложения (по лемме или общему началу слова —
/// у русского формы различаются окончаниями) и берём оттуда форму, которая стоит в
/// контексте («light» → «свет» → «…выключил свет…»). Порядок слов помогает разрешить
/// спор: при равном совпадении выигрывает слово перевода, стоящее примерно там же.
public enum GlossAligner {
    /// Слово перевода предложения.
    public struct Target: Sendable, Hashable {
        public var surface: String
        public var lemma: String?

        public init(surface: String, lemma: String? = nil) {
            self.surface = surface
            self.lemma = lemma
        }
    }

    /// Результат по предложению: глосса на единицу (по номеру) и надёжность — доля
    /// знаменательных слов, нашедшихся в переводе.
    public struct Result: Sendable, Equatable {
        public var glosses: [Int: GlossEntry]
        public var reliability: Double
    }

    /// Ниже этой доли выравнивание ненадёжно: предложение отдаётся модели, если она есть.
    public static let reliableShare = 0.6

    /// - Parameters:
    ///   - units: единицы предложения по порядку.
    ///   - dictionary: перевод `lookup` каждой единицы отдельно (ключ — `GlossUnit.key`),
    ///     уже размеченный на слова перевода; пусто — перевода нет.
    ///   - shortDictionary: тот же перевод для показа (короткая подсказка, как у Word Wise).
    ///   - target: слова перевода предложения по порядку.
    public static func align(
        units: [GlossUnit], dictionary: [String: [Target]], shortDictionary: [String: String], target: [Target]
    ) -> Result {
        struct Pair {
            let unit: Int
            let targets: [Int]
            let score: Double
        }
        var pairs: [Pair] = []
        let unitCount = max(units.count - 1, 1)
        let targetCount = max(target.count - 1, 1)
        for (unitIndex, unit) in units.enumerated() {
            guard let words = dictionary[unit.key], !words.isEmpty else { continue }
            let expected = Double(unitIndex) / Double(unitCount)
            // Каждое слово перевода единицы — к лучшему слову перевода предложения.
            var matched: [Int] = []
            var quality = 0.0
            // Перевод — одни короткие слова («he» → «он», «in» → «в»): ищем их, но только точно.
            let meaningful = words.filter { !isFiller($0.surface) }
            let exactOnly = meaningful.isEmpty
            for word in exactOnly ? words : meaningful {
                var best: (index: Int, score: Double)?
                for (index, candidate) in target.enumerated() {
                    let score = similarity(word, candidate)
                    guard score > 0, !exactOnly || score >= 2.5 else { continue }
                    let position = Double(index) / Double(targetCount)
                    let total = score - abs(position - expected) * 0.8
                    if best == nil || total > best!.score { best = (index, total) }
                }
                if let best {
                    matched.append(best.index)
                    quality += best.score
                }
            }
            guard !matched.isEmpty else { continue }
            pairs.append(Pair(unit: unitIndex, targets: Array(Set(matched)).sorted(), score: quality / Double(matched.count)))
        }

        // Жадно: лучшие пары первыми, слово перевода — одной единице.
        var used = Set<Int>()
        var glosses: [Int: GlossEntry] = [:]
        for pair in pairs.sorted(by: { $0.score > $1.score }) {
            let free = pair.targets.filter { !used.contains($0) }
            guard !free.isEmpty else { continue }
            used.formUnion(free)
            // Несколько слов перевода — их отрезок по порядку предложения («присматривал за»).
            // Слова перевода далеко друг от друга — это уже не одна глосса: берём первое.
            let span = free.last! - free.first! > 4
                ? [free.first!]
                : (free.first!...free.last!).filter { free.contains($0) || isFiller(target[$0].surface) }
            // Короткие слова перевода единицы, стоящие вплотную к найденному («за» в
            // «присматривать за»), входят в глоссу.
            var widened = span
            let fillers = Set((dictionary[units[pair.unit].key] ?? []).map { fold($0.surface) }.filter { isFiller($0) })
            if let last = widened.last, last + 1 < target.count, !used.contains(last + 1),
               fillers.contains(fold(target[last + 1].surface)) {
                used.insert(last + 1)
                widened.append(last + 1)
            }
            if let first = widened.first, first > 0, !used.contains(first - 1), fillers.contains(fold(target[first - 1].surface)) {
                used.insert(first - 1)
                widened.insert(first - 1, at: 0)
            }
            let text = widened.map { target[$0].surface }.joined(separator: " ")
            glosses[pair.unit] = GlossEntry(text: text, source: .aligned)
        }

        var content = 0
        var found = 0
        for (index, unit) in units.enumerated() where unit.wordClass.isContent || unit.isPhrase || unit.wordClass == .unknown {
            content += 1
            if glosses[index] != nil { found += 1 }
        }
        // Не нашлось в переводе предложения — словарная форма, но только у знаменательных
        // слов: «of», «to» отдельно переводятся наугад.
        for (index, unit) in units.enumerated() where glosses[index] == nil && !unit.wordClass.isFunction {
            if let text = shortDictionary[unit.key], !text.isEmpty {
                glosses[index] = GlossEntry(text: text, source: .dictionary)
            }
        }
        return Result(glosses: glosses, reliability: content == 0 ? 1 : Double(found) / Double(content))
    }

    /// Похожесть двух слов перевода: 3 — одна лемма, 2 — одно слово, 1 — общее начало
    /// (у русского: «свет» — «света», «бежал» — «бежать»). 0 — разные.
    static func similarity(_ a: Target, _ b: Target) -> Double {
        let left = fold(a.surface)
        let right = fold(b.surface)
        guard !left.isEmpty, !right.isEmpty else { return 0 }
        if let la = a.lemma.map(fold), let lb = b.lemma.map(fold), la == lb { return 3 }
        if left == right { return 2.5 }
        if let lb = b.lemma.map(fold), lb == left { return 2.5 }
        if let la = a.lemma.map(fold), la == right { return 2.5 }
        return stemsMatch(left, right) ? 1.5 : 0
    }

    /// Общее начало: всё короткое слово (не короче трёх букв) или не меньше четырёх букв
    /// и шести десятых короткого слова.
    static func stemsMatch(_ a: String, _ b: String) -> Bool {
        let x = Array(a)
        let y = Array(b)
        let shorter = min(x.count, y.count)
        guard shorter >= 3 else { return false }
        var common = 0
        while common < shorter, x[common] == y[common] { common += 1 }
        if common == shorter { return true }
        return common >= 4 && Double(common) >= Double(shorter) * 0.6
    }

    static func fold(_ word: String) -> String {
        word.lowercased().replacingOccurrences(of: "ё", with: "е")
            .trimmingCharacters(in: .punctuationCharacters.union(.whitespaces))
    }

    /// Короткие служебные слова перевода: «to» в «to run» или частица «бы» не ищутся
    /// сами по себе, но внутри отрезка глоссы остаются.
    static func isFiller(_ word: String) -> Bool {
        let folded = fold(word)
        return folded.count <= 2 || ["the", "to", "a", "an", "бы", "же", "ли", "себя"].contains(folded)
    }
}
