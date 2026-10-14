import Foundation
import MBookDomain
import Testing
@testable import MBookFormats

@Suite("Исправить текст: чистые преобразования")
struct TextCleanupTests {
    func run(_ text: String, _ options: TextCleanupOptions, language: String = "ru", frequencies: [String: Int] = [:]) -> (String, CleanupTally) {
        var tally = CleanupTally(collectsExamples: true)
        let cleaner = TextCleaner(options: options, language: language, dictionary: .init(frequencies: frequencies))
        return (cleaner.clean(text: text, tally: &tally), tally)
    }

    // MARK: - Типографика

    @Test func dashesQuotesEllipsisRussian() {
        let (text, tally) = run("Он сказал: \"Иди - и не оглядывайся...\" -- и ушёл.", TextCleanupOptions(typography: true))
        #expect(text == "Он сказал: «Иди\u{00A0}— и\u{00A0}не оглядывайся…»\u{00A0}— и\u{00A0}ушёл.")
        #expect(tally[.quotes] == 2)
        #expect(tally[.dash] == 2)
        #expect(tally[.ellipsis] == 1)
        #expect(tally[.nbsp] == 2)
    }

    @Test func dialogueDashAtParagraphStart() {
        let (text, _) = run("- Привет, - сказал он.", TextCleanupOptions(typography: true))
        #expect(text == "— Привет,\u{00A0}— сказал он.")
    }

    @Test func nestedQuotesRussian() {
        let (text, _) = run("Он прочёл: \"книга \"Война и мир\" лежит\".", TextCleanupOptions(typography: true))
        #expect(text == "Он прочёл: «книга „Война и\u{00A0}мир“ лежит».")
    }

    @Test func englishQuotesStayEnglish() {
        let (text, _) = run("She said \"yes\"... and left -- quickly.", TextCleanupOptions(typography: true), language: "en")
        #expect(text == "She said “yes”… and left — quickly.")
    }

    @Test func hyphensInWordsAreKept() {
        let (text, tally) = run("кто-то сказал что-нибудь по-русски", TextCleanupOptions(typography: true))
        #expect(text.contains("кто-то") && text.contains("что-нибудь") && text.contains("по-русски"))
        #expect(tally[.dash] == 0)
    }

    @Test func fourDotsAreNotEllipsis() {
        let (text, _) = run("Так.... и всё", TextCleanupOptions(typography: true))
        #expect(text.hasPrefix("Так...."))
    }

    // MARK: - Ё

    @Test func yoOnlyUnambiguous() {
        let (text, tally) = run("Еще все черное, ее нашел Петр, а небо и все остальное — ничего.", TextCleanupOptions(yo: true))
        #expect(text == "Ещё все чёрное, её нашёл Пётр, а небо и все остальное — ничего.")
        #expect(tally[.yo] == 5)
    }

    @Test func yoKeepsCase() {
        #expect(YoDictionary.yo(for: "ЕЩЕ") == "ЕЩЁ")
        #expect(YoDictionary.yo(for: "Идет") == "Идёт")
        #expect(YoDictionary.yo(for: "все") == nil)
        #expect(YoDictionary.yo(for: "небо") == nil)
        #expect(YoDictionary.yo(for: "поем") == nil)
        #expect(YoDictionary.yo(for: "шлем") == nil)
        #expect(YoDictionary.yo(for: "легко") == nil)
        #expect(YoDictionary.yo(for: "ещё") == nil)
    }

