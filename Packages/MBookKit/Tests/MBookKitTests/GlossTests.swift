import CoreGraphics
import CoreText
import Foundation
import MBookDomain
import Testing
@testable import MBookFormatFB2
@testable import MBookReader
@testable import MBookTypeset

@Suite("Подстрочник и разбор предложения (ADR-107)")
struct GlossTests {
    // MARK: - Помощники

    /// Разметка без системных моделей: лемма и часть речи по словарику теста.
    struct StubTagger: GlossTagger {
        var map: [String: (String?, GlossWordClass)] = [:]

        func tag(_ text: String, ranges: [NSRange], language: String) -> [(lemma: String?, wordClass: GlossWordClass)] {
            let string = text as NSString
            return ranges.map { range in
                let word = string.substring(with: range).lowercased()
                if let found = map[word] { return (found.0, found.1) }
                return (nil, .unknown)
            }
        }
    }

    static let english = StubTagger(map: [
        "she": ("she", .pronoun), "he": ("he", .pronoun), "had": ("have", .verb), "already": ("already", .adverb),
        "given": ("give", .verb), "gave": ("give", .verb), "up": ("up", .particle), "when": ("when", .conjunction),
        "turned": ("turn", .verb), "the": ("the", .determiner), "lights": ("light", .noun), "off": ("off", .particle),
        "and": ("and", .conjunction), "looked": ("look", .verb), "after": ("after", .preposition),
        "children": ("child", .noun), "of": ("of", .preposition), "course": ("course", .noun), "it": ("it", .pronoun),
        "is": ("be", .verb), "rain": ("rain", .noun), "had_": ("have", .verb), "not": ("not", .adverb),
        "stopped": ("stop", .verb), "for": ("for", .preposition), "a": ("a", .determiner), "week": ("week", .noun),
        "nobody": ("nobody", .pronoun), "knew": ("know", .verb), "where": ("where", .adverb),
        "fishing": ("fishing", .noun), "boats": ("boat", .noun), "gone": ("go", .verb), "house": ("house", .noun),
        "old": ("old", .adjective), "street": ("street", .noun), "in": ("in", .preposition),
    ])

    static let russian = StubTagger(map: [
        "она": ("она", .pronoun), "уже": ("уже", .adverb), "сдалась": ("сдаться", .verb), "когда": ("когда", .conjunction),
        "он": ("он", .pronoun), "выключил": ("выключить", .verb), "свет": ("свет", .noun), "и": ("и", .conjunction),
        "присматривал": ("присматривать", .verb), "за": ("за", .preposition), "детьми": ("ребёнок", .noun),
        "сдаваться": ("сдаваться", .verb), "выключать": ("выключать", .verb), "присматривать": ("присматривать", .verb),
        "дети": ("ребёнок", .noun), "ребёнок": ("ребёнок", .noun), "уже_": ("уже", .adverb), "в": ("в", .preposition),
        "дом": ("дом", .noun), "доме": ("дом", .noun), "старом": ("старый", .adjective), "старый": ("старый", .adjective),
    ])

