import Foundation
import MBookLibrary

/// Разбор ответов модели (ADR-110). Формат — простые строки с метками, как у
/// «Связей и событий»: их проще разбирать и не жалко потерять половину. Всё, что
/// не разобралось или не нашлось в тексте, отбрасывается — пусть лучше два вопроса
/// вместо трёх, чем вопрос о том, чего в книге нет.
public enum ActiveReadingParser {
    // MARK: - Вопросы

    /// Вопрос до привязки к тексту.
    public struct DraftQuestion: Sendable, Equatable {
        public var kind: QuizKind?
        public var text: String
        public var answer: String
        public var quote: String
    }

    /// Блоки `QUESTION: / TYPE: / ANSWER: / QUOTE:`. Новый `QUESTION:` начинает новый
    /// блок; блок без вопроса, ответа или цитаты — мусор.
    public static func questions(_ output: String) -> [DraftQuestion] {
        var result: [DraftQuestion] = []
        var current: [String: String] = [:]
        func flush() {
            defer { current = [:] }
            guard let text = current["QUESTION"], let answer = current["ANSWER"], let quote = current["QUOTE"],
                  text.count >= 8, !answer.isEmpty, !quote.isEmpty else { return }
            result.append(DraftQuestion(kind: current["TYPE"].flatMap(kind), text: text, answer: answer, quote: quote))
        }
        for line in output.split(whereSeparator: \.isNewline) {
            guard let (label, value) = labelled(String(line), labels: ["QUESTION", "TYPE", "ANSWER", "QUOTE"]) else { continue }
            if label == "QUESTION", current["QUESTION"] != nil { flush() }
            // Повтор метки внутри блока — модель сбилась; первое значение вернее.
            if current[label] == nil { current[label] = value }
        }
        flush()
        return result
    }

    static func kind(_ value: String) -> QuizKind? {
        let lower = value.lowercased()
        if lower.contains("fact") || lower.contains("факт") || lower.contains("recall") { return .fact }
        if lower.contains("connect") || lower.contains("связ") || lower.contains("relation") || lower.contains("why")
            || lower.contains("cause") || lower.contains("understand") { return .connection }
        if lower.contains("appl") || lower.contains("примен") || lower.contains("practice") { return .application }
        return nil
    }

