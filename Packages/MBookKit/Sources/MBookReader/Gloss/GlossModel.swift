import Foundation

// MARK: - Подстрочник: модель на устройстве (ADR-107)

/// Запросы к модели на устройстве и разбор её ответов. Как у пересказа и связей
/// (ADR-043, ADR-063): инструкции — по-английски, ответ — простыми строками с
/// префиксами: такие проще разбирать и не жалко потерять половину.
public enum GlossPrompts {
    /// Уточнить глоссы предложения, где выравнивание не удалось. Модель видит только
    /// это предложение и его системный перевод.
    static func refine(sentence: String, translation: String, items: [String], source: String, target: String) -> RecapRequest {
        let list = items.enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: "\n")
        return RecapRequest(
            kind: .gloss,
            instructions: """
            You write an interlinear gloss for a language learner. For each numbered item from the \
            \(RecapLanguages.englishName(source)) sentence, give its meaning in this sentence in \
            \(RecapLanguages.englishName(target)): one to three words, in the form that fits this sentence, \
            preferring the exact words of the given translation. Output plain lines only, one per item: `n | gloss`. \
            No other text.
            """,
            prompt: "Sentence: \(sentence)\nTranslation: \(translation.isEmpty ? "(none)" : translation)\nItems:\n\(list)",
            maxTokens: 24 + items.count * 14
        )
    }

    /// Разбор предложения для читателя уровня `level`; объяснения — на языке `answer`.
    static func analysis(
        sentence: String, words: [String], translation: String?, source: String, answer: String, target: String,
        level: WordWiseLevel
    ) -> RecapRequest {
        let list = words.enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: "\n")
        let wantsTranslation = translation?.isEmpty ?? true
        return RecapRequest(
            kind: .analysis,
            instructions: """
            You are a language teacher. Explain a sentence from a \(RecapLanguages.englishName(source)) book to a learner \
            at CEFR level \(level.title). Write every explanation in \(RecapLanguages.englishName(answer)), short and simple \
            enough for that level. Output plain lines only, in these formats:
            W: n | lemma | part of speech | grammatical form (tense, person, number, case, gender, mood — what applies)
            G: topic | explanation in one or two sentences: why this form or construction is used here
            I: expression exactly as in the sentence | its meaning
            \(wantsTranslation ? "T: translation of the whole sentence into \(RecapLanguages.englishName(target))\n" : "")\
            Give one W line for each numbered word. Give one to four G lines about the grammar that matters most in \
            this sentence (tenses, cases, moods, agreement, word order). Give I lines only for idioms, phrasal verbs and \
            fixed expressions that are really in the sentence. Explain only this sentence; do not guess what happens next.
            """,
            prompt: "Sentence: \(sentence)\n"
                + (wantsTranslation ? "" : "Translation for reference: \(translation!)\n")
                + "Words:\n\(list)",
            maxTokens: 160 + words.count * 26
        )
    }

    /// Абзац проще — на языке оригинала, для уровня читателя. Модель видит абзац и
    /// конец предыдущего (для имён и связности) и ничего после — пересказу нечего выдать наперёд.
    static func simplify(paragraph: String, before: String, language: String, level: WordWiseLevel) -> RecapRequest {
        let context = before.isEmpty ? "" : "Text just before the passage (context only, do not rewrite it):\n\(before)\n\n"
        // Латиница и кириллица — три-четыре знака на токен; пересказ не длиннее оригинала с запасом.
        let estimate = paragraph.utf16.count / (RecapLanguages.isDense(language) ? 1 : 3)
        return RecapRequest(
            kind: .simplify,
            instructions: """
            Rewrite a passage from a book in simpler \(RecapLanguages.englishName(language)) for a reader at CEFR level \
            \(level.title). Keep the meaning, the events, the names and the order; use shorter sentences and more common \
            words. Do not add anything that is not in the passage, do not explain it and do not continue the story. \
            Write in \(RecapLanguages.englishName(language)) only. Output only the rewritten passage.
            """,
            prompt: "\(context)Passage:\n\(paragraph)",
            maxTokens: min(1200, estimate * 3 / 2 + 60)
        )
    }
}

