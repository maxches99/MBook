import Foundation
import MBookDomain

/// Общие кирпичики правок: слова — непрерывные буквы (с ударениями), всё остальное
/// переносится как есть. Работает по скалярам Юникода: быстрее, чем по `Character`,
/// а для правил этого достаточно.
enum TextRewriting {
    @inline(__always)
    static func isLetter(_ scalar: Unicode.Scalar) -> Bool {
        if scalar.value < 0x80 {
            return (scalar.value >= 0x41 && scalar.value <= 0x5A) || (scalar.value >= 0x61 && scalar.value <= 0x7A)
        }
        let properties = scalar.properties
        return properties.isAlphabetic || properties.generalCategory == .nonspacingMark
    }

    @inline(__always)
    static func isCyrillic(_ scalar: Unicode.Scalar) -> Bool {
        (0x0400...0x052F).contains(scalar.value)
    }

    @inline(__always)
    static func isLatin(_ scalar: Unicode.Scalar) -> Bool {
        (0x41...0x5A).contains(scalar.value) || (0x61...0x7A).contains(scalar.value)
    }

    static func isUpper(_ scalar: Unicode.Scalar) -> Bool { scalar.properties.isUppercase }
    static func isLower(_ scalar: Unicode.Scalar) -> Bool { scalar.properties.isLowercase }

    /// Фрагмент вокруг правки — для примера «было / стало».
    static func context(_ scalars: [Unicode.Scalar], start: Int, end: Int, replacement: String) -> (String, String) {
        let from = max(0, start - 28)
        let to = min(scalars.count, end + 28)
        var left = String(String.UnicodeScalarView(scalars[from..<start]))
        var right = String(String.UnicodeScalarView(scalars[end..<to]))
        if from > 0 { left = "…" + left }
        if to < scalars.count { right += "…" }
        let original = String(String.UnicodeScalarView(scalars[start..<end]))
        return (left + original + right, left + replacement + right)
    }

    /// Каждое слово текста — через `rewrite`; nil — слово остаётся.
    static func rewriteWords(
        _ text: String, tally: inout CleanupTally,
        _ rewrite: (_ word: String, _ scalars: ArraySlice<Unicode.Scalar>) -> (CleanupKind, String)?
    ) -> String {
        let scalars = Array(text.unicodeScalars)
        var output = String.UnicodeScalarView()
        output.reserveCapacity(scalars.count)
        var index = 0
        var changed = false
        while index < scalars.count {
            guard isLetter(scalars[index]) else {
                output.append(scalars[index])
                index += 1
                continue
            }
            var end = index
            while end < scalars.count, isLetter(scalars[end]) { end += 1 }
            let slice = scalars[index..<end]
            let word = String(String.UnicodeScalarView(slice))
            if let (kind, replacement) = rewrite(word, slice), replacement != word {
                let (before, after) = context(scalars, start: index, end: end, replacement: replacement)
                tally.add(kind, before: before, after: after)
                output.append(contentsOf: replacement.unicodeScalars)
                changed = true
            } else {
                output.append(contentsOf: slice)
            }
            index = end
        }
        return changed ? String(output) : text
    }

    /// Регистр образца на слове из словаря: «ЕЩЕ» → «ЕЩЁ», «Еще» → «Ещё».
    static func applyCase(of pattern: String, to word: String) -> String {
        let letters = pattern.unicodeScalars.filter { isLetter($0) && $0.properties.generalCategory != .nonspacingMark }
        guard let first = letters.first else { return word }
        if letters.count > 1, letters.allSatisfy(isUpper) { return word.uppercased() }
        if isUpper(first) { return word.prefix(1).uppercased() + word.dropFirst() }
        return word
    }

    /// Текст по листовым блокам: `plainText` клеит строки без разделителя, и «ули-» + «цы»
    /// превращается в «ули-цы» — в частотах это выглядело бы словом с дефисом.
    static func blockTexts(_ node: DocumentNode) -> [String] {
        switch node {
        case let .block(_, _, children):
            if children.contains(where: { if case .block = $0 { true } else { false } }) {
                return children.flatMap(blockTexts)
            }
            return [node.plainText]
        default:
            return [node.plainText]
        }
    }

    /// Слова и их частоты — для переносов и «rn»: что в книге встречается, то и слово.
    /// Слова через дефис («кто-то») считаются и целиком.
    static func frequencies(_ texts: [String]) -> [String: Int] {
        var result: [String: Int] = [:]
        for text in texts {
            let scalars = Array(text.lowercased().unicodeScalars)
            var index = 0
            while index < scalars.count {
                guard isLetter(scalars[index]) else { index += 1; continue }
                var end = index
                var wordStart = index
                while end < scalars.count {
                    if isLetter(scalars[end]) { end += 1; continue }
                    // Дефис внутри слова: «кто-то» — и частями, и целиком.
                    if scalars[end] == "-", end + 1 < scalars.count, isLetter(scalars[end + 1]), end > wordStart {
                        let part = String(String.UnicodeScalarView(scalars[wordStart..<end]))
                        result[part, default: 0] += 1
                        end += 1
                        wordStart = end
                        continue
                    }
                    break
                }
                let whole = String(String.UnicodeScalarView(scalars[index..<end]))
                result[whole, default: 0] += 1
                if wordStart > index, wordStart < end {
                    result[String(String.UnicodeScalarView(scalars[wordStart..<end])), default: 0] += 1
                }
                index = end
            }
        }
        return result
    }
}

/// Склеить ли слово, разорванное переносом: «ули-» + «це» → «улице», а «кто-» + «то»
/// и «Санкт-» + «Петербург» остаются с дефисом. Решает частота в самой книге: какая
/// форма встречается чаще; не встречается ни одна — правила.
public enum HyphenJoiner {
    /// Частицы, которые пишутся через дефис.
    static let particles: Set<String> = ["то", "либо", "нибудь", "ка", "таки", "де", "тка", "с"]
    /// Начала, после которых дефис обычно часть слова.
    static let prefixes: Set<String> = ["кое", "кой", "северо", "юго", "южно", "иссиня", "ярко", "темно", "тёмно", "светло",
                                        "бледно", "пол", "вице", "экс", "лейб", "обер", "унтер", "штаб", "контр"]

    public static func joins(left: String, right: String, frequencies: [String: Int]) -> Bool {
        guard let first = right.unicodeScalars.first, TextRewriting.isLetter(first) else { return false }
        // «Санкт-» / «Петербург», «Жан-» / «Поль»: перед заглавной дефис — часть слова.
        if TextRewriting.isUpper(first) { return false }
        let leftWord = String(left.lowercased().unicodeScalars.reversed().prefix { TextRewriting.isLetter($0) }.reversed()
            .map(Character.init))
        let rightWord = String(right.lowercased().unicodeScalars.prefix { TextRewriting.isLetter($0) }.map(Character.init))
        guard !leftWord.isEmpty, !rightWord.isEmpty else { return false }
        let joined = frequencies[leftWord + rightWord] ?? 0
        let hyphenated = frequencies[leftWord + "-" + rightWord] ?? 0
        if joined != hyphenated { return joined > hyphenated }
        if particles.contains(rightWord) { return false }
        if prefixes.contains(leftWord) { return false }
        // «по-русски», «по-моему»: наречия на -ски, -ому, -ему после «по».
        if leftWord == "по", rightWord.hasSuffix("ски") || rightWord.hasSuffix("ому") || rightWord.hasSuffix("ему")
            || rightWord.hasSuffix("цки") { return false }
        return true
    }
}
