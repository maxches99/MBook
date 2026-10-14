import Foundation
import MBookLibrary

/// Раздел «Активное чтение» в заметках книги (ADR-110): вопросы с ответами и
/// оценками, карта аргументов по главам. Markdown в духе Obsidian: выноски,
/// вложенные списки, ссылки не нужны — места в тексте указаны главой.
public enum ActiveReadingMarkdown {
    /// Строки раздела; пусто — экспортировать нечего.
    public static func lines(_ state: ActiveReadingState, chapterTitle: (Int) -> String) -> [String] {
        let quizzes = state.chapters.filter { $0.questions.contains(where: \.isAnswered) }
        let maps = state.maps.filter { !$0.isEmpty }
        guard !quizzes.isEmpty || !maps.isEmpty else { return [] }

        var lines = ["", String(localized: "## Активное чтение")]
        let stats = ComprehensionStats(state: state)
        if let score = stats.score {
            lines.append("")
            lines.append(String(localized: "Понимание: \(Int((score * 100).rounded()))% · верно \(stats.correct), частично \(stats.partial), неверно \(stats.wrong)"))
        }

        if !quizzes.isEmpty {
            lines.append("")
            lines.append(String(localized: "### Вопросы по главам"))
            for chapter in quizzes {
                lines.append("")
                lines.append("#### \(title(chapter.title, spine: chapter.spine, fallback: chapterTitle))")
                for record in chapter.questions where record.isAnswered {
                    lines.append("")
                    lines.append("> [!question] \(oneLine(record.question.text))")
                    lines.append(String(localized: "> _\(record.question.kind.title)_"))
                    for attempt in record.attempts {
                        lines.append(">")
                        let mark = attempt.isReview ? String(localized: "повторение") : String(localized: "ответ")
                        lines.append("> **\(mark):** \(oneLine(attempt.answer)) — **\(attempt.verdict.title)**")
                        if !attempt.explanation.isEmpty { lines.append("> \(oneLine(attempt.explanation))") }
                    }
                    lines.append(">")
                    lines.append(String(localized: "> **По тексту:** \(oneLine(record.question.answer))"))
                    lines.append(">")
                    lines.append("> > \(oneLine(record.question.source))")
                }
            }
        }

        if !maps.isEmpty {
            lines.append("")
            lines.append(String(localized: "### Карта аргументов"))
            for map in maps {
                lines.append("")
                lines.append("#### \(title(map.title, spine: map.spine, fallback: chapterTitle))")
                lines.append("")
                for (node, depth) in map.flattened {
                    let indent = String(repeating: "  ", count: depth)
                    let label = node.kind == .thesis ? "**\(node.kind.title):**" : "_\(node.kind.title):_"
                    lines.append("\(indent)- \(label) \(oneLine(node.text))")
                }
            }
        }
        return lines
    }

    /// Отпечаток для «изменилось ли что-то с прошлого экспорта».
    public static func fingerprint(_ state: ActiveReadingState) -> String {
        let answers = state.records.filter(\.isAnswered).map { record in
            record.id + ":" + record.attempts.map { "\($0.verdict.rawValue)\($0.at.timeIntervalSince1970)" }.joined(separator: ",")
        }
        let maps = state.maps.map { "\($0.spine):" + $0.flattened.map(\.node.id).joined(separator: ",") }
        return (answers + maps).joined(separator: "|")
    }

    static func title(_ title: String, spine: Int, fallback: (Int) -> String) -> String {
        title.isEmpty ? fallback(spine) : title
    }

    static func oneLine(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            .joined(separator: " ")
    }
}