/// Разбор ответов модели.
public enum GlossParser {
    /// «n | глосса» → номер (с нуля) и глосса.
    public static func numbered(_ text: String) -> [Int: String] {
        var result: [Int: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let digits = trimmed.prefix { $0.isNumber }
            guard let number = Int(digits), number > 0 else { continue }
            var rest = trimmed.dropFirst(digits.count).drop { " |.:)-–—".contains($0) }
            rest = rest.drop { $0 == " " }
            let gloss = clean(String(rest))
            if !gloss.isEmpty, result[number - 1] == nil { result[number - 1] = gloss }
        }
        return result
    }

    /// Разбор предложения: строки W, G, I, T.
    public struct Analysis: Sendable, Equatable {
        public struct Word: Sendable, Equatable {
            public var lemma: String
            public var partOfSpeech: String
            public var form: String
        }

        public var words: [Int: Word] = [:]
        public var grammar: [(topic: String, text: String)] = []
        public var idioms: [(phrase: String, meaning: String)] = []
        public var translation: String?

        public static func == (a: Analysis, b: Analysis) -> Bool {
            a.words == b.words && a.translation == b.translation
                && a.grammar.map(\.topic) == b.grammar.map(\.topic) && a.grammar.map(\.text) == b.grammar.map(\.text)
                && a.idioms.map(\.phrase) == b.idioms.map(\.phrase) && a.idioms.map(\.meaning) == b.idioms.map(\.meaning)
        }
    }

    public static func analysis(_ text: String) -> Analysis {
        var result = Analysis()
        for line in text.split(whereSeparator: \.isNewline) {
            var trimmed = line.trimmingCharacters(in: .whitespaces)
            // Модель иногда ставит маркер списка или жирный префикс.
            trimmed = String(trimmed.drop { "-*• ".contains($0) }).replacingOccurrences(of: "**", with: "")
            guard trimmed.count > 2, let colon = trimmed.firstIndex(of: ":"),
                  trimmed.distance(from: trimmed.startIndex, to: colon) <= 2 else { continue }
            let tag = trimmed[..<colon].uppercased()
            let body = trimmed[trimmed.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            let parts = body.split(separator: "|", omittingEmptySubsequences: false).map { clean(String($0)) }
            switch tag {
            case "W":
                guard parts.count >= 3 else { continue }
                let digits = parts[0].prefix { $0.isNumber }
                guard let number = Int(digits), number > 0, result.words[number - 1] == nil else { continue }
                result.words[number - 1] = Analysis.Word(
                    lemma: parts[1], partOfSpeech: parts[2], form: parts.count > 3 ? parts[3...].joined(separator: ", ") : ""
                )
            case "G":
                guard parts.count >= 2, !parts[1].isEmpty else { continue }
                result.grammar.append((parts[0], parts[1...].joined(separator: " ")))
            case "I":
                guard parts.count >= 2, !parts[0].isEmpty, !parts[1].isEmpty else { continue }
                result.idioms.append((parts[0], parts[1...].joined(separator: " ")))
            case "T":
                if !body.isEmpty, result.translation == nil { result.translation = clean(body) }
            default:
                continue
            }
        }
        return result
    }

    /// Без кавычек, обратных апострофов и пробелов по краям.
    static func clean(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: "`\"«»“”*")))
    }
}

/// Может ли модель на устройстве помочь с этой книгой.
public enum GlossModels {
    /// Модель есть и знает язык книги; nil — нет (почему — `availability`).
    public static func model(for source: String?) -> (any RecapLanguageModel)? {
        guard availability(for: source).isAvailable else { return nil }
        return RecapModels.system()
    }

    public static func availability(for source: String?) -> RecapAvailability {
        let system = RecapModels.systemAvailability
        guard system.isAvailable else { return system }
        guard let source else { return .available }
        let code = RecapLanguages.code(source)
        return RecapModels.supportedLanguages.contains(code) ? .available : .unsupportedLanguage(code)
    }

    /// На каком языке объяснять: на языке читателя, если модель его знает, иначе — на языке книги.
    public static func answerLanguage(source: String, reader: String) -> String {
        let supported = RecapModels.supportedLanguages
        let interface = [reader] + Locale.preferredLanguages
        switch RecapLanguages.resolve(book: source, interface: interface, supported: supported) {
        case .answer(let code): return code
        case .unsupportedBook(let code): return code
        }
    }
}
