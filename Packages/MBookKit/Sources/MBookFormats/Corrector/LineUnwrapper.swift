import Foundation

/// Жёсткие переносы строк внутри абзаца (ADR-109): TXT из OCR и с форумов, где каждая
/// строка экрана стала абзацем. Строка склеивается со следующей, если она «полная» —
/// не короче 70 % обычной длины строки в этом тексте — и не кончается концом
/// предложения перед заглавной. Стихи (короткие строки), реплики и пункты списков
/// остаются как есть.
public enum LineUnwrapper {
    public enum Join: Sendable, Equatable {
        case none
        /// Строки через пробел.
        case space
        /// Перенос слова: дефис убирается, слово собирается.
        case hyphen
    }

    static let terminators: Set<Character> = [".", "!", "?", "…", ":", ";", "»", "\"", "”", ")"]

    /// Обычная длина строки: 80-й процентиль. Меньше 30 знаков — это не проза.
    public static func typicalWidth(_ lines: [String]) -> Int? {
        guard lines.count >= 6 else { return nil }
        let lengths = lines.map(\.count).sorted()
        let width = lengths[min(lengths.count - 1, lengths.count * 8 / 10)]
        return width >= 30 ? width : nil
    }

    static func startsListOrReply(_ line: String) -> Bool {
        guard let first = line.first else { return true }
        if "—–-•*·▪".contains(first) { return true }
        // «1.», «2)», «а)», «IV.»
        let head = line.prefix(5)
        if let marker = head.firstIndex(where: { $0 == "." || $0 == ")" }), marker > head.startIndex {
            let body = head[..<marker]
            if body.allSatisfy(\.isNumber) || (body.count == 1 && body.first!.isLetter) || body.allSatisfy({ "IVXLC".contains($0) }) {
                return true
            }
        }
        return false
    }

    /// Как склеить строку `line` со следующей `next`.
    public static func join(_ line: String, _ next: String, width: Int, frequencies: [String: Int]) -> Join {
        let line = line.trimmingCharacters(in: .whitespaces)
        let next = next.trimmingCharacters(in: .whitespaces)
        guard let last = line.last, let first = next.first, !startsListOrReply(next) else { return .none }
        // Перенос слова с дефисом — склеивается и у короткой строки (OCR режет как хочет).
        if last == "-" || last == "\u{00AD}", line.dropLast().last?.isLetter == true, first.isLetter {
            if last == "\u{00AD}" { return .hyphen }
            let left = String(line.dropLast())
            return HyphenJoiner.joins(left: left, right: next, frequencies: frequencies) ? .hyphen : .space
        }
        guard Double(line.count) >= 0.7 * Double(width) else { return .none }
        if terminators.contains(last), first.isUppercase || !first.isLetter { return .none }
        return .space
    }

    /// Перенос «сло- во» внутри уже склеенного абзаца (TXT по пустым строкам склеивает
    /// строки через пробел, и дефис переноса остаётся посреди слова).
    public static func joinInnerHyphens(_ text: String, frequencies: [String: Int], tally: inout CleanupTally) -> String {
        guard text.contains("- ") else { return text }
        let scalars = Array(text.unicodeScalars)
        var out = String.UnicodeScalarView()
        out.reserveCapacity(scalars.count)
        var index = 0
        while index < scalars.count {
            let scalar = scalars[index]
            if scalar == "-", index > 0, TextRewriting.isLetter(scalars[index - 1]),
               index + 2 < scalars.count, scalars[index + 1] == " ", TextRewriting.isLower(scalars[index + 2]) {
                var leftStart = index
                while leftStart > 0, TextRewriting.isLetter(scalars[leftStart - 1]) { leftStart -= 1 }
                var rightEnd = index + 2
                while rightEnd < scalars.count, TextRewriting.isLetter(scalars[rightEnd]) { rightEnd += 1 }
                let left = String(String.UnicodeScalarView(scalars[leftStart..<index]))
                let right = String(String.UnicodeScalarView(scalars[(index + 2)..<rightEnd]))
                // Одна буква слева — скорее «а- и б-» или тире, не перенос.
                if left.count > 1, HyphenJoiner.joins(left: left, right: right, frequencies: frequencies) {
                    let (before, after) = TextRewriting.context(scalars, start: leftStart, end: rightEnd, replacement: left + right)
                    tally.add(.hyphen, before: before, after: after)
                    index += 2
                    continue
                }
            }
            out.append(scalar)
            index += 1
        }
        return String(out)
    }
}
