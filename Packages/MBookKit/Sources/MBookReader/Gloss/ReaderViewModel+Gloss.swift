import Foundation
import MBookTypeset
import NaturalLanguage

// MARK: - Разбор предложения и «Упростить абзац» (ADR-107)

extension ReaderViewModel {
    /// Язык текста книги: из метаданных, иначе тот, что определили подстрочник или подсказки.
    var glossTextLanguage: String? {
        WordFrequency.baseLanguage(textLanguage) ?? wordWise.gloss.language ?? wordWise.language
    }

    /// Пункты «Разбор» и «Упростить абзац» в меню выделения: книга не на языке читателя.
    /// Язык неизвестен — пункты есть: определим по абзацу.
    public var offersLanguageHelp: Bool {
        !InterlinearSettings.sameLanguage(glossTextLanguage, wordWise.targetLanguage)
    }

    /// «Упростить абзац» — только с моделью на устройстве; на системе без неё пункта нет.
    public var offersSimplify: Bool {
        offersLanguageHelp && !RecapModels.systemAvailability.isHidden
    }

    /// Абзац выделения в единицах читателя: текст, где начинается в главе, и диапазон в строке вёрстки.
    private func glossParagraph(for range: NSRange) -> (text: String, offset: Int, typeset: NSRange)? {
        guard let chapter, range.location < chapter.typeset.length else { return nil }
        let typeset = chapter.typeset
        let string = typeset.attributed.string as NSString
        let paragraph = string.paragraphRange(for: NSRange(location: range.location, length: 0))
        let text = typeset.plainText(in: paragraph)
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return (text, typeset.plainOffset(for: paragraph.location), paragraph)
    }

    private func glossLanguage(for text: String) -> String {
        if let known = glossTextLanguage { return known }
        return NLLanguageRecognizer.dominantLanguage(for: text).flatMap { WordFrequency.baseLanguage($0.rawValue) } ?? "en"
    }

    /// Лист «Разбор» для предложения, в котором стоит выделение (`range` — в строке вёрстки).
    public func sentenceAnalysis(for range: NSRange) -> SentenceAnalysisSession? {
        guard let chapter, let paragraph = glossParagraph(for: range) else { return nil }
        let typeset = chapter.typeset
        let language = glossLanguage(for: paragraph.text)
        let selectionStart = typeset.plainOffset(for: range.location) - paragraph.offset
        let selectionEnd = typeset.plainOffset(for: range.location + range.length) - paragraph.offset
        let local = NSRange(location: max(selectionStart, 0), length: max(selectionEnd - selectionStart, 0))
        guard let sentenceRange = GlossText.sentence(around: local, in: paragraph.text, language: language) else { return nil }
        let sentence = (paragraph.text as NSString).substring(with: sentenceRange)
        let availability = GlossModels.availability(for: language)
        let model = availability.isAvailable ? RecapModels.system() : nil
        let target = wordWise.targetLanguage
        let broker = wordWise.broker
        let spine = typeset.spineIndex
        var translate: SentenceAnalysisSession.Translate?
        if InterlinearController.isSupported {
            translate = { texts, source, target in try await broker.translate(texts, from: source, to: target) }
        }
        let add: SentenceAnalysisSession.AddToVocabulary = { [weak self] plainRange, translation in
            self?.addGlossWord(plainRange: plainRange, spine: spine, translation: translation) ?? false
        }
        let unavailable: String? = availability.isAvailable ? nil : availability.message
        let answer = GlossModels.answerLanguage(source: language, reader: target)
        return SentenceAnalysisSession(
            sentence: sentence, sentenceOffset: paragraph.offset + sentenceRange.location,
            language: language, targetLanguage: target, level: wordWise.settings.level,
            glossed: wordWise.gloss.glossed(sentence), translate: translate,
            model: model, modelUnavailable: unavailable, answerLanguage: answer,
            cache: SentenceAnalysisSession.defaultCache(), addToVocabulary: add
        )
    }

    /// «Упростить абзац» для абзаца выделения.
    public func paragraphSimplification(for range: NSRange) -> ParagraphSimplifySession? {
        guard let chapter, let paragraph = glossParagraph(for: range) else { return nil }
        let language = glossLanguage(for: paragraph.text)
        // Конец предыдущего абзаца — для имён и связности; после абзаца — ни знака.
        var before = ""
        if paragraph.typeset.location > 0 {
            let string = chapter.typeset.attributed.string as NSString
            let previous = string.paragraphRange(for: NSRange(location: paragraph.typeset.location - 1, length: 0))
            before = chapter.typeset.plainText(in: previous).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let availability = GlossModels.availability(for: language)
        return ParagraphSimplifySession(
            paragraph: paragraph.text, before: before, language: language, level: wordWise.settings.level,
            model: availability.isAvailable ? RecapModels.system() : nil,
            modelUnavailable: availability.isAvailable ? nil : availability.message,
            cache: ParagraphSimplifySession.defaultCache()
        )
    }

    /// Слово или выражение из разбора — в словарик, с переводом, если своего нет.
    func addGlossWord(plainRange: NSRange, spine: Int, translation: String?) -> Bool {
        guard let chapter, chapter.typeset.spineIndex == spine,
              let range = chapter.typeset.typesetRange(plainOffset: plainRange.location, plainLength: plainRange.length),
              let word = addWord(range: range) else { return false }
        if word.translation == nil, let translation, !translation.isEmpty { setTranslation(translation, forWord: word.id) }
        return true
    }
}
