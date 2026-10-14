import Foundation

/// Типовые ошибки распознавания (ADR-109):
/// - латиница вместо кириллицы в русском слове (a/а, o/о, p/р, c/с, e/е, x/х, y/у и
///   заглавные) — и наоборот, кириллица в латинском слове; правится только смешанное
///   слово, где все «чужие» буквы — двойники;
/// - «rn» вместо «m» («rnodern» → «modern») — только если исправленное слово есть в
///   словаре (`isWord`) или в самой книге встречается заметно чаще.
public enum OCRConfusables {
    static let latinToCyrillic: [Unicode.Scalar: Unicode.Scalar] = [
        "a": "а", "e": "е", "o": "о", "p": "р", "c": "с", "x": "х", "y": "у", "k": "к",
        "A": "А", "B": "В", "C": "С", "E": "Е", "H": "Н", "K": "К", "M": "М", "O": "О", "P": "Р", "T": "Т", "X": "Х", "Y": "У",
    ]
    static let cyrillicToLatin: [Unicode.Scalar: Unicode.Scalar] = {
        var result: [Unicode.Scalar: Unicode.Scalar] = [:]
        for (latin, cyrillic) in latinToCyrillic where result[cyrillic] == nil { result[cyrillic] = latin }
        return result
    }()

    public struct Dictionary: Sendable {
        /// Частоты слов книги (в нижнем регистре).
        public var frequencies: [String: Int]
        /// Проверка по системному словарю; nil — только частоты.
        public var isWord: (@Sendable (String) -> Bool)?

        public init(frequencies: [String: Int] = [:], isWord: (@Sendable (String) -> Bool)? = nil) {
            self.frequencies = frequencies
            self.isWord = isWord
        }
    }

    /// `preferCyrillic` — язык книги русский (или другой на кириллице): слово, где двойники
    /// поровну, считается русским.
    public static func apply(_ text: String, preferCyrillic: Bool, dictionary: Dictionary, tally: inout CleanupTally) -> String {
        TextRewriting.rewriteWords(text, tally: &tally) { word, scalars in
            if let fixed = mixedScript(scalars, preferCyrillic: preferCyrillic) { return (.latin, fixed) }
            if let fixed = rnToM(word, dictionary: dictionary) { return (.rnM, fixed) }
            return nil
        }
    }

    static func mixedScript(_ scalars: ArraySlice<Unicode.Scalar>, preferCyrillic: Bool) -> String? {
        var latin = 0
        var cyrillic = 0
        var latinConfusable = true
        var cyrillicConfusable = true
        for scalar in scalars {
            if TextRewriting.isLatin(scalar) {
                latin += 1
                if latinToCyrillic[scalar] == nil { latinConfusable = false }
            } else if TextRewriting.isCyrillic(scalar) {
                cyrillic += 1
                if cyrillicToLatin[scalar] == nil { cyrillicConfusable = false }
            }
        }
        guard latin > 0, cyrillic > 0 else { return nil }
        let toCyrillic: Bool
        if latinConfusable && !cyrillicConfusable {
            toCyrillic = true
        } else if cyrillicConfusable && !latinConfusable {
            toCyrillic = false
        } else if latinConfusable && cyrillicConfusable {
            toCyrillic = preferCyrillic
        } else {
            return nil
        }
        let table = toCyrillic ? latinToCyrillic : cyrillicToLatin
        var out = String.UnicodeScalarView()
        for scalar in scalars { out.append(table[scalar] ?? scalar) }
        return String(out)
    }

    static func rnToM(_ word: String, dictionary: Dictionary) -> String? {
        guard word.contains("rn"), word.unicodeScalars.allSatisfy(TextRewriting.isLatin) else { return nil }
        let lower = word.lowercased()
        // «rn» может быть настоящим («modern» → «rnodern»): пробуем заменять каждое вхождение
        // по отдельности и все сразу, берём самое частое слово.
        var candidates: [String] = []
        var searchRange = lower.startIndex..<lower.endIndex
        while let range = lower.range(of: "rn", range: searchRange) {
            candidates.append(lower.replacingCharacters(in: range, with: "m"))
            searchRange = range.upperBound..<lower.endIndex
        }
        candidates.append(lower.replacingOccurrences(of: "rn", with: "m"))
        var best: String?
        if let isWord = dictionary.isWord {
            guard !isWord(lower) else { return nil }
            best = candidates.first(where: isWord)
        } else {
            let original = dictionary.frequencies[lower] ?? 0
            var bestCount = 0
            for candidate in candidates {
                let fixed = dictionary.frequencies[candidate] ?? 0
                if fixed >= 2, fixed >= 3 * max(original, 1), fixed > bestCount {
                    best = candidate
                    bestCount = fixed
                }
            }
        }
        guard let candidate = best else { return nil }
        return TextRewriting.applyCase(of: word, to: candidate)
    }
}
