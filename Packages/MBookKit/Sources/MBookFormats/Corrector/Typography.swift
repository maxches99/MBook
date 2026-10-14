import Foundation

/// Типографика по языку книги: тире, кавычки, многоточие, неразрывные пробелы.
/// Чистая функция; состояние кавычек переносится между кусками одного абзаца
/// (курсив внутри цитаты — отдельный текстовый узел).
public enum Typography {
    public struct State: Sendable {
        /// Глубина открытых кавычек.
        var depth = 0
        /// Последний скаляр предыдущего куска абзаца; nil — начало абзаца.
        var previous: Unicode.Scalar?

        public init() {}
    }

    struct Quotes {
        var outerOpen: Unicode.Scalar
        var outerClose: Unicode.Scalar
        var innerOpen: Unicode.Scalar
        var innerClose: Unicode.Scalar
        /// Перед тире — неразрывный пробел (русский и близкие).
        var nbspDash: Bool
        /// Однобуквенные слова, после которых — неразрывный пробел.
        var shortWords: Set<String>
        /// Какие кавычки в тексте переводить: прямые всегда, «английские» — в русском.
        var convertible: Set<Unicode.Scalar>
    }

    static func quotes(for language: String) -> Quotes {
        let code = String(language.lowercased().prefix(2))
        switch code {
        case "ru", "uk", "be", "bg", "sr", "kk":
            return Quotes(outerOpen: "«", outerClose: "»", innerOpen: "„", innerClose: "“", nbspDash: true,
                          shortWords: ["в", "к", "с", "у", "о", "а", "и", "я", "ж", "б"],
                          convertible: ["\"", "“", "”", "„"])
        case "de":
            return Quotes(outerOpen: "„", outerClose: "“", innerOpen: "‚", innerClose: "‘", nbspDash: false,
                          shortWords: [], convertible: ["\""])
        case "fr":
            return Quotes(outerOpen: "«", outerClose: "»", innerOpen: "“", innerClose: "”", nbspDash: true,
                          shortWords: [], convertible: ["\""])
        default:
            return Quotes(outerOpen: "“", outerClose: "”", innerOpen: "‘", innerClose: "’", nbspDash: false,
                          shortWords: [], convertible: ["\""])
        }
    }

    static let nbsp: Unicode.Scalar = "\u{00A0}"
    static let emDash: Unicode.Scalar = "\u{2014}"

    private static func isSpace(_ scalar: Unicode.Scalar?) -> Bool {
        guard let scalar else { return true }
        return scalar == " " || scalar == "\t" || scalar == "\n" || scalar == nbsp
    }

    private static func opensQuote(after previous: Unicode.Scalar?) -> Bool {
        guard let previous else { return true }
        if isSpace(previous) { return true }
        return "([{—–-/«„“‘".unicodeScalars.contains(previous)
    }

    /// Абзац (или его кусок) по правилам языка.
    public static func apply(_ text: String, language: String, state: inout State, tally: inout CleanupTally) -> String {
        let rules = quotes(for: language)
        let input = Array(text.unicodeScalars)
        var out: [Unicode.Scalar] = []
        out.reserveCapacity(input.count)
        var index = 0
        func previous() -> Unicode.Scalar? { out.last ?? state.previous }
        func note(_ kind: CleanupKind, start: Int, end: Int, replacement: String) {
            if tally.collectsExamples {
                let (before, after) = TextRewriting.context(input, start: start, end: end, replacement: replacement)
                tally.add(kind, before: before, after: after)
            } else {
                tally.add(kind, before: "", after: "")
            }
        }
        while index < input.count {
            let scalar = input[index]
            // Многоточие: ровно три точки.
            if scalar == ".", index + 2 < input.count, input[index + 1] == ".", input[index + 2] == ".",
               previous() != ".", index + 3 >= input.count || input[index + 3] != "." {
                note(.ellipsis, start: index, end: index + 3, replacement: "…")
                out.append("…")
                index += 3
                continue
            }
            // Тире: «--», а также «-» и «–» между пробелами или в начале абзаца (реплика).
            if scalar == "-" || scalar == "–" {
                var end = index + 1
                if scalar == "-", end < input.count, input[end] == "-" { end += 1 }
                let double = end - index == 2
                let before = previous()
                let after: Unicode.Scalar? = end < input.count ? input[end] : nil
                let atStart = before == nil || before == "\n"
                let spaced = isSpace(before) && (after == " " || after == nil || after == "\n")
                if atStart && (after == " " || after == nbsp) {
                    // Реплика диалога: «- Привет» → «— Привет».
                    note(.dash, start: index, end: end, replacement: "—")
                    out.append(emDash)
                    index = end
                    continue
                }
                if spaced || (double && before.map(TextRewriting.isLetter) == true && after.map(TextRewriting.isLetter) == true) {
                    if spaced, rules.nbspDash, out.last == " " {
                        out[out.count - 1] = nbsp
                    }
                    if !spaced, double {
                        // «слово--слово»: тире с пробелами по правилам языка.
                        if rules.nbspDash {
                            out.append(nbsp)
                            out.append(emDash)
                            out.append(" ")
                        } else {
                            out.append(emDash)
                        }
                    } else {
                        out.append(emDash)
                    }
                    note(.dash, start: index, end: end, replacement: "—")
                    index = end
                    continue
                }
                if double {
                    out.append(emDash)
                    note(.dash, start: index, end: end, replacement: "—")
                    index = end
                    continue
                }
            }
            // Кавычки.
            if rules.convertible.contains(scalar) {
                let opening: Bool
                if scalar == "„" || scalar == "“" && rules.outerOpen == "«" && opensQuote(after: previous()) {
                    opening = true
                } else if scalar == "”" {
                    opening = false
                } else {
                    opening = opensQuote(after: previous())
                }
                let replacement: Unicode.Scalar
                if opening {
                    replacement = state.depth == 0 ? rules.outerOpen : rules.innerOpen
                    state.depth += 1
                } else {
                    replacement = state.depth >= 2 ? rules.innerClose : rules.outerClose
                    state.depth = max(0, state.depth - 1)
                }
                if replacement != scalar { note(.quotes, start: index, end: index + 1, replacement: String(replacement)) }
                out.append(replacement)
                index += 1
                continue
            }
            // Неразрывный пробел после однобуквенного слова: «в доме», «и вот».
            if scalar == " ", !rules.shortWords.isEmpty, let last = out.last, TextRewriting.isLetter(last),
               out.count == 1 || !TextRewriting.isLetter(out[out.count - 2]),
               rules.shortWords.contains(String(last).lowercased()),
               index + 1 < input.count, TextRewriting.isLetter(input[index + 1]) || input[index + 1] == "«" {
                note(.nbsp, start: index, end: index + 1, replacement: "\u{00A0}")
                out.append(nbsp)
                index += 1
                continue
            }
            out.append(scalar)
            index += 1
        }
        if let last = out.last { state.previous = last }
        return String(String.UnicodeScalarView(out))
    }
}
