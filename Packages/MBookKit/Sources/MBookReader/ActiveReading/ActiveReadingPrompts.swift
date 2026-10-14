import Foundation
import MBookLibrary

/// Подсказки модели для активного чтения (ADR-110). Как и у пересказа — по-английски,
/// язык ответа задаётся явно; название книги и автора не сообщаем: пусть модель
/// опирается на текст главы, а не на то, что «помнит» о книге.
enum ActiveReadingPrompts {
    static let rules = """
    Use only the passage you are given. Never use outside knowledge about this book, its author or the topic \
    beyond what the passage says.
    """

    static func kindDescription(_ kind: QuizKind) -> String {
        switch kind {
        case .fact: "fact — checks a specific fact, term, number or statement from the passage"
        case .connection: "connection — checks understanding of why or how two ideas in the passage are related (cause, contrast, consequence)"
        case .application: "application — asks the reader to apply an idea from the passage to a concrete everyday situation"
        }
    }

    static func questions(_ text: String, kinds: [QuizKind], language: String) -> RecapRequest {
        let list = kinds.map { "- " + kindDescription($0) }.joined(separator: "\n")
        return RecapRequest(
            kind: .answer,
            instructions: """
            You write comprehension questions on a passage from a non-fiction book for a reader who has just read it. \
            \(rules) Write one question of each type below, in this order (and at most one spare question):
            \(list)
            For each question output exactly four lines:
            QUESTION: the question
            TYPE: fact, connection or application
            ANSWER: a short model answer based on the passage (1–2 sentences)
            QUOTE: a short exact quote (6–20 words) copied word for word from the passage that contains the answer
            Separate questions with an empty line. No other text. The QUOTE must be copied exactly from the passage, \
            in its original language. Write QUESTION and ANSWER in \(RecapLanguages.englishName(language)).
            """,
            prompt: "Passage:\n\(text)",
            maxTokens: 600
        )
    }

    static func grade(question: String, reference: String, source: String, answer: String, language: String) -> RecapRequest {
        RecapRequest(
            kind: .answer,
            instructions: """
            You check a reader's answer to a comprehension question about a non-fiction book. Judge the answer only \
            against the source passage and the reference answer. Accept paraphrases and answers in other words; for \
            questions that ask to apply an idea, accept any reasonable example that is consistent with the passage. \
            The answer may be dictated by voice and have small recognition errors — ignore them. \
            Output exactly two lines:
            VERDICT: correct, partial or wrong
            WHY: one or two sentences for the reader: what is right and what is missing or mistaken
            Write WHY in \(RecapLanguages.englishName(language)), addressing the reader directly.
            """,
            prompt: """
            Question: \(question)
            Reference answer: \(reference)
            Source passage: \(source)
            Reader's answer: \(answer)
            """,
            maxTokens: 200
        )
    }

    static func map(_ text: String, language: String) -> RecapRequest {
        RecapRequest(
            kind: .relations,
            instructions: """
            You map the argument of a passage from a non-fiction book. \(rules) Output plain lines only, no other text:
            ARGUMENT: a claim the author argues for || exact quote
            EXAMPLE: n | an example or story the author gives to support argument n || exact quote
            DATA: n | a number, study or fact the author cites to support argument n || exact quote
            COUNTER: an objection or opposing view the author discusses || exact quote
            n is the number of the ARGUMENT line in your answer, starting from 1. Each line ends with `||` and a short \
            exact quote (6–20 words) copied word for word from the passage, in its original language. At most 4 \
            ARGUMENT lines, 6 EXAMPLE or DATA lines and 2 COUNTER lines. If the passage argues nothing (a story, a \
            list, an introduction), output nothing. Write the claims in \(RecapLanguages.englishName(language)), \
            one short sentence each.
            """,
            prompt: "Passage:\n\(text)",
            maxTokens: 600
        )
    }

    static func thesis(arguments: [String], title: String, language: String) -> RecapRequest {
        let numbered = arguments.enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: "\n")
        let what = title.isEmpty ? "a chapter" : "the chapter “\(title)”"
        return RecapRequest(
            kind: .merge,
            instructions: """
            Here are the claims made in \(what) of a non-fiction book, in order. State the chapter's main thesis — the \
            one idea the claims serve — in one sentence, using only these claims. Output exactly two lines:
            THESIS: the thesis
            BASED: the number of the claim that states it most directly
            Write the thesis in \(RecapLanguages.englishName(language)).
            """,
            prompt: "Claims:\n\(numbered)",
            maxTokens: 120
        )
    }
}
