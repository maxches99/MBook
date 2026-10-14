import Foundation

/// Отрывки из книги, которую читают сейчас, и вопросы к ним от модели на устройстве
/// (ADR-106). Отрывки — подряд с места чтения: калибровка — это просто следующие
/// страницы книги в разной вёрстке, без спойлеров дальше этих страниц.
public enum CalibrationQuiz {
    /// Нарезать текст на отрывки по абзацам и предложениям, начиная с `offset`:
    /// каждый — от `minLength` до `maxLength` знаков. Короткие абзацы (заголовки,
    /// реплики) склеиваются; длинный абзац режется по концу предложения.
    public static func passages(
        in text: String, from offset: Int, count: Int, language: String, source: String,
        minLength: Int = 300, maxLength: Int = 600, idPrefix: String = "book"
    ) -> [CalibrationPassage] {
        let start = text.index(text.startIndex, offsetBy: min(max(offset, 0), text.count))
        // С начала следующего абзаца: середина абзаца — не начало мысли.
        var rest = text[start...]
        if offset > 0, let newline = rest.firstIndex(of: "\n") { rest = rest[rest.index(after: newline)...] }

        var result: [CalibrationPassage] = []
        var current = ""
        func flush() {
            let trimmed = current.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.count >= minLength {
                result.append(CalibrationPassage(
                    id: "\(idPrefix)-\(result.count)", language: language, source: source, text: trimmed, questions: []
                ))
            }
            current = ""
        }
        for paragraph in rest.split(separator: "\n", omittingEmptySubsequences: true) {
            guard result.count < count else { break }
            let line = paragraph.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            for sentence in sentences(line) {
                if !current.isEmpty, current.count + sentence.count + 1 > maxLength { flush() }
                guard result.count < count else { break }
                current += (current.isEmpty || current.hasSuffix("\n") ? "" : " ") + sentence
            }
            if current.count >= minLength { flush() } else if !current.isEmpty { current += "\n" }
        }
        if result.count < count { flush() }
        return Array(result.prefix(count))
    }

    /// Предложения абзаца: по «. », «! », «? », «… » перед заглавной или кавычкой/тире.
    static func sentences(_ paragraph: String) -> [String] {
        var result: [String] = []
        var current = ""
        let characters = Array(paragraph)
        for (index, character) in characters.enumerated() {
            current.append(character)
            guard ".!?…".contains(character), index + 2 < characters.count, characters[index + 1] == " " else { continue }
            let next = characters[index + 2]
            if next.isUppercase || "«\"—–(".contains(next) {
                result.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
            }
        }
        let tail = current.trimmingCharacters(in: .whitespaces)
        if !tail.isEmpty { result.append(tail) }
        return result
    }

    // MARK: - Вопросы от модели

    /// Запрос к модели: два вопроса с тремя вариантами о фактах из отрывка.
    public static func request(for passage: CalibrationPassage) -> RecapRequest {
        let language = RecapLanguages.englishName(RecapLanguages.code(passage.language))
        let instructions = """
        You write reading comprehension checks. Ask only about facts stated explicitly in the passage: \
        who, what, where, how many. Never ask about anything outside the passage. Write in \(language). \
        Use exactly this format and nothing else:
        Q: question
        A) option
        B) option
        C) option
        Correct: letter
        """
        let prompt = """
        Write 2 multiple-choice questions, each with 3 short options and one correct answer, about this passage:

        \(passage.text)
        """
        // Ответ — пара вопросов: двухсот токенов хватает с запасом.
        return RecapRequest(kind: .answer, instructions: instructions, prompt: prompt, maxTokens: 260)
    }

    /// Разобрать ответ модели. Вопрос без трёх вариантов, без верного или с
    /// повторяющимися вариантами отбрасывается: лучше без вопроса, чем с кривым.
    public static func parse(_ response: String) -> [CalibrationQuestion] {
        var result: [CalibrationQuestion] = []
        var question: String?
        var options: [String] = []
        func finish(correct letter: Character?) {
            defer { question = nil; options = [] }
            guard let question, let letter,
                  let index = "ABCD".firstIndex(of: letter).map({ "ABCD".distance(from: "ABCD".startIndex, to: $0) })
            else { return }
            let candidate = CalibrationQuestion(text: question, options: options, correct: index)
            if candidate.isWellFormed, options.count == 3 { result.append(candidate) }
        }
        for raw in response.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "**", with: "")
            guard !line.isEmpty else { continue }
            let upper = line.uppercased()
            if upper.hasPrefix("Q:") || upper.hasPrefix("Q1:") || upper.hasPrefix("Q2:") || upper.range(of: #"^\d+[.)]\s"#, options: .regularExpression) != nil {
                let text = line.drop { $0 != ":" && $0 != "." && $0 != ")" }.dropFirst().trimmingCharacters(in: .whitespaces)
                question = text.isEmpty ? nil : text
                options = []
            } else if upper.hasPrefix("CORRECT") || upper.hasPrefix("ANSWER") || upper.hasPrefix("ОТВЕТ") || upper.hasPrefix("ВЕРНЫЙ") {
                let value = line.drop { $0 != ":" }.dropFirst().trimmingCharacters(in: .whitespaces).uppercased()
                let letter = value.first.map { letter -> Character in
                    // Модель иногда отвечает по-русски: «Б», «В».
                    switch letter {
                    case "А": "A"
                    case "Б": "B"
                    case "В": "C"
                    default: letter
                    }
                }
                finish(correct: letter)
            } else if question != nil, let first = upper.first, "ABCDАБВ".contains(first),
                      line.count > 2, [")", ".", ":"].contains(Array(line)[1]) {
                options.append(String(line.dropFirst(2)).trimmingCharacters(in: .whitespaces))
            }
        }
        return Array(result.prefix(2))
    }

    /// Вопросы к отрывку от модели; пусто — модель недоступна, отказалась или ответила
    /// не по формату.
    public static func questions(for passage: CalibrationPassage, model: any RecapLanguageModel) async -> [CalibrationQuestion] {
        guard let response = try? await model.respond(request(for: passage)) else { return [] }
        return parse(response)
    }
}
