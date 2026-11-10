import Foundation
import MBookTypeset

// MARK: - Табель о рангах (ADR-120)

/// Табель о рангах для года книги: 14 классов, в каждом — гражданские, военные
/// (армия, кавалерия, казаки), флотские и придворные чины и обращение. Лестница
/// строится из статей словаря (раздел «Чины»), поэтому карточка и лестница не
/// расходятся. Реформа 1884 года сдвинула армейских обер-офицеров на класс вверх
/// и упразднила майора — у книги после 1884 года лестница уже такая.
public struct RankLadder: Sendable, Equatable {
    public struct Row: Sendable, Equatable, Identifiable {
        public let rankClass: Int
        public var civil: [String] = []
        public var military: [String] = []
        public var navy: [String] = []
        public var court: [String] = []
        /// «ваше благородие» и т. п.
        public var address: String?
        public var id: Int { rankClass }

        public var isEmpty: Bool { civil.isEmpty && military.isEmpty && navy.isEmpty && court.isEmpty }
    }

    public let year: Int?
    public let rows: [Row]

    /// Римская цифра класса.
    public static func roman(_ value: Int) -> String {
        let table: [(Int, String)] = [(10, "X"), (9, "IX"), (5, "V"), (4, "IV"), (1, "I")]
        var rest = value
        var result = ""
        for (number, letters) in table {
            while rest >= number {
                result += letters
                rest -= number
            }
        }
        return result
    }

    /// Класс чина в год книги: после 1884 года — новый, если он другой.
    public static func effectiveClass(of entry: RealiaEntry, year: Int?) -> Int? {
        guard let rank = entry.rank, rank.track != .address, let classes = rank.classes,
              classes.lowerBound == classes.upperBound else { return nil }
        if let year, year >= 1884, let after = rank.after1884 { return after }
        return classes.lowerBound
    }

    /// Лестница по словарю. Год неизвестен — лестница до 1884 года со всеми чинами.
    public static func make(dictionary: RealiaDictionary, year: Int?) -> RankLadder {
        var rows = (1...14).map { Row(rankClass: $0) }
        for entry in dictionary.entries {
            guard let rank = entry.rank else { continue }
            if rank.track == .address {
                guard let classes = rank.classes else { continue }
                for value in classes where rows[value - 1].address == nil { rows[value - 1].address = entry.title }
                continue
            }
            guard let value = effectiveClass(of: entry, year: year), entry.isCurrent(in: year) else { continue }
            switch rank.track {
            case .civil: rows[value - 1].civil.append(entry.title)
            case .army, .cossack: rows[value - 1].military.append(entry.title)
            case .navy: rows[value - 1].navy.append(entry.title)
            case .court: rows[value - 1].court.append(entry.title)
            case .address: break
            }
        }
        return RankLadder(year: year, rows: rows)
    }

    /// Обращение к чину этого класса.
    public func address(forClass value: Int) -> String? {
        rows.first { $0.rankClass == value }?.address
    }
}

// MARK: - Кто кого старше

/// Персонаж с чином, найденным в прочитанном тексте.
public struct RankedPerson: Sendable, Hashable, Identifiable {
    public let name: String
    public let entryID: String
    public let rankTitle: String
    /// Класс в год книги; nil — вне Табели (унтер-офицер, юнкер).
    public let rankClass: Int?
    /// Сколько раз чин назван рядом с именем.
    public let mentions: Int
    public var id: String { name }
}

