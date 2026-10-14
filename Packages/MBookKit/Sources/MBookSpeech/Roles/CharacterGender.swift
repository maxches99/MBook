import Foundation
import MBookTypeset

/// Голоса за пол персонажа из разных примет. Решает перевес: одна «сказала»
/// против одной «сказал» — не решение, а повод спросить модель или оставить «не знаю».
public struct GenderVotes: Codable, Sendable, Equatable {
    public var male: Double
    public var female: Double

    public init(male: Double = 0, female: Double = 0) {
        self.male = male
        self.female = female
    }

    public mutating func add(_ gender: VoiceGender, weight: Double) {
        switch gender {
        case .male: male += weight
        case .female: female += weight
        }
    }

    public mutating func add(_ other: GenderVotes) {
        male += other.male
        female += other.female
    }

    /// Пол, если перевес заметный: хотя бы полголоса и вдвое больше другого.
    public var resolved: VoiceGender? {
        if male >= 0.5, male >= female * 2 { return .male }
        if female >= 0.5, female >= male * 2 { return .female }
        return nil
    }
}

public enum CharacterGenders {
    /// Вес примет: прямая ремарка («сказала Наташа») надёжнее всего; чередование,
    /// модель и форма имени — подсказки.
    static func weight(_ source: LineAttribution.Source?) -> Double {
        switch source {
        case .remark, .colon: 1
        case .alternation: 0.5
        case .model: 0.7
        case nil: 0
        }
    }

    /// Пол из реплик, где известны и говорящий, и пол («сказала Наташа», «she said» после чередования).
    public static func votes(from attributions: [LineAttribution]) -> [String: GenderVotes] {
        var result: [String: GenderVotes] = [:]
        for attribution in attributions {
            guard let speaker = attribution.speaker, let gender = attribution.gender else { continue }
            result[speaker, default: GenderVotes()].add(gender, weight: weight(attribution.source))
        }
        return result
    }

    static let maleTitles: Set<String> = [
        "mr", "sir", "lord", "monsieur", "herr", "signor", "señor", "господин", "граф", "князь", "барон", "мистер", "месье",
        "пан", "king", "prince", "duke", "father", "uncle", "brother", "дядя", "брат", "отец",
    ]
    static let femaleTitles: Set<String> = [
        "mrs", "miss", "ms", "lady", "madame", "mme", "mademoiselle", "frau", "signora", "señora", "госпожа", "графиня",
        "княгиня", "княжна", "баронесса", "миссис", "мисс", "мадам", "пани", "queen", "princess", "duchess", "mother",
        "aunt", "sister", "тётя", "тетя", "сестра", "мать",
    ]

    /// Обращения перед именем: «Mr. Darcy», «Miss Bennet», «графиня Ростова».
    public static func titleVotes(in text: String, names: NameMatcher) -> [String: GenderVotes] {
        var result: [String: GenderVotes] = [:]
        let words = SpeakerAttribution.tokens(text)
        guard words.count > 1 else { return result }
        for index in 0..<(words.count - 1) {
            let title = words[index].lower
            let male = maleTitles.contains(title)
            guard male || femaleTitles.contains(title), let entry = names.entry(forWord: words[index + 1].text) else { continue }
            var votes = result[entry.stem.lowercased(), default: GenderVotes()]
            // Каждое обращение — слабая примета, но их много; потолок — чтобы одна глава не решала всё.
            if male { votes.male = min(votes.male + 0.3, 3) } else { votes.female = min(votes.female + 0.3, 3) }
            result[entry.stem.lowercased()] = votes
        }
        return result
    }

    /// Форма русского имени: «Наташа», «Ростова», «Анна Павловна» — женские;
    /// «Пьер», «Болконский» — мужские. Исключения («Илья», «Никита», «Саша») — без голоса.
    public static func nameFormVote(_ name: String, language: String) -> VoiceGender? {
        guard language.hasPrefix("ru") || language.hasPrefix("uk") else { return nil }
        let lower = name.lowercased().trimmingCharacters(in: .whitespaces)
        guard let word = lower.split(separator: " ").first.map(String.init), word.count >= 3 else { return nil }
        let ambiguous: Set<String> = [
            "саша", "женя", "валя", "шура", "сима", "слава", "паша", "миша", "гриша", "петя", "ваня", "коля", "вася", "федя",
            "илья", "никита", "фома", "кузьма", "лука", "савва", "данила", "гаврила", "ерёма", "сеня", "лёша", "алёша",
            "серёжа", "володя", "дима", "костя", "толя", "юра", "боря", "витя", "митя", "николенька", "петруша",
        ]
        guard !ambiguous.contains(word) else { return nil }
        if word.hasSuffix("ова") || word.hasSuffix("ева") || word.hasSuffix("ина") || word.hasSuffix("ская")
            || word.hasSuffix("цкая") || word.hasSuffix("ая") { return .female }
        if word.hasSuffix("ов") || word.hasSuffix("ев") || word.hasSuffix("ин") || word.hasSuffix("ский")
            || word.hasSuffix("цкий") || word.hasSuffix("ой") { return .male }
        if word.hasSuffix("а") || word.hasSuffix("я") { return .female }
        if let final = word.last, !"аеёиоуыэюяьй".contains(final) { return .male }
        return nil
    }

    /// Метка связи из «Связей» (ADR-064): «сестра», «mother», «husband» — пол того, о ком она.
    public static func relationVote(label: String) -> VoiceGender? {
        let words = Set(SpeakerAttribution.tokens(label).map(\.lower))
        let female: Set<String> = [
            "sister", "mother", "wife", "daughter", "aunt", "grandmother", "niece", "girlfriend", "fiancée", "queen", "princess",
            "сестра", "мать", "мама", "жена", "дочь", "тётя", "тетя", "бабушка", "племянница", "невеста", "возлюбленная",
            "подруга", "княжна", "графиня", "мачеха", "вдова", "служанка", "горничная", "няня",
        ]
        let male: Set<String> = [
            "brother", "father", "husband", "son", "uncle", "grandfather", "nephew", "boyfriend", "fiancé", "king", "prince",
            "брат", "отец", "папа", "муж", "сын", "дядя", "дедушка", "племянник", "жених", "возлюбленный", "друг",
            "князь", "граф", "отчим", "вдовец", "слуга", "лакей",
        ]
        if !words.isDisjoint(with: female) { return .female }
        if !words.isDisjoint(with: male) { return .male }
        return nil
    }
}
