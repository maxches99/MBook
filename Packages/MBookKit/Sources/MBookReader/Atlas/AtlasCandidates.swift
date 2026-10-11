import Foundation
import MBookTypeset

/// Какие имена книги — места и что спрашивать у геокодера. Геокодер медленный
/// и с ограничением частоты, поэтому спрашиваем только то, что по тексту похоже
/// на место, и не больше `limit` имён.
public enum AtlasCandidates {
    public struct Candidate: Sendable, Hashable {
        public let key: String
        public let name: String
        /// Что спрашивать, по порядку: именительный падеж первым.
        public let queries: [String]
        public let score: Double
    }

    /// Похоже ли имя на место. Правила:
    /// - хотя бы дважды после предлога места («в Москве», «из Москвы», «in London»)
    ///   и это не меньше трети упоминаний — либо разметчик дважды назвал местом и
    ///   вдвое чаще, чем человеком;
    /// - рядом с глаголами речи и титулами («сказал Пьер», «князь Андрей», «Mr Darcy») —
    ///   не больше 15 % упоминаний: место не «говорит».
    public static func isPlace(_ feature: AtlasFeatures) -> Bool {
        guard feature.total >= 2 else { return false }
        let total = Double(feature.total)
        guard Double(feature.person) <= total * 0.15 else { return false }
        let byText = feature.locative >= 2 && Double(feature.locative) >= total / 3
            && feature.taggedPerson <= feature.taggedPlace + feature.locative
        let byTagger = feature.taggedPlace >= 2 && feature.taggedPlace >= feature.taggedPerson * 2
        return byText || byTagger
    }

    public static func score(_ feature: AtlasFeatures) -> Double {
        let total = Double(max(feature.total, 1))
        return Double(feature.locative + feature.taggedPlace) / total - 2 * Double(feature.person + feature.taggedPerson) / total
            + log(total) * 0.05
    }

    public static func select(_ scan: AtlasScan, language: String?, limit: Int = 60) -> [Candidate] {
        var result: [Candidate] = []
        for (number, entry) in scan.names.enumerated() where number < scan.features.count {
            let feature = scan.features[number]
            guard isPlace(feature) else { continue }
            result.append(Candidate(key: AtlasPlace.key(entry), name: entry.name,
                                    queries: queries(entry: entry, feature: feature, language: language), score: score(feature)))
        }
        return Array(result.sorted { ($0.score, $1.name) > ($1.score, $0.name) }.prefix(limit))
    }

    /// Что спрашивать у геокодера. Словарь имён хранит самую частую форму, а у места
    /// это обычно «в Москве». Поэтому первой идёт форма, хотя бы дважды стоявшая не
    /// после предлога («Москва горела»), — скорее именительный падеж. Её нет — для
    /// русского догадка по основе: «из Москвы», «за Москвой» — «Москва»; «из Парижа»,
    /// «под Парижем» — «Париж»; только «в Москве» — оба варианта. Потом форма из
    /// словаря. Не больше трёх.
    public static func queries(entry: NameIndex.Entry, feature: AtlasFeatures, language: String?) -> [String] {
        var list: [String] = []
        func add(_ query: String?) {
            guard let query, query.count >= 2, !list.contains(query) else { return }
            list.append(query)
        }
        let plain = feature.plainForms.max { ($0.value, $1.key) < ($1.value, $0.key) }
        if let plain, plain.value >= 2 {
            add(plain.key)
        } else if ["ru", "uk", "be"].contains(where: { (language ?? "").lowercased().hasPrefix($0) }) {
            let stem = BookSearch.stem(entry.name)
            let forms = Set(feature.forms.keys)
            let has = { (endings: [String]) in endings.contains { forms.contains(stem + $0) } }
            if has(["ы", "ой", "и"]) {
                add(stem + "а")
            } else if has(["а", "ом", "ем"]) {
                add(stem)
            } else if has(["е", "у", "ю"]) {
                add(stem + "а")
                add(stem)
            }
        }
        add(plain?.key)
        add(entry.name)
        return Array(list.prefix(3))
    }

    /// Персонажи для маршрута: имена, которые не места, по частоте.
    public static func characters(_ scan: AtlasScan, places: Set<String>, limit: Int = 40) -> [NameIndex.Entry] {
        Array(scan.names.enumerated().filter { number, entry in
            !places.contains(AtlasPlace.key(entry)) && (number >= scan.features.count || !isPlace(scan.features[number]))
        }.map(\.element).sorted { ($0.count, $1.name) > ($1.count, $0.name) }.prefix(limit))
    }
}
