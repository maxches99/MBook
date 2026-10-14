import Foundation

/// Дореформенная орфография → современная (ADR-109). Только то, что делается
/// надёжно без разбора предложения:
/// - буквы: ѣ → е, і → и, ѳ → ф, ѵ → и (и латинская «i» внутри русского слова — так
///   часто набраны оцифровки: «Россiя»);
/// - ъ на конце слова после согласной убирается;
/// - окончания прилагательных -аго/-яго → -ого/-его (после ж, ш, ч, щ — -его, кроме
///   ударных «большаго», «чужаго»; после ц не трогаем);
/// - приставки без-, воз-, из-, раз-, роз-, чрез-, через- перед глухой согласной → с;
/// - «онѣ», «однѣ…» → «они», «одни…», «ея» → «ее».
/// Чего нет (честно): -ыя/-ія во множественном числе (новыя → новые — то же окончание у
/// родительного падежа женского рода), «ни» вместо «не» по новым правилам, «-ия» и
/// «-ие» в окончаниях существительных («въ Россіи» — верно и сейчас), слитное и раздельное
/// написание.
public enum PrereformOrthography {
    static let letters: [Unicode.Scalar: String] = [
        "ѣ": "е", "Ѣ": "Е", "і": "и", "І": "И", "ѳ": "ф", "Ѳ": "Ф", "ѵ": "и", "Ѵ": "И",
    ]
    static let words: [String: String] = [
        "онѣ": "они", "однѣ": "одни", "однѣхъ": "одних", "однѣмъ": "одним", "однѣми": "одними", "ея": "ее",
    ]
    static let voiceless: Set<Unicode.Scalar> = ["к", "п", "с", "т", "ф", "х", "ц", "ч", "ш", "щ"]
    static let prefixes = ["через", "чрез", "без", "воз", "раз", "роз", "из"]
    /// «большаго» → «большого»: ударное окончание после шипящей.
    static let stressedSibilantStems: Set<String> = ["больш", "чуж", "меньш", "старш"]
    static let endingExceptions: Set<String> = ["благо", "чикаго", "сантьяго", "яго", "саго", "живаго", "драго"]
    /// Не приставка: «возка» (от «возок»), «низкий».
    static let prefixExceptions: Set<String> = [
        "возка", "возку", "возком", "возке", "возки", "возков", "возкам", "возками", "возках", "изс",
    ]
    static let consonants: Set<Character> = Set("бвгджзйклмнпрстфхцчшщ")

    /// Есть ли в тексте приметы старой орфографии: ѣ, і или ъ на конце слов.
    public static func detect(_ text: String) -> Bool {
        var hard = 0
        var words = 0
        var previous: Character = " "
        for character in text.prefix(200_000) {
            if character == "ѣ" || character == "Ѣ" || character == "і" || character == "ѳ" { return true }
            if !character.isLetter {
                if previous == "ъ" || previous == "Ъ" { hard += 1 }
                if previous.isLetter { words += 1 }
            }
            previous = character
        }
        return words > 50 && hard * 10 > words
    }

    public static func apply(_ text: String, tally: inout CleanupTally) -> String {
        TextRewriting.rewriteWords(text, tally: &tally) { word, scalars in
            let modern = modernize(word, scalars: scalars)
            return modern == word ? nil : (.prereform, modern)
        }
    }

    static func modernize(_ word: String, scalars: ArraySlice<Unicode.Scalar>) -> String {
        let hasCyrillic = scalars.contains(where: TextRewriting.isCyrillic)
        guard hasCyrillic else { return word }
        if let special = words[word.lowercased()] { return TextRewriting.applyCase(of: word, to: special) }
        // Буквы.
        var out = ""
        let array = Array(scalars)
        for (index, scalar) in array.enumerated() {
            if let modern = letters[scalar] {
                out += modern
            } else if scalar == "i" || scalar == "I", array.count > 1,
                      (index > 0 && TextRewriting.isCyrillic(array[index - 1])) || (index + 1 < array.count && TextRewriting.isCyrillic(array[index + 1])) {
                out += scalar == "i" ? "и" : "И"
            } else {
                out.unicodeScalars.append(scalar)
            }
        }
        // Ъ на конце слова.
        if out.count > 1, let last = out.last, last == "ъ" || last == "Ъ",
           let before = out.dropLast().last, consonants.contains(Character(before.lowercased())) {
            out.removeLast()
        }
        out = ending(out)
        out = prefix(out)
        return out
    }

    /// -аго/-яго → -ого/-его.
    static func ending(_ word: String) -> String {
        let lower = word.lowercased()
        guard lower.count >= 5, lower.hasSuffix("аго") || lower.hasSuffix("яго"), !endingExceptions.contains(lower) else { return word }
        let stem = String(lower.dropLast(3))
        let replacement: String
        if lower.hasSuffix("яго") {
            replacement = "его"
        } else if let last = stem.last, "жшчщ".contains(last) {
            replacement = stressedSibilantStems.contains(stem) ? "ого" : "его"
        } else if let last = stem.last, last == "ц" || !consonants.contains(last) {
            return word
        } else {
            replacement = "ого"
        }
        let isUpper = word.count > 1 && word == word.uppercased()
        return String(word.dropLast(3)) + (isUpper ? replacement.uppercased() : replacement)
    }

    /// Приставки на -з перед глухой согласной.
    static func prefix(_ word: String) -> String {
        let lower = word.lowercased()
        guard !prefixExceptions.contains(lower) else { return word }
        for prefix in prefixes where lower.hasPrefix(prefix) {
            let rest = lower.dropFirst(prefix.count)
            guard let next = rest.unicodeScalars.first, voiceless.contains(next), rest.count >= 3 else { return word }
            let index = word.index(word.startIndex, offsetBy: prefix.count - 1)
            let original = word[index]
            let replacement = original == "З" ? "С" : "с"
            return word.replacingCharacters(in: index...index, with: replacement)
        }
        return word
    }
}