    /// Привязать к куску: вопросы, чья цитата нашлась в тексте, нужного типа, без
    /// повторов. `wanted` — какие типы нужны из этого куска, по одному на тип.
    /// Вопрос без типа или чужого типа берётся на свободное место, только если
    /// своего нет.
    public static func grounded(
        _ drafts: [DraftQuestion], wanted: [QuizKind], chunk: String, chunkOffset: Int, spine: Int
    ) -> [QuizQuestion] {
        var anchored: [(draft: DraftQuestion, match: QuoteGrounding.Match)] = []
        var seen = Set<String>()
        for draft in drafts {
            let key = draft.text.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).joined(separator: " ")
            guard !seen.contains(key),
                  let match = QuoteGrounding.ground(draft.quote, in: chunk, chunkOffset: chunkOffset, spine: spine) else { continue }
            seen.insert(key)
            anchored.append((draft, match))
        }
        var used = Set<Int>()
        var result: [QuizQuestion] = []
        for kind in wanted {
            let index = anchored.indices.first { !used.contains($0) && anchored[$0].draft.kind == kind }
                ?? anchored.indices.first { !used.contains($0) && anchored[$0].draft.kind == nil }
                ?? anchored.indices.first { !used.contains($0) && !wanted.contains(anchored[$0].draft.kind ?? kind) }
            guard let index else { continue }
            used.insert(index)
            let (draft, match) = anchored[index]
            result.append(QuizQuestion(kind: kind, text: clean(draft.text), answer: clean(draft.answer),
                                       anchor: match.anchor, source: match.source))
        }
        return result
    }

    // MARK: - Оценка ответа

    public struct Grade: Sendable, Equatable {
        public var verdict: QuizVerdict
        public var explanation: String
    }

    /// `VERDICT: correct|partial|wrong` и `WHY: …`. Без вердикта — nil: оценку
    /// придумывать не будем, читатель оценит себя сам.
    public static func grade(_ output: String) -> Grade? {
        var verdict: QuizVerdict?
        var why: [String] = []
        for line in output.split(whereSeparator: \.isNewline) {
            let line = String(line)
            if let (label, value) = labelled(line, labels: ["VERDICT", "WHY"]) {
                if label == "VERDICT", verdict == nil { verdict = Self.verdict(value) } else if label == "WHY" { why.append(value) }
            } else if verdict != nil, !why.isEmpty {
                // Объяснение в несколько строк.
                why.append(line.trimmingCharacters(in: .whitespaces))
            }
        }
        guard let verdict else { return nil }
        var explanation = why.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        if explanation.count > 400 { explanation = String(explanation.prefix(400)) + "…" }
        return Grade(verdict: verdict, explanation: explanation)
    }

    static func verdict(_ value: String) -> QuizVerdict? {
        let lower = value.lowercased().trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        // «partially correct» и «incorrect» содержат «correct» — порядок проверок важен.
        if lower.hasPrefix("partial") || lower.hasPrefix("partly") || lower.hasPrefix("частично") || lower.contains("partially") { return .partial }
        if lower.hasPrefix("wrong") || lower.hasPrefix("incorrect") || lower.hasPrefix("неверно") || lower.hasPrefix("false")
            || lower.hasPrefix("no") { return .wrong }
        if lower.hasPrefix("correct") || lower.hasPrefix("right") || lower.hasPrefix("верно") || lower.hasPrefix("true")
            || lower.hasPrefix("yes") { return .correct }
        return nil
    }

    /// Ответа по существу нет — оценивать моделью незачем.
    public static func trivialVerdict(_ answer: String) -> Grade? {
        let lower = answer.lowercased().trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        let empty = ["", "не знаю", "незнаю", "хз", "не помню", "i don't know", "i dont know", "dont know", "don't know",
                     "no idea", "idk", "?", "-", "pass", "пропуск"]
        guard empty.contains(lower) || lower.count < 2 else { return nil }
        return Grade(verdict: .wrong, explanation: String(localized: "Ответа нет — посмотрите, что сказано в тексте."))
    }

    // MARK: - Карта аргументов

    /// Строки карты в куске: `ARGUMENT: текст || цитата`, `EXAMPLE: 2 | текст || цитата`,
    /// `DATA: 1 | текст || цитата`, `COUNTER: текст || цитата`. Цитата обязательна и
    /// должна найтись в куске — иначе строка выбрасывается. Номер довода у примера
    /// считается по всем строкам `ARGUMENT:` ответа, даже отброшенным: так модель
    /// их и нумеровала.
    public static func mapItems(_ output: String, chunk: String, chunkOffset: Int, spine: Int,
                                limits: (arguments: Int, support: Int, counters: Int) = (4, 6, 2)) -> [ArgumentMapBuilder.Item] {
        var items: [ArgumentMapBuilder.Item] = []
        var arguments = 0
        var kept: [Int: Int] = [:]
        var support = 0
        var counters = 0
        for raw in output.split(whereSeparator: \.isNewline) {
            guard let (label, value) = labelled(String(raw), labels: ["ARGUMENT", "CLAIM", "EXAMPLE", "DATA", "EVIDENCE", "COUNTER"]) else { continue }
            let parts = value.components(separatedBy: "||")
            guard parts.count >= 2 else {
                if label == "ARGUMENT" || label == "CLAIM" { arguments += 1 }
                continue
            }
            var text = parts[0].trimmingCharacters(in: .whitespaces)
            let quote = parts[1...].joined(separator: " ").trimmingCharacters(in: .whitespaces)
            switch label {
            case "ARGUMENT", "CLAIM":
                arguments += 1
                guard kept.count < limits.arguments, text.count >= 6,
                      let match = QuoteGrounding.ground(quote, in: chunk, chunkOffset: chunkOffset, spine: spine) else { continue }
                items.append(.init(kind: .argument, text: clean(text), anchor: match.anchor))
                kept[arguments] = kept.count + 1
            case "EXAMPLE", "DATA", "EVIDENCE":
                var parent: Int?
                let pieces = text.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false)
                if pieces.count == 2, let number = Int(pieces[0].trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "#"))) {
                    parent = number
                    text = pieces[1].trimmingCharacters(in: .whitespaces)
                }
                guard support < limits.support, text.count >= 6,
                      let match = QuoteGrounding.ground(quote, in: chunk, chunkOffset: chunkOffset, spine: spine) else { continue }
                support += 1
                let kind: ArgumentNode.Kind = label == "DATA" ? .data : .example
                // Номер модели → номер среди оставленных доводов этого куска.
                items.append(.init(kind: kind, text: clean(text), anchor: match.anchor, parent: parent.flatMap { kept[$0] }))
            case "COUNTER":
                guard counters < limits.counters, text.count >= 6,
                      let match = QuoteGrounding.ground(quote, in: chunk, chunkOffset: chunkOffset, spine: spine) else { continue }
                counters += 1
                items.append(.init(kind: .counter, text: clean(text), anchor: match.anchor))
            default:
                continue
            }
        }
        return items
    }

    /// `THESIS: формулировка` и `BASED: n` — номер довода, на котором стоит тезис.
    public static func thesis(_ output: String) -> (text: String, based: Int?)? {
        var text: String?
        var based: Int?
        for line in output.split(whereSeparator: \.isNewline) {
            guard let (label, value) = labelled(String(line), labels: ["THESIS", "BASED"]) else { continue }
            if label == "THESIS", text == nil, value.count >= 6 { text = clean(value) }
            if label == "BASED", based == nil { based = Int(value.filter(\.isNumber).prefix(3)) }
        }
        return text.map { ($0, based) }
    }

    // MARK: - Общее

    /// «QUESTION: …», «**Question:** …», «- Question — …» → метка и значение.
    static func labelled(_ line: String, labels: [String]) -> (String, String)? {
        var trimmed = line.trimmingCharacters(in: .whitespaces)
        trimmed = String(trimmed.drop { "-*•#>0123456789. ".contains($0) })
        trimmed = trimmed.replacingOccurrences(of: "**", with: "")
        let upper = trimmed.uppercased()
        for label in labels where upper.hasPrefix(label) {
            var rest = trimmed.dropFirst(label.count)
            guard let first = rest.first, ":—–-".contains(first) else { continue }
            rest = rest.dropFirst()
            let value = rest.trimmingCharacters(in: .whitespaces)
            guard !value.isEmpty else { return nil }
            return (label, value)
        }
        return nil
    }

    static func clean(_ text: String) -> String {
        var value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        value = value.replacingOccurrences(of: "**", with: "")
        if value.count > 2, let first = value.first, let last = value.last, "\"«“".contains(first), "\"»”".contains(last) {
            value = String(value.dropFirst().dropLast())
        }
        return value
    }
}