    static func temporary(_ name: String) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("\(name)-\(UUID().uuidString)")
    }

    static func tokens(_ sentence: String, language: String = "en", tagger: any GlossTagger = english) -> [GlossToken] {
        GlossText.tokens(in: sentence, language: language, tagger: tagger)
    }

    static func phrases(_ sentence: String, language: String = "en", tagger: any GlossTagger = english) -> [String] {
        let tokens = tokens(sentence, language: language, tagger: tagger)
        return GlossPhrases.find(in: tokens, sentence: sentence, language: language).map { phrase in
            phrase.tokens.map { tokens[$0].surface }.joined(separator: " ") + " = " + phrase.canonical
        }
    }

    // MARK: - Выражения

    @Test("Фразовые глаголы: вплотную, через дополнение; предлог — не частица")
    func phrasalVerbs() {
        #expect(Self.phrases("She had already given up.") == ["given up = give up"])
        #expect(Self.phrases("He turned the lights off and left.") == ["turned off = turn off"])
        // «after» — предлог: фразовым глаголом по правилу не считается, но «look after» есть в списке.
        #expect(Self.phrases("He looked after the children.") == ["looked after = look after"])
        #expect(Self.phrases("Of course it is.") == ["Of course = of course"])
        // Глагол без частицы — ничего.
        #expect(Self.phrases("Nobody knew where the boats had gone.").isEmpty)
    }

    @Test("Немецкие отделяемые приставки: второе место, конец части предложения, вопрос")
    func separableVerbs() {
        let none = StubTagger()
        #expect(Self.phrases("Er kommt morgen um acht Uhr an, aber sie schläft.", language: "de", tagger: none)
            == ["kommt an = ankommt"])
        #expect(Self.phrases("Der alte Mann kommt morgen an.", language: "de", tagger: none) == ["kommt an = ankommt"])
        #expect(Self.phrases("Kommst du mit?", language: "de", tagger: none) == ["Kommst mit = mitkommst"])
        #expect(Self.phrases("Ich warte auf ihn.", language: "de", tagger: none).isEmpty)
        #expect(Self.phrases("Es gibt zum Beispiel nichts.", language: "de", tagger: none)
            == ["Es gibt = es gibt", "zum Beispiel = zum Beispiel"])
    }

    @Test("Обороты из списков: французский с лишним словом, испанский по лемме, русский")
    func idiomLists() {
        let none = StubTagger()
        #expect(Self.phrases("Il s'est rendu compte qu'elle partait tout de suite.", language: "fr", tagger: none)
            == ["s rendu compte = se rendre compte", "tout de suite = tout de suite"])
        let spanish = StubTagger(map: ["dio": ("dar", .verb), "se": ("se", .pronoun), "cuenta": ("cuenta", .noun)])
        #expect(Self.phrases("Se dio cuenta de repente.", language: "es", tagger: spanish)
            == ["Se dio cuenta = darse cuenta", "de repente = de repente"])
        #expect(Self.phrases("Он ушёл, потому что всё равно опоздал.", language: "ru", tagger: none)
            == ["потому что = потому что", "всё равно = всё равно"])
    }

    // MARK: - Предложения и единицы

    @Test("План главы: предложения с точными местами, артикли и имена без глосс, выражение — одна единица")
    func planner() {
        let text = "She had already given up. The rain had not stopped for a week.\nNobody knew where Harker had gone."
        let plan = GlossPlanner(language: "en", tagger: Self.english).plan(text)
        #expect(plan.count == 3)
        let string = text as NSString
        for sentence in plan { #expect(string.substring(with: sentence.range) == sentence.text) }
        let first = plan[0]
        #expect(first.units.map { first.surface(of: $0) } == ["She", "had", "already", "given up"])
        #expect(first.units.last?.lookup == "give up")
        #expect(first.units.last?.isPhrase == true)
        // «The» и «a» — артикли, без глосс.
        #expect(!plan[1].units.contains { plan[1].surface(of: $0).lowercased() == "the" || plan[1].surface(of: $0) == "a" })
        // Имя посреди предложения, нигде не написанное строчными, — без глоссы.
        #expect(!plan[2].units.contains { plan[2].surface(of: $0) == "Harker" })
        // Место единицы в главе.
        let unit = first.units.last!
        #expect(string.substring(with: first.plainRange(of: unit)) == "given up")
    }

    @Test("Выражение не подряд: глосса над первым словом, в списке — через «…»")
    func discontinuousUnit() {
        let text = "He turned the lights off."
        let sentence = GlossPlanner(language: "en", tagger: Self.english).plan(text)[0]
        let unit = sentence.units.first { $0.isPhrase }!
        #expect(sentence.surface(of: unit) == "turned … off")
        #expect((text as NSString).substring(with: sentence.plainRange(of: unit)) == "turned")
    }

    @Test("Плотность: от «только незнакомых» до «каждого слова», выражения и учимые слова — всегда")
    func density() {
        let text = "She had already given up when he turned the lights off."
        let sentence = GlossPlanner(language: "en", tagger: Self.english).plan(text)[0]
        let frequency = WordFrequency(words: ["she", "had", "have", "he", "when", "the", "already", "turn", "light"]
            + (0..<3000).map { "w\($0)" })
        func shown(_ density: GlossDensity, knowledge: GlossPlanner.Knowledge = .init()) -> [String] {
            sentence.units.filter {
                GlossPlanner.shows($0, in: sentence, density: density, level: .b1, frequency: frequency, knowledge: knowledge)
            }.map { sentence.surface(of: $0) }
        }
        var previous = Int.max
        for density in GlossDensity.allCases.reversed() {
            let count = shown(density).count
            #expect(count <= previous, "плотность \(density) не больше более густой")
            previous = count
        }
        #expect(shown(.everyWord).count == sentence.units.count)
        // Выражения — при любой плотности.
        #expect(shown(.unknownOnly).contains("given up"))
        #expect(shown(.unknownOnly).contains("turned … off"))
        #expect(!shown(.unknownOnly).contains("She"))
        // «Знаю» прячет слово везде, кроме «каждого слова»; учимое показывается всегда.
        let known = GlossPlanner.Knowledge(known: ["give up"], learned: [], learning: ["she"])
        #expect(!shown(.mostWords, knowledge: known).contains("given up"))
        #expect(shown(.everyWord, knowledge: known).contains("given up"))
        #expect(shown(.unknownOnly, knowledge: known).contains("She"))
    }

    // MARK: - Выравнивание

    static func targets(_ text: String) -> [GlossAligner.Target] {
        GlossText.tokens(in: text, language: "ru", tagger: russian).map { .init(surface: $0.surface, lemma: $0.lemma) }
    }

    @Test("Выравнивание: глосса — форма из перевода предложения, а не словарная")
    func alignment() {
        let text = "He turned the lights off and looked after the children."
        let sentence = GlossPlanner(language: "en", tagger: Self.english).plan(text)[0]
        let words = [
            "he": "он", "turn off": "выключать", "light": "свет", "and": "и", "look after": "присматривать за",
            "child": "дети",
        ]
        var dictionary: [String: [GlossAligner.Target]] = [:]
        for (key, value) in words { dictionary[WordWiseKey.make(key)] = Self.targets(value) }
        let result = GlossAligner.align(
            units: sentence.units, dictionary: dictionary,
            shortDictionary: Dictionary(uniqueKeysWithValues: words.map { (WordWiseKey.make($0.key), $0.value) }),
            target: Self.targets("Он выключил свет и присматривал за детьми.")
        )
        var glosses: [String: GlossEntry] = [:]
        for (index, entry) in result.glosses { glosses[sentence.surface(of: sentence.units[index])] = entry }
        #expect(glosses["turned … off"] == GlossEntry(text: "выключил", source: .aligned))
        #expect(glosses["lights"] == GlossEntry(text: "свет", source: .aligned))
        #expect(glosses["looked after"] == GlossEntry(text: "присматривал за", source: .aligned))
        #expect(glosses["children"] == GlossEntry(text: "детьми", source: .aligned), "по лемме: «дети» — «детьми»")
        #expect(glosses["He"]?.text == "Он")
        #expect(result.reliability >= GlossAligner.reliableShare)
    }

    @Test("Не нашлось в переводе: знаменательному — словарная форма, служебному — ничего; надёжность падает")
    func alignmentFallback() {
        let text = "She had already given up in the old house."
        let sentence = GlossPlanner(language: "en", tagger: Self.english).plan(text)[0]
        let words = ["she": "она", "have": "иметь", "already": "уже", "give up": "сдаваться", "in": "в", "old": "старый", "house": "дом"]
        var dictionary: [String: [GlossAligner.Target]] = [:]
        for (key, value) in words { dictionary[WordWiseKey.make(key)] = Self.targets(value) }
        let short = Dictionary(uniqueKeysWithValues: words.map { (WordWiseKey.make($0.key), $0.value) })
        // Перевод перефразирован: «сдалась» не похожа на «сдаваться», «доме» — по лемме.
        let result = GlossAligner.align(units: sentence.units, dictionary: dictionary, shortDictionary: short,
                                        target: Self.targets("В старом доме она уже сдалась."))
        var glosses: [String: GlossEntry] = [:]
        for (index, entry) in result.glosses { glosses[sentence.surface(of: sentence.units[index])] = entry }
        #expect(glosses["given up"] == GlossEntry(text: "сдаваться", source: .dictionary))
        #expect(glosses["house"] == GlossEntry(text: "доме", source: .aligned))
        #expect(glosses["old"] == GlossEntry(text: "старом", source: .aligned))
        #expect(glosses["in"]?.text == "В", "служебное слово — только найденное в переводе")
        #expect(glosses["had"] == GlossEntry(text: "иметь", source: .dictionary))

        // Перевод совсем другой — служебные слова без глосс, надёжность низкая.
        let bad = GlossAligner.align(units: sentence.units, dictionary: dictionary, shortDictionary: short,
                                     target: Self.targets("Ничего не вышло."))
        #expect(bad.reliability < GlossAligner.reliableShare)
        #expect(!bad.glosses.keys.contains { sentence.surface(of: sentence.units[$0]) == "in" })
    }

    @Test("Похожесть слов: лемма, слово, общее начало; разные слова — нет")
    func similarity() {
        #expect(GlossAligner.stemsMatch("свет", "света"))
        #expect(GlossAligner.stemsMatch("бежать", "бежал"))
        #expect(!GlossAligner.stemsMatch("дом", "доска"))
        #expect(!GlossAligner.stemsMatch("он", "она"))
        #expect(GlossAligner.similarity(.init(surface: "дети", lemma: "ребёнок"), .init(surface: "детьми", lemma: "ребенок")) == 3)
    }

    // MARK: - Вёрстка глосс

    static let column = CGSize(width: 320, height: 520)
    static let sentence = "The gossamer curtain moved slowly while nobody knew where the fishing boats had gone. "

    static func chapter(gap: Bool = true) -> TypesetChapter {
        let node = DocumentNode.block(.section(id: nil), attrs: NodeAttributes(), children: (0..<10).map { _ in
            .block(.paragraph, attrs: NodeAttributes(), children: [.text(String(repeating: sentence, count: 3))])
        })
        return AttributedBuilder(settings: ReaderSettings(hyphenation: false)).build(.init(
            node: node, spineIndex: 0, columnWidth: column.width, columnHeight: column.height, bookLanguage: "en", wordWise: gap
        ))
    }

    /// Глосса над каждым словом страницы.
    static func everyWord(on layout: PageLayout, in chapter: TypesetChapter, text: @escaping (String) -> String) -> [WordHint] {
        let string = chapter.attributed.string as NSString
        var result: [WordHint] = []
        string.enumerateSubstrings(in: layout.visibleRange, options: .byWords) { word, range, _, _ in
            guard let word else { return }
            result.append(WordHint(range: range, text: text(word), lemma: word, surface: word, isGloss: true))
        }
        return result
    }

    @Test("Глоссы над каждым словом: все на месте, не налезают друг на друга и на строки, в колонке")
    func glossLayout() throws {
        let chapter = Self.chapter()
        let page = Paginator().paginate(chapter, columnSize: Self.column)[0]
        let layout = PageLayout(page: page, chapter: chapter, columnSize: Self.column)
        let hints = Self.everyWord(on: layout, in: chapter) { "перевод-\($0.count)" }
        let placements = layout.hintPlacements(hints, in: chapter)
        #expect(placements.count == hints.count, "у каждого слова своя глосса")
        let sorted = placements.sorted { ($0.origin.y, $0.origin.x) > ($1.origin.y, -$1.origin.x) }
        for (index, placement) in sorted.enumerated() {
            let rect = placement.textRect
            #expect(rect.minX >= -0.5 && rect.maxX <= Self.column.width + 0.5)
            for other in sorted[(index + 1)...] where abs(other.hitRect.minY - placement.hitRect.minY) < 0.5 {
                #expect(!rect.insetBy(dx: 0.5, dy: 0).intersects(other.textRect.insetBy(dx: 0.5, dy: 0)), "глоссы не слипаются")
            }
            for line in 0..<layout.lineCount {
                let lineRange = CTLineGetStringRange(layout.lines[line])
                for lineRect in layout.rects(for: NSRange(location: lineRange.location, length: lineRange.length)) {
                    #expect(!lineRect.insetBy(dx: 0, dy: 0.5).intersects(rect), "глосса не налезает на строку")
                }
            }
        }
        // Длинная глосса мельчает или обрезается, но не пропадает.
        let long = Self.everyWord(on: layout, in: chapter) { _ in "очень длинный перевод этого слова" }
        let squeezed = layout.hintPlacements(long, in: chapter)
        #expect(squeezed.count >= long.count * 9 / 10)
        #expect(squeezed.contains { $0.label.hasSuffix("…") })
        #expect(squeezed.allSatisfy { $0.hint.text == "очень длинный перевод этого слова" }, "в карточку уходит полный текст")
    }

    @Test("Глоссы рисуются тем же путём, что подсказки, и только в зазоре")
    func glossDrawing() throws {
        let chapter = Self.chapter()
        let page = Paginator().paginate(chapter, columnSize: Self.column)[0]
        let layout = PageLayout(page: page, chapter: chapter, columnSize: Self.column)
        let hints = Self.everyWord(on: layout, in: chapter) { $0.uppercased() }
        let placements = layout.hintPlacements(hints, in: chapter)
        // Попадание по глоссе находит её слово.
        let first = try #require(placements.first)
        let hit = layout.hint(at: CGPoint(x: first.textRect.midX, y: first.textRect.midY), among: hints, in: chapter)
        #expect(hit == first.hint)
    }

    // MARK: - Ответы модели

    @Test("Ответы модели: нумерованные глоссы и строки разбора, с маркерами и без")
    func parsers() {
        let numbered = GlossParser.numbered("1 | сдалась\n2. выключил\n3) `свет`\nчто-то ещё\n2 | повтор")
        #expect(numbered == [0: "сдалась", 1: "выключил", 2: "свет"])
        let analysis = GlossParser.analysis("""
        W: 1 | have | auxiliary verb | past simple
        - **W:** 2 | give up | phrasal verb | past participle
        G: Past Perfect | Действие закончилось раньше другого действия в прошлом.
        I: given up | сдаться
        T: Она уже сдалась.
        мусор
        """)
        #expect(analysis.words[0]?.lemma == "have")
        #expect(analysis.words[1]?.form == "past participle")
        #expect(analysis.grammar.map(\.topic) == ["Past Perfect"])
        #expect(analysis.idioms.map(\.meaning) == ["сдаться"])
        #expect(analysis.translation == "Она уже сдалась.")
    }

    /// Модель на подмену: отвечает тем, что вернёт `answer`, и записывает запросы.
    final class FakeModel: RecapLanguageModel, @unchecked Sendable {
        let lock = NSLock()
        var recorded: [RecapRequest] = []
        let answer: @Sendable (RecapRequest) throws -> String

        init(answer: @escaping @Sendable (RecapRequest) throws -> String) {
            self.answer = answer
        }

        var requests: [RecapRequest] { lock.withLock { recorded } }

        func stream(_ request: RecapRequest) -> AsyncThrowingStream<String, any Error> {
            lock.withLock { recorded.append(request) }
            return AsyncThrowingStream { continuation in
                do {
                    let text = try answer(request)
                    continuation.yield(String(text.prefix(text.count / 2)))
                    continuation.yield(text)
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
        }
    }

    // MARK: - Разбор предложения

    @MainActor
    @Test("Разбор: слова и выражения сразу, перевод и грамматика — потом, «В словарик» — по месту в главе")
    func sentenceAnalysis() async throws {
        let root = Self.temporary("analysis")
        defer { try? FileManager.default.removeItem(at: root) }
        let model = FakeModel { request in
            #expect(request.kind == .analysis)
            #expect(request.instructions.contains("B2"))
            return """
            W: 1 | she | pronoun | 3rd person singular
            W: 2 | have | auxiliary | past simple
            W: 4 | give | verb | past participle
            G: Past Perfect | Сдалась раньше, чем случилось что-то другое в прошлом.
            I: given up | сдаться
            I: in the end | в конце концов
            """
        }
        var added: [(NSRange, String?)] = []
        let cache = GlossFileCache<SentenceModelNotes>(fileURL: root.appendingPathComponent("a.json"), maxEntries: 10)
        let sentence = "She had already given up."
        let session = SentenceAnalysisSession(
            sentence: sentence, sentenceOffset: 100, language: "en", targetLanguage: "ru", level: .b2,
            translate: { texts, _, _ in Dictionary(uniqueKeysWithValues: texts.map { ($0, "Она уже сдалась.") }) },
            model: model, modelUnavailable: nil, answerLanguage: "en", tagger: Self.english, cache: cache,
            addToVocabulary: { range, translation in
                added.append((range, translation))
                return true
            }
        )
        // Сразу, без модели: слова с леммой и частью речи, выражение по правилам.
        #expect(session.words.map(\.surface) == ["She", "had", "already", "given", "up"])
        #expect(session.words[1].lemma == "have")
        #expect(session.words[3].wordClass == .verb)
        #expect(session.phrases.map(\.text) == ["given up"])

        await session.start()
        #expect(session.translation == "Она уже сдалась.")
        #expect(session.modelPhase == .done)
        #expect(session.words[3].form == "past participle")
        #expect(session.grammar.map(\.title) == ["Past Perfect"])
        #expect(session.phrases.first?.meaning == "сдаться", "идиома модели дополнила найденное правилом")
        // «in the end» в предложении нет — в словарик его не положить.
        let foreign = try #require(session.phrases.first { $0.text == "in the end" })
        #expect(foreign.plainRange == nil)

        session.add(session.words[3])
        session.add(session.phrases[0])
        #expect(added.map(\.0) == [NSRange(location: 100 + 16, length: 5), NSRange(location: 100 + 16, length: 8)])
        #expect(added.last?.1 == "сдаться")
        #expect(session.isAdded(session.phrases[0]))

        // Второй раз — из кэша, модель не зовут.
        let again = SentenceAnalysisSession(
            sentence: sentence, sentenceOffset: 0, language: "en", targetLanguage: "ru", level: .b2,
            translate: nil, model: model, modelUnavailable: nil, answerLanguage: "en", tagger: Self.english, cache: cache
        )
        await again.start()
        #expect(model.requests.count == 1)
        #expect(again.grammar.map(\.title) == ["Past Perfect"])
    }

    @MainActor
    @Test("Разбор без модели: честная пометка, морфология системы и перевод остаются")
    func sentenceAnalysisWithoutModel() async {
        let session = SentenceAnalysisSession(
            sentence: "He looked after the children.", sentenceOffset: 0, language: "en", targetLanguage: "ru", level: .a2,
            translate: { texts, _, _ in [texts[0]: "Он присматривал за детьми."] },
            model: nil, modelUnavailable: "Включите Apple Intelligence", answerLanguage: "ru", tagger: Self.english
        )
        await session.start()
        #expect(session.modelPhase == .unavailable("Включите Apple Intelligence"))
        #expect(session.translation == "Он присматривал за детьми.")
        #expect(session.words.allSatisfy { $0.form == nil })
        #expect(session.words.first { $0.surface == "children" }?.lemma == "child")
        #expect(session.phrases.map(\.text) == ["looked after"])
        #expect(!session.canAddToVocabulary)
    }

    // MARK: - «Упростить абзац»

    @MainActor
    @Test("Упростить абзац: модель видит абзац и конец предыдущего, ответ потоком и в кэш")
    func simplify() async throws {
        let root = Self.temporary("simplify")
        defer { try? FileManager.default.removeItem(at: root) }
        let model = FakeModel { request in
            #expect(request.kind == .simplify)
            #expect(request.prompt.contains("The rain had not stopped"))
            #expect(request.prompt.contains("BEFORE"))
            #expect(!request.prompt.contains("SPOILER"))
            return "It rained all week."
        }
        let cache = GlossFileCache<String>(fileURL: root.appendingPathComponent("s.json"), maxEntries: 10)
        let session = ParagraphSimplifySession(
            paragraph: "The rain had not stopped for a week.", before: "BEFORE", language: "en", level: .a2,
            model: model, modelUnavailable: nil, cache: cache
        )
        await session.start()
        #expect(session.phase == .done("It rained all week."))
        let again = ParagraphSimplifySession(
            paragraph: "The rain had not stopped for a week.", before: "", language: "en", level: .a2,
            model: model, modelUnavailable: nil, cache: cache
        )
        await again.start()
        #expect(again.phase == .done("It rained all week."))
        #expect(model.requests.count == 1)

        let none = ParagraphSimplifySession(paragraph: "Text.", before: "", language: "ru", level: .a2, model: nil, modelUnavailable: "нет модели")
        await none.start()
        #expect(none.phase == .unavailable("нет модели"))

        let long = String(repeating: "A short sentence here. ", count: 200)
        let cut = ParagraphSimplifySession.cut(long)
        #expect(cut.truncated)
        #expect(cut.text.utf16.count <= ParagraphSimplifySession.maxCharacters)
        #expect(cut.text.hasSuffix("."))
    }

    // MARK: - Контроллер

    static func book() throws -> Data {
        let paragraphs = (0..<20).map { _ in
            "<p>The rain had not stopped for a week. Nobody knew where the fishing boats had gone.</p>"
        }.joined()
        return Data("""
        <?xml version="1.0" encoding="utf-8"?>
        <FictionBook><description><title-info><book-title>Gloss</book-title><lang>en</lang></title-info></description>
        <body><section id="s0"><title><p>Chapter</p></title>\(paragraphs)</section>
        <section id="s1"><title><p>Two</p></title>\(paragraphs)</section></body></FictionBook>
        """.utf8)
    }

    /// Переводчик на подмену: предложения — по таблице, слова — «слово-перевод».
    static let sentences = [
        "The rain had not stopped for a week.": "Дождь не прекращался неделю.",
        "Nobody knew where the fishing boats had gone.": "Никто не знал, куда ушли рыбацкие лодки.",
    ]

    static let wordTable = [
        "rain": "дождь", "have": "иметь", "not": "не", "stop": "прекращаться", "for": "для", "week": "неделя",
        "nobody": "никто", "know": "знать", "where": "где", "fishing": "рыбацкий", "boat": "лодка", "go": "идти",
        "Chapter": "глава", "Two": "два",
    ]

    static let russianTargets = StubTagger(map: [
        "дождь": ("дождь", .noun), "не": ("не", .particle), "прекращался": ("прекращаться", .verb),
        "неделю": ("неделя", .noun), "никто": ("никто", .pronoun), "знал": ("знать", .verb), "куда": ("куда", .adverb),
        "ушли": ("уйти", .verb), "рыбацкие": ("рыбацкий", .adjective), "лодки": ("лодка", .noun),
        "прекращаться": ("прекращаться", .verb), "неделя": ("неделя", .noun), "знать": ("знать", .verb),
        "лодка": ("лодка", .noun), "идти": ("идти", .verb), "рыбацкий": ("рыбацкий", .adjective), "где": ("где", .adverb),
    ])

    /// Разметка обоих языков: английский — для книги, русский — для переводов.
    struct BothTagger: GlossTagger {
        func tag(_ text: String, ranges: [NSRange], language: String) -> [(lemma: String?, wordClass: GlossWordClass)] {
            (language == "ru" ? GlossTests.russianTargets : GlossTests.english).tag(text, ranges: ranges, language: language)
        }
    }

    @MainActor
    final class Recorder {
        var words: [[String]] = []
        var sentences: [[String]] = []
    }

    @MainActor
    static func controller(
        root: URL, defaults: UserDefaults, service: TypesetService, book: UUID = UUID(), recorder: Recorder,
        model: (any RecapLanguageModel)? = nil
    ) -> GlossController {
        let translate: InterlinearController.Translate = { texts, source, target in
            #expect(source == "en")
            #expect(target == "ru")
            if texts.contains(where: { sentences[$0] != nil }) {
                recorder.sentences.append(texts)
                return Dictionary(uniqueKeysWithValues: texts.map { ($0, sentences[$0] ?? wordTable[$0] ?? $0) })
            }
            recorder.words.append(texts)
            return Dictionary(uniqueKeysWithValues: texts.map { ($0, wordTable[$0] ?? $0) })
        }
        let controller = GlossController(
            bookID: book, sourceLanguage: "en", service: service, targetLanguage: "ru", translate: translate,
            wordCache: WordTranslationCache(root: root.appendingPathComponent("wordwise")), defaults: defaults,
            cacheRoot: root.appendingPathComponent("gloss"), tagger: BothTagger(),
            model: { _ in model }
        )
        controller.useTranslator(translate)
        return controller
    }

    @MainActor
    @Test("Контроллер: включение просит зазор, предложения — пакетами, глоссы из контекста, второй раз — с диска")
    func controllerEndToEnd() async throws {
        let root = Self.temporary("gloss")
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = UserDefaults(suiteName: "gloss-\(UUID().uuidString)")!
        let service = TypesetService(document: try FB2Document(data: Self.book()), settings: ReaderSettings(), columnSize: Self.column)
        let recorder = Recorder()
        let book = UUID()
        let controller = Self.controller(root: root, defaults: defaults, service: service, book: book, recorder: recorder)
        var layoutRequests = 0
        controller.onLayoutNeeded = { layoutRequests += 1 }
        await controller.prepare(spine: 0)
        #expect(!controller.isActive)

        await controller.update(GlossSettings(isEnabled: true, density: .everyWord))
        #expect(layoutRequests == 1)
        #expect(controller.isActive)
        for _ in 0..<500 where controller.status != .ready { try await Task.sleep(for: .milliseconds(10)) }
        #expect(controller.status == .ready)
        #expect((recorder.sentences.first?.count ?? 0) <= GlossController.firstBatch)
        let askedWords = recorder.words.flatMap { $0 }
        #expect(askedWords.count == Set(askedWords).count, "слово переводится один раз")

        let chapter = try await service.chapter(at: 0)
        let all = NSRange(location: 0, length: chapter.typeset.length)
        let hints = controller.hints(in: chapter.typeset, range: all, level: .b1, knowledge: .init())
        #expect(hints.allSatisfy { $0.isGloss })
        func gloss(_ word: String) -> String? { hints.first { $0.surface == word }?.text }
        #expect(gloss("week") == "неделю", "форма из перевода предложения")
        #expect(gloss("boats") == "лодки")
        #expect(gloss("knew") == "знал")
        #expect(gloss("fishing") == "рыбацкие")
        #expect(gloss("for") == nil, "служебное слово, которого нет в переводе, — без глоссы")
        let string = chapter.typeset.attributed.string as NSString
        for hint in hints {
            #expect(string.substring(with: hint.range).replacingOccurrences(of: "\u{00AD}", with: "") == hint.surface)
        }

        // Плотность меняет набор, но не вёрстку.
        await controller.update(GlossSettings(isEnabled: true, density: .unknownOnly))
        #expect(layoutRequests == 1)

        // Новый контроллер той же книги: всё с диска, переводчик не нужен.
        let again = Recorder()
        let second = Self.controller(root: root, defaults: defaults, service: service, book: book, recorder: again)
        #expect(second.settings.isEnabled, "включён — на книгу, помнится")
        await second.prepare(spine: 0)
        await second.ensure(0)
        #expect(again.sentences.isEmpty && again.words.isEmpty)
        #expect(!second.hints(in: chapter.typeset, range: all, level: .b1, knowledge: .init()).isEmpty)

        await controller.update(GlossSettings(isEnabled: false, density: .unknownOnly))
        #expect(layoutRequests == 2)
        #expect(controller.hints(in: chapter.typeset, range: all, level: .b1, knowledge: .init()).isEmpty)
    }

    @MainActor
    @Test("Контроллер: ненадёжные предложения уточняет модель, найденное в переводе не трогает")
    func controllerRefines() async throws {
        let root = Self.temporary("gloss-model")
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = UserDefaults(suiteName: "gloss-\(UUID().uuidString)")!
        let service = TypesetService(document: try FB2Document(data: Self.book()), settings: ReaderSettings(), columnSize: Self.column)
        let model = FakeModel { request in
            #expect(request.kind == .gloss)
            // Пронумерованные единицы — в ответ «n | М-n».
            let count = request.prompt.components(separatedBy: "\n").filter { $0.first?.isNumber == true }.count
            return (1...max(count, 1)).map { "\($0) | М-\($0)" }.joined(separator: "\n")
        }
        let controller = Self.controller(root: root, defaults: defaults, service: service, recorder: Recorder(), model: model)
        await controller.prepare(spine: 0)
        await controller.update(GlossSettings(isEnabled: true, density: .everyWord))
        for _ in 0..<500 where controller.refinedCount == 0 { try await Task.sleep(for: .milliseconds(10)) }
        // «Nobody knew where…»: «where» и «gone» в переводе не нашлись — предложение ненадёжно.
        #expect(controller.refinedCount >= 1)
        #expect(model.requests.contains { $0.prompt.contains("fishing boats") })
        #expect(model.requests.allSatisfy { !$0.prompt.contains("The rain had not stopped") }, "надёжные предложения модели не нужны")
        let chapter = try await service.chapter(at: 0)
        let hints = controller.hints(in: chapter.typeset, range: NSRange(location: 0, length: chapter.typeset.length),
                                     level: .b1, knowledge: .init())
        #expect(hints.first { $0.surface == "where" }?.text == "М-3", "словарную глоссу заменила модель")
        #expect(hints.first { $0.surface == "gone" }?.text == "М-7")
        #expect(hints.first { $0.surface == "knew" }?.text == "знал", "найденное в переводе модель не трогает")
        #expect(hints.first { $0.surface == "week" }?.text == "неделю")
    }

    @MainActor
    @Test("Подсказки Word Wise и подстрочник: один зазор на двоих, на странице — глоссы")
    func wordWiseHostsGloss() async throws {
        let root = Self.temporary("ww-gloss")
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = UserDefaults(suiteName: "gloss-\(UUID().uuidString)")!
        let service = TypesetService(document: try FB2Document(data: Self.book()), settings: ReaderSettings(), columnSize: Self.column)
        let wordWise = WordWiseController(
            bookID: UUID(), sourceLanguage: "en", service: service, broker: InterlinearBroker(), targetLanguage: "ru",
            cache: WordTranslationCache(root: root), defaults: defaults,
            translate: { texts, _, _ in Dictionary(uniqueKeysWithValues: texts.map { ($0, Self.sentences[$0] ?? Self.wordTable[$0] ?? $0) }) },
            frequency: { _ in WordFrequency(words: ["the"]) }
        )
        wordWise.gloss.useModel(nil)
        var layoutChanges = 0
        wordWise.onLayoutChanged = { layoutChanges += 1 }
        await wordWise.prepare(spine: 0)
        let plain = try await service.chapter(at: 0).pages.count
        await wordWise.gloss.update(GlossSettings(isEnabled: true, density: .everyWord))
        #expect(layoutChanges == 1)
        #expect(try await service.chapter(at: 0).pages.count > plain, "подстрочник занял зазор подсказок")
        wordWise.chapterShown(0)
        for _ in 0..<500 where wordWise.gloss.status != .ready { try await Task.sleep(for: .milliseconds(10)) }
        let chapter = try await service.chapter(at: 0)
        let hints = wordWise.hints(in: chapter.typeset, range: NSRange(location: 0, length: chapter.typeset.length))
        #expect(!hints.isEmpty && hints.allSatisfy { $0.isGloss })
        // Подсказки включили поверх — зазор тот же, вёрстка не меняется.
        await wordWise.update(WordWiseSettings(isEnabled: true, level: .b1, density: .normal))
        #expect(layoutChanges == 1)
        await wordWise.gloss.update(GlossSettings(isEnabled: false, density: .everyWord))
        #expect(layoutChanges == 1, "подсказки ещё включены — зазор остаётся")
        #expect(wordWise.hints(in: chapter.typeset, range: NSRange(location: 0, length: chapter.typeset.length)).allSatisfy { !$0.isGloss })
    }

    @Test("Настройки: включён — на книгу, плотность — общая; кэш файлом по ключу")
    func settingsAndCache() async {
        let defaults = UserDefaults(suiteName: "gloss-\(UUID().uuidString)")!
        let a = UUID()
        let b = UUID()
        #expect(GlossSettings.load(book: a, defaults: defaults) == GlossSettings(isEnabled: false, density: .everyWord))
        GlossSettings(isEnabled: true, density: .uncommon).save(book: a, defaults: defaults)
        #expect(GlossSettings.load(book: a, defaults: defaults) == GlossSettings(isEnabled: true, density: .uncommon))
        #expect(GlossSettings.load(book: b, defaults: defaults) == GlossSettings(isEnabled: false, density: .uncommon))

        let root = Self.temporary("gcache")
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = GlossFileCache<String>(fileURL: root.appendingPathComponent("c.json"), maxEntries: 2)
        await cache.store("1", for: "a")
        await cache.store("2", for: "b")
        await cache.store("3", for: "c")
        await cache.flush()
        let reread = GlossFileCache<String>(fileURL: root.appendingPathComponent("c.json"), maxEntries: 2)
        #expect(await reread.value("a") == nil, "старое вытеснено")
        #expect(await reread.value("c") == "3")

        let words = WordTranslationCache(root: root.appendingPathComponent("w"))
        words.save(["one": "один"], source: "en", target: "ru")
        words.merge(["two": "два"], source: "en", target: "ru")
        #expect(words.load(source: "en", target: "ru") == ["one": "один", "two": "два"])
    }

    @Test("Системная разметка и предложения: английский размечается, абзац — граница предложения")
    func systemTagger() {
        let text = "She had already given up.\nHe looked after the children"
        let tokens = GlossText.tokens(in: text, language: "en", tagger: SystemGlossTagger())
        #expect(tokens.first { $0.surface == "given" }?.lemma == "give")
        #expect(tokens.first { $0.surface == "the" }?.wordClass == .determiner)
        let sentences = GlossText.sentences(in: text, language: "en")
        #expect(sentences.count == 2)
        let around = GlossText.sentence(around: NSRange(location: 30, length: 3), in: text, language: "en")
        #expect(around.map { (text as NSString).substring(with: $0) } == "He looked after the children")
    }
}