    @Test func yoDictionaryHasNoAmbiguousKeys() {
        for key in YoDictionary.ambiguous { #expect(YoDictionary.map[key] == nil) }
        #expect(YoDictionary.map.count > 1_500)
    }

    // MARK: - Дореформенная

    @Test func prereformBasics() {
        let source = "Въ лѣсу стоялъ домъ добраго человѣка, и было ему хорошаго мало; разсказъ о большаго синяго моря. Россiя, мiръ, ѳеатръ."
        let (text, tally) = run(source, TextCleanupOptions(prereform: true))
        #expect(text == "В лесу стоял дом доброго человека, и было ему хорошего мало; рассказ о большого синего моря. Россия, мир, феатр.")
        #expect(tally[.prereform] >= 10)
    }

    @Test func prereformPrefixesAndExceptions() {
        let (text, _) = run("безпокойство изтребить возка низкий благо Чикаго ихъ", TextCleanupOptions(prereform: true))
        #expect(text == "беспокойство истребить возка низкий благо Чикаго их")
    }

    @Test func prereformDetection() {
        #expect(PrereformOrthography.detect("Въ лѣсу"))
        #expect(!PrereformOrthography.detect(String(repeating: "Обычный современный текст без старых букв. ", count: 20)))
    }

    // MARK: - OCR

    @Test func latinLettersInRussianWords() {
        // «мaмa» с латинской a, «сoн» с латинской o; английское слово остаётся.
        let (text, tally) = run("Пришла мaмa, a сoн был iPhone и Cat", TextCleanupOptions(ocrFixes: true))
        #expect(text == "Пришла мама, a сон был iPhone и Cat")
        #expect(tally[.latin] == 2)
    }

    @Test func cyrillicLettersInEnglishWord() {
        // «Нello» с кириллической Н в английской книге.
        let (text, _) = run("Нello world", TextCleanupOptions(ocrFixes: true), language: "en")
        #expect(text == "Hello world")
    }

    @Test func rnToMOnlyByFrequency() {
        let frequencies = ["modern": 5, "rnodern": 1, "corner": 4]
        let (text, tally) = run("rnodern corner Rnodern", TextCleanupOptions(ocrFixes: true), language: "en", frequencies: frequencies)
        #expect(text == "modern corner Modern")
        #expect(tally[.rnM] == 2)
        let (untouched, _) = run("rnodern", TextCleanupOptions(ocrFixes: true), language: "en")
        #expect(untouched == "rnodern")
    }

    // MARK: - Строки

    static let wrapped = [
        "Он шёл по улице и думал о том, что завтра будет новый",
        "день, и всё начнётся сначала. Солнце садилось за дома,",
        "и тени становились длиннее с каждой минутой, а на ули-",
        "це зажигались фонари. Он остановился.",
        "Ночь пришла незаметно, как приходит всегда, без спроса",
        "и без предупреждения.",
        "Белеет парус одинокой",
        "В тумане моря голубом!",
        "— Куда ты? — спросил его кто-то из темноты подворотни.",
        "— Домой, — ответил он и пошёл дальше по мокрой улице.",
    ]

    @Test func unwrapLinesKeepsVerseAndDialogue() {
        let paragraphs = Self.wrapped.map { DocumentNode.block(.paragraph, attrs: NodeAttributes(), children: [.text($0)]) }
        let node = DocumentNode.block(.section(id: nil), attrs: NodeAttributes(), children: paragraphs)
        var tally = CleanupTally(collectsExamples: true)
        let cleaner = TextCleaner(options: TextCleanupOptions(unwrapLines: true), language: "ru",
                                  dictionary: .init(frequencies: TextRewriting.frequencies(Self.wrapped)))
        guard case let .block(_, _, children) = cleaner.clean(node, tally: &tally) else { Issue.record("не блок"); return }
        let texts = children.map(\.plainText)
        #expect(texts == [
            "Он шёл по улице и думал о том, что завтра будет новый день, и всё начнётся сначала. Солнце садилось за дома, и тени становились длиннее с каждой минутой, а на улице зажигались фонари. Он остановился.",
            "Ночь пришла незаметно, как приходит всегда, без спроса и без предупреждения.",
            "Белеет парус одинокой",
            "В тумане моря голубом!",
            "— Куда ты? — спросил его кто-то из темноты подворотни.",
            "— Домой, — ответил он и пошёл дальше по мокрой улице.",
        ])
        #expect(tally[.hyphen] == 1)
        #expect(tally[.unwrap] == 3)
    }

    @Test func innerHyphensJoinedInParagraph() {
        var tally = CleanupTally()
        let text = LineUnwrapper.joinInnerHyphens("на ули- це горели фонари, кто- то шёл, Санкт- Петербург", frequencies: [:], tally: &tally)
        #expect(text == "на улице горели фонари, кто- то шёл, Санкт- Петербург")
    }

    @Test func hyphenJoinerUsesBookFrequencies() {
        #expect(HyphenJoiner.joins(left: "ули", right: "це", frequencies: [:]))
        #expect(!HyphenJoiner.joins(left: "кто", right: "то", frequencies: [:]))
        #expect(!HyphenJoiner.joins(left: "Санкт", right: "Петербург", frequencies: [:]))
        #expect(!HyphenJoiner.joins(left: "сине", right: "зелёный", frequencies: ["сине-зелёный": 3]))
        #expect(HyphenJoiner.joins(left: "по", right: "мочь", frequencies: [:]))
        #expect(!HyphenJoiner.joins(left: "по", right: "русски", frequencies: [:]))
    }

    // MARK: - Документ и выравнивание

    @Test func cleanedDocumentKeepsSpineAndCountsInPreview() async throws {
        let base = try SimpleDocument(metadata: BookMetadata(title: "Тест", language: "ru"), chapters: [
            .init(title: "Глава 1", node: .block(.section(id: nil), attrs: .none, children: [
                .block(.heading(level: 1), attrs: .none, children: [.text("Глава 1")]),
                .block(.paragraph, attrs: .none, children: [.text("Еще \"слово\" -- и всё.")]),
            ])),
            .init(title: "Глава 2", node: .block(.section(id: nil), attrs: .none, children: [
                .block(.paragraph, attrs: .none, children: [.text("Он нашел ее...")]),
            ])),
        ])
        let options = TextCleanupOptions(typography: true, yo: true)
        let document = await CleanedDocument.open(base: base, options: options)
        #expect(document.spine.count == 2)
        let first = try await document.content(of: document.spine[0]).plainText
        #expect(first.contains("Ещё «слово»\u{00A0}— и\u{00A0}всё."))
        let second = try await document.content(of: document.spine[1]).plainText
        #expect(second == "Он нашёл её…")
        let tally = await CleanedDocument.preview(base: base, options: options)
        #expect(tally[.yo] == 3)
        #expect(tally[.quotes] == 2)
        #expect(tally.examples.contains { $0.kind == .yo && $0.before.contains("нашел") && $0.after.contains("нашёл") })
        // Пустой набор — книга как есть.
        let same = await CleanedDocument.open(base: base, options: TextCleanupOptions())
        #expect(same is SimpleDocument)
    }

    @Test func alignmentMapsOffsetsAcrossEdits() {
        let old = "Он сказал: \"Иди -- и не оглядывайся...\" и ушел домой."
        let new = "Он сказал: «Иди\u{00A0}— и\u{00A0}не оглядывайся…» и ушёл домой."
        let alignment = TextOffsetMap(old: old, new: new)
        func offset(_ text: String, _ needle: String) -> Int { (text as NSString).range(of: needle).location }
        #expect(alignment.map(offset(old, "оглядывайся")) == offset(new, "оглядывайся"))
        #expect(alignment.map(offset(old, "домой")) == offset(new, "домой"))
        #expect(alignment.map(0) == 0)
        #expect(alignment.inverse.map(offset(new, "домой")) == offset(old, "домой"))
        // Внутри правки — её начало.
        #expect(alignment.map(offset(old, "...")) == offset(new, "…"))
    }

    @Test func alignmentIsLinearOnLongText() {
        let paragraph = "Ещё \"один\" абзац -- с правками... "
        let old = String(repeating: paragraph, count: 20_000)
        var tally = CleanupTally()
        let new = TextCleaner(options: TextCleanupOptions(typography: true), language: "ru").clean(text: old, tally: &tally)
        let start = Date()
        let alignment = TextOffsetMap(old: old, new: new)
        #expect(Date().timeIntervalSince(start) < 5)
        let target = (old as NSString).length - 20
        let mapped = alignment.map(target)
        #expect((new as NSString).substring(with: NSRange(location: mapped, length: 5)) == (old as NSString).substring(with: NSRange(location: target, length: 5)))
    }
}