/// Чины персонажей — только из уже прочитанного текста: «майор Ковалёв»,
/// «Тушин, капитан». Имена — из списка «Имена» (`NameIndex`), чины — из словаря.
public enum RankAttribution {
    /// `chapters` — тексты глав, уже обрезанные по месту чтения.
    public static func persons(
        chapters: [(spine: Int, text: String)],
        names: [NameIndex.Entry],
        matcher: RealiaMatcher,
        year: Int?
    ) -> [RankedPerson] {
        let dictionary = matcher.dictionary
        let candidates = names.filter { name in
            // Имя, которое само — чин («Капитан» как прозвище), не годится.
            let normalized = RealiaDictionary.normalize(name.name)
            return dictionary.phrases[normalized] == nil && !dictionary.stopWords.contains(normalized)
        }
        guard !candidates.isEmpty else { return [] }
        var tallies: [String: [String: Int]] = [:]

        for chapter in chapters where !chapter.text.isEmpty {
            let string = chapter.text as NSString
            let tokens = RealiaMatcher.tokens(in: string)
            let starts = Dictionary(tokens.enumerated().map { ($1.range.location, $0) }, uniquingKeysWith: { first, _ in first })
            for match in matcher.matches(in: chapter.text) {
                guard let entry = dictionary.entry(match.entryID), let rank = entry.rank, rank.track != .address,
                      let first = starts[match.plainOffset] else { continue }
                var last = first
                while last + 1 < tokens.count, tokens[last + 1].range.location < match.plainOffset + match.plainLength { last += 1 }
                var person: NameIndex.Entry?
                // «майор Ковалёв»: сразу за чином — имя.
                if last + 1 < tokens.count, tokens[last + 1].isCapitalized,
                   RealiaMatcher.isWordGap(between: tokens[last], and: tokens[last + 1], in: string) {
                    person = name(of: string.substring(with: tokens[last + 1].range), among: candidates)
                }
                // «Тушин, капитан артиллерии»: имя, запятая, чин.
                if person == nil, first > 0, tokens[first - 1].isCapitalized,
                   isCommaGap(between: tokens[first - 1], and: tokens[first], in: string) {
                    person = name(of: string.substring(with: tokens[first - 1].range), among: candidates)
                }
                guard let person else { continue }
                tallies[person.name, default: [:]][entry.id, default: 0] += 1
            }
        }

        let people = tallies.compactMap { name, ranks -> RankedPerson? in
            let best = ranks.max { left, right in
                if left.value != right.value { return left.value < right.value }
                // Поровну — выше чин (меньше класс): производство вверх вероятнее.
                let leftClass = dictionary.entry(left.key).flatMap { RankLadder.effectiveClass(of: $0, year: year) } ?? 99
                let rightClass = dictionary.entry(right.key).flatMap { RankLadder.effectiveClass(of: $0, year: year) } ?? 99
                return (leftClass, left.key) > (rightClass, right.key)
            }
            guard let best, let entry = dictionary.entry(best.key) else { return nil }
            return RankedPerson(name: name, entryID: entry.id, rankTitle: entry.title,
                                rankClass: RankLadder.effectiveClass(of: entry, year: year),
                                mentions: ranks.values.reduce(0, +))
        }
        return people.sorted { ($0.rankClass ?? 99, -$0.mentions, $0.name) < ($1.rankClass ?? 99, -$1.mentions, $1.name) }
    }

    /// Кто старше чина этого класса, кто вровень, кто младше.
    public static func compare(_ people: [RankedPerson], toClass value: Int)
        -> (senior: [RankedPerson], equal: [RankedPerson], junior: [RankedPerson]) {
        let ranked = people.filter { $0.rankClass != nil }
        return (ranked.filter { $0.rankClass! < value }, ranked.filter { $0.rankClass! == value },
                ranked.filter { $0.rankClass! > value })
    }

    private static func name(of word: String, among names: [NameIndex.Entry]) -> NameIndex.Entry? {
        let lower = RealiaDictionary.normalize(word)
        let stem = RealiaDictionary.normalize(BookSearch.stem(word))
        return names.first { entry in
            let entryStem = RealiaDictionary.normalize(entry.stem)
            return entryStem == stem || (lower.hasPrefix(entryStem) && lower.count - entryStem.count <= 3)
        }
    }

    private static func isCommaGap(between left: RealiaToken, and right: RealiaToken, in string: NSString) -> Bool {
        let start = left.range.location + left.range.length
        let gap = string.substring(with: NSRange(location: start, length: right.range.location - start))
        return gap.trimmingCharacters(in: .whitespaces) == "," && gap.count <= 3
    }
}
