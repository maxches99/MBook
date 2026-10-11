import Foundation
import MBookTypeset
import NaturalLanguage

/// Начальная форма слова, если его нет в словаре как есть: «Наташу» → «Наташа»,
/// «running» → «run». Морфологического словаря нет — три слоя по очереди:
/// лемма системы (`NLTagger`, тот же, что у подсказок над строкой), правила
/// окончаний для английского и русского глагола, основа имени из «Кто это?»
/// (`BookSearch.stem`) с поиском по началу ключа.
public enum WordForms {
    /// Лемма от системы: слово, язык (код) → лемма. Подменяется в тестах.
    public typealias Lemmatizer = @Sendable (_ word: String, _ language: String?) -> String?

    public static let systemLemmatizer: Lemmatizer = { word, language in
        let tagger = NLTagger(tagSchemes: [.lemma])
        tagger.string = word
        if let language { tagger.setLanguage(NLLanguage(rawValue: language), range: word.startIndex..<word.endIndex) }
        let lemma = tagger.tag(at: word.startIndex, unit: .word, scheme: .lemma).0?.rawValue
        guard let lemma, !lemma.isEmpty, !lemma.contains(where: \.isWhitespace) else { return nil }
        return lemma
    }

    static func isCyrillic(_ word: String) -> Bool {
        word.unicodeScalars.contains { (0x0400...0x04FF).contains($0.value) }
    }

    static func isLatin(_ word: String) -> Bool {
        word.unicodeScalars.contains { ("a"..."z").contains($0) || ("A"..."Z").contains($0) }
    }

    /// Кандидаты в начальную форму по правилам окончаний — по порядку правдоподобия,
    /// без самого слова. Проверяются точным поиском, поэтому лишние не вредят.
    public static func ruleCandidates(for word: String) -> [String] {
        let lower = word.lowercased()
        var result: [String] = []
        func add(_ candidate: String) {
            if candidate.count >= 2, candidate != lower, !result.contains(candidate) { result.append(candidate) }
        }
        if isLatin(lower), !isCyrillic(lower) {
            let vowels = Set("aeiouy")
            func undouble(_ stem: String) -> String? {
                guard stem.count >= 3, let last = stem.last, stem.dropLast().last == last, !vowels.contains(last) else { return nil }
                return String(stem.dropLast())
            }
            if lower.hasSuffix("'s") { add(String(lower.dropLast(2))) }
            if lower.hasSuffix("ies") { add(String(lower.dropLast(3)) + "y") }
            if lower.hasSuffix("ves") { add(String(lower.dropLast(3)) + "f"); add(String(lower.dropLast(3)) + "fe") }
            if lower.hasSuffix("es") { add(String(lower.dropLast(2))) }
            if lower.hasSuffix("s"), !lower.hasSuffix("ss") { add(String(lower.dropLast())) }
            if lower.hasSuffix("ied") { add(String(lower.dropLast(3)) + "y") }
            if lower.hasSuffix("ed") {
                let stem = String(lower.dropLast(2))
                if let single = undouble(stem) { add(single) }
                add(stem)
                add(stem + "e")
            }
            if lower.hasSuffix("ing") {
                let stem = String(lower.dropLast(3))
                if let single = undouble(stem) { add(single) }
                add(stem)
                add(stem + "e")
                if stem.hasSuffix("y") { add(String(stem.dropLast()) + "ie") }
            }
            for suffix in ["est", "er"] where lower.hasSuffix(suffix) {
                let stem = String(lower.dropLast(suffix.count))
                if let single = undouble(stem) { add(single) }
                if stem.hasSuffix("i") { add(String(stem.dropLast()) + "y") }
                add(stem)
                add(stem + "e")
            }
            if lower.hasSuffix("ly") { add(String(lower.dropLast(2))) }
        }
        if isCyrillic(lower) {
            // Глаголы: прошедшее время и настоящее — к инфинитиву.
            let rules: [(String, [String])] = [
                ("лась", ["ться"]), ("лось", ["ться"]), ("лись", ["ться"]), ("лся", ["ться"]),
                ("ется", ["ться"]), ("ются", ["ться"]), ("ится", ["иться"]), ("атся", ["аться"]), ("ятся", ["яться", "иться"]),
                ("ла", ["ть"]), ("ло", ["ть"]), ("ли", ["ть"]), ("л", ["ть"]),
                ("ешь", ["ть"]), ("ет", ["ть"]), ("ем", ["ть"]), ("ете", ["ть"]), ("ют", ["ть"]), ("ут", ["ть"]),
                ("ёшь", ["ть"]), ("ёт", ["ть"]), ("ём", ["ть"]), ("ёте", ["ть"]),
                ("ишь", ["ить", "еть"]), ("ит", ["ить", "еть"]), ("им", ["ить"]), ("ите", ["ить"]), ("ят", ["ить", "еть"]), ("ат", ["ать", "ить"]),
                ("ю", ["ть"]), ("у", ["ть"]),
            ]
            for (ending, replacements) in rules where lower.hasSuffix(ending) && lower.count - ending.count >= 2 {
                let stem = String(lower.dropLast(ending.count))
                for replacement in replacements {
                    // «читает» → «чита» + «ть»; «говорит» → «говор» + «ить».
                    if replacement == "ть", let last = stem.last, !"аеиоуыэюяё".contains(last) {
                        add(stem + "ать")
                        continue
                    }
                    add(stem + replacement)
                }
            }
            // Прилагательные: к мужскому роду именительного падежа.
            for (ending, replacements) in [("ого", ["ый", "ий", "ой"]), ("его", ["ий"]), ("ому", ["ый", "ий", "ой"]), ("ему", ["ий"]),
                                           ("ая", ["ый", "ой"]), ("яя", ["ий"]), ("ую", ["ый", "ой"]), ("юю", ["ий"]),
                                           ("ые", ["ый"]), ("ие", ["ий"]), ("ых", ["ый"]), ("их", ["ий"]), ("ыми", ["ый"]), ("ими", ["ий"]),
                                           ("ой", ["ый", "ая"]), ("ей", ["ий", "ь", "я"])]
            where lower.hasSuffix(ending) && lower.count - ending.count >= 2 {
                let stem = String(lower.dropLast(ending.count))
                for replacement in replacements { add(stem + replacement) }
            }
        }
        return result
    }

    /// Основа для поиска по началу ключа: только для кириллицы и одного слова.
    /// «Наташу» → «наташ», «окна» → «окн».
    public static func stem(for word: String) -> String? {
        guard isCyrillic(word), !word.contains(" ") else { return nil }
        let stem = BookSearch.stem(word, minimumStem: 3).lowercased()
        return stem.count < word.count ? stem : nil
    }

    /// Окончания начальной формы — какой ключ на основу брать первым.
    static let nominativeEndings = ["а", "я", "", "о", "е", "ь", "й", "ый", "ий", "ой", "ая", "яя", "ое", "ее", "ть", "ти", "ться"]

    /// Из ключей, начинающихся с основы, — самый похожий на начальную форму.
    static func bestByStem(_ stem: String, keys: [String]) -> String? {
        let candidates = keys.filter { $0.hasPrefix(stem) && $0.count <= stem.count + 4 && !$0.contains(" ") }
        func rank(_ key: String) -> Int {
            let ending = String(key.dropFirst(stem.count))
            return nominativeEndings.firstIndex(of: ending) ?? (nominativeEndings.count + ending.count)
        }
        return candidates.min { (rank($0), $0.count, $0) < (rank($1), $1.count, $1) }
    }
}
