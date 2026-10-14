import Foundation
@testable import MBookSpeech
@testable import MBookTypeset
import Testing

private func entry(_ name: String, count: Int = 10) -> NameIndex.Entry {
    NameIndex.Entry(name: name, stem: BookSearch.stem(name), count: count, firstSpine: 0, firstOffset: 0)
}

private func texts(_ ranges: [NSRange], in text: String) -> [String] {
    ranges.map { (text as NSString).substring(with: $0) }
}

@Suite("Радиоспектакль: разметка реплик")
struct DialogueMarkupTests {
    @Test func dashLineWithRemarkInside() {
        let text = "— Пойдём, — сказал он, — пора."
        let script = DialogueMarkup.script(for: text)
        #expect(script.lines.count == 1)
        #expect(texts(script.lines[0].speech, in: text) == ["Пойдём,", "пора."])
        #expect(texts(script.lines[0].remarks, in: text).map { $0.trimmingCharacters(in: .whitespaces) }.contains { $0.contains("сказал он") })
    }

    @Test func dashInsideSpeechIsNotRemark() {
        let text = "— Я — человек простой, — ответил Пьер."
        let script = DialogueMarkup.script(for: text)
        #expect(texts(script.lines[0].speech, in: text) == ["Я — человек простой,"])
    }

    @Test func remarkThenSpeechAfterPeriod() {
        let text = "— Стой! — Он побежал за ней. — Подожди меня."
        let script = DialogueMarkup.script(for: text)
        #expect(texts(script.lines[0].speech, in: text) == ["Стой!", "Подожди меня."])
    }

    @Test func narrationParagraphsAreNotLines() {
        let text = "Был вечер.\n— Кто там? — спросила Наташа.\nНикто не ответил."
        let script = DialogueMarkup.script(for: text)
        #expect(script.paragraphs.count == 3)
        #expect(script.lines.count == 1)
        #expect(script.lines[0].paragraphIndex == 1)
        #expect(script.lines[0].precedingNarration != nil)
    }

    @Test func guillemetsWithRemark() {
        let text = "«Пойдём, — сказал он, — пора», и встал."
        let script = DialogueMarkup.script(for: text)
        #expect(texts(script.lines[0].speech, in: text) == ["Пойдём,", "пора"])
    }

    @Test func titleInGuillemetsIsNarration() {
        let text = "Он читал «Войну и мир» до утра."
        #expect(DialogueMarkup.script(for: text).lines.isEmpty)
    }

    @Test func quoteAfterColonIsSpeech() {
        let text = "Пьер сказал: «Пойдём»."
        let script = DialogueMarkup.script(for: text)
        #expect(texts(script.lines[0].speech, in: text) == ["Пойдём"])
    }

    @Test func englishQuotes() {
        let text = "“Come,” he said, “it’s time.”"
        let script = DialogueMarkup.script(for: text)
        #expect(texts(script.lines[0].speech, in: text) == ["Come,", "it’s time."])
        #expect(texts(script.lines[0].remarks, in: text).joined().contains("he said"))
    }

    @Test func britishSingleQuotesSkipApostrophes() {
        let text = "‘I don’t know,’ said Harry."
        let script = DialogueMarkup.script(for: text)
        #expect(texts(script.lines[0].speech, in: text) == ["I don’t know,"])
    }

    @Test func straightQuotes() {
        let text = "\"Hello,\" said Ann. \"Bye.\""
        let script = DialogueMarkup.script(for: text)
        #expect(texts(script.lines[0].speech, in: text) == ["Hello,", "Bye."])
    }

    @Test func keyIgnoresSoftHyphensAndPositions() {
        let plain = "Вечер.\n— Пойдём, — сказал он."
        let typeset = "Ве\u{00AD}чер.\n— Пой\u{00AD}дём, — ска\u{00AD}зал он."
        #expect(DialogueMarkup.script(for: plain).lines[0].key == DialogueMarkup.script(for: typeset).lines[0].key)
        // Тот же текст после другого абзаца — другой ключ.
        let other = "Утро.\n— Пойдём, — сказал он."
        #expect(DialogueMarkup.script(for: plain).lines[0].key != DialogueMarkup.script(for: other).lines[0].key)
    }

    @Test func lineIndexLookup() {
        let text = "А.\n— Да, — сказал он.\nБ.\n— Нет.\n"
        let script = DialogueMarkup.script(for: text)
        let second = script.lines[1].paragraph.location
        #expect(script.lineIndex(containing: second + 1) == 1)
        #expect(script.lineIndex(containing: 0) == nil)
    }
}

@Suite("Радиоспектакль: кто говорит")
struct SpeakerAttributionTests {
    let names = NameMatcher([entry("Наташа"), entry("Пьер"), entry("Соня"), entry("Harry"), entry("Hermione")])

    @Test func verbAndNameAfter() {
        let text = "— Кто там? — спросила Наташа."
        let result = SpeakerAttribution.attribute(DialogueMarkup.script(for: text), in: text, names: names)
        #expect(result[0].speaker == BookSearch.stem("Наташа").lowercased())
        #expect(result[0].gender == .female)
        #expect(result[0].source == .remark)
    }

    @Test func subjectBeforeVerbWinsOverObject() {
        let text = "— Иди сюда, — Наташа позвала Пьера."
        let result = SpeakerAttribution.attribute(DialogueMarkup.script(for: text), in: text, names: names)
        #expect(result[0].name == "Наташа")
    }

    @Test func pronounGivesGenderOnly() {
        let text = "— Пора, — сказала она Пьеру."
        let result = SpeakerAttribution.attribute(DialogueMarkup.script(for: text), in: text, names: names)
        #expect(result[0].speaker == nil)
        #expect(result[0].gender == .female)
    }

    @Test func englishSaid() {
        let text = "“Hello,” said Harry."
        let result = SpeakerAttribution.attribute(DialogueMarkup.script(for: text), in: text, names: names)
        #expect(result[0].name == "Harry")
        #expect(result[0].gender == nil)
    }

    @Test func colonBeforeLine() {
        let text = "Пьер подумал и сказал:\n— Нет."
        let result = SpeakerAttribution.attribute(DialogueMarkup.script(for: text), in: text, names: names)
        #expect(result[0].name == "Пьер")
        #expect(result[0].source == .colon)
    }

    @Test func actionBeatWithName() {
        let text = "— Нет. — Пьер встал из-за стола."
        let result = SpeakerAttribution.attribute(DialogueMarkup.script(for: text), in: text, names: names)
        #expect(result[0].name == "Пьер")
    }

    @Test func alternationFillsExchange() {
        let text = """
        — Ты пойдёшь? — спросила Наташа.
        — Нет, — ответил Пьер.
        — Почему?
        — Устал.
        — Жаль.
        """
        let result = SpeakerAttribution.attribute(DialogueMarkup.script(for: text), in: text, names: names)
        let natasha = BookSearch.stem("Наташа").lowercased()
        let pierre = BookSearch.stem("Пьер").lowercased()
        #expect(result.map(\.speaker) == [natasha, pierre, natasha, pierre, natasha])
        #expect(result[2].source == .alternation)
    }

    @Test func alternationStopsAtNarration() {
        let text = """
        — Ты пойдёшь? — спросила Наташа.
        — Нет, — ответил Пьер.
        Они помолчали.
        — Почему?
        """
        let result = SpeakerAttribution.attribute(DialogueMarkup.script(for: text), in: text, names: names)
        #expect(result[2].speaker == nil)
    }

    @Test func alternationRespectsGender() {
        let text = """
        — Ты пойдёшь? — спросила Наташа.
        — Нет, — ответил Пьер.
        — Почему? — спросил он.
        """
        let result = SpeakerAttribution.attribute(DialogueMarkup.script(for: text), in: text, names: names)
        // Через одну — Наташа, но реплика мужская: не она.
        #expect(result[2].speaker == nil)
        #expect(result[2].gender == .male)
    }

    @Test func modelFillsTheRestAndAlternationFollows() {
        let text = """
        Вошли двое.
        — Здравствуй.
        — Здравствуй, — ответила Соня.
        — Как ты?
        """
        let script = DialogueMarkup.script(for: text)
        let model = [script.lines[0].key: ModelLineAnswer(name: "Пьер", gender: .male)]
        let result = SpeakerAttribution.attribute(script, in: text, names: names, model: model)
        #expect(result[0].name == "Пьер")
        #expect(result[0].source == .model)
        #expect(result[2].name == "Пьер")
        #expect(result[2].source == .alternation)
    }

    @Test func modelNameNotInIndex() {
        let text = "— Кыш!"
        let script = DialogueMarkup.script(for: text)
        let result = SpeakerAttribution.attribute(script, in: text, names: names,
                                                  model: [script.lines[0].key: ModelLineAnswer(name: "Старуха", gender: .female)])
        #expect(result[0].speaker?.hasPrefix("~") == true)
        #expect(result[0].gender == .female)
    }

    @Test func russianVerbEndings() {
        #expect(SpeakerAttribution.russianVerb("сказала") == (true, .female))
        #expect(SpeakerAttribution.russianVerb("усмехнулся") == (true, .male))
        #expect(SpeakerAttribution.russianVerb("произнёс") == (true, .male))
        #expect(SpeakerAttribution.russianVerb("стол").isVerb == false)
        #expect(SpeakerAttribution.russianVerb("ли").isVerb == false)
    }
}

@Suite("Радиоспектакль: пол и голоса")
struct RoleCastingTests {
    @Test func votesNeedMargin() {
        var votes = GenderVotes()
        votes.add(.female, weight: 1)
        #expect(votes.resolved == .female)
        votes.add(.male, weight: 1)
        #expect(votes.resolved == nil)
    }

    @Test func titlesAndNameForms() {
        let names = NameMatcher([entry("Darcy"), entry("Bennet")])
        let votes = CharacterGenders.titleVotes(in: "Mr. Darcy bowed to Miss Bennet. Mr. Darcy left.", names: names)
        #expect(votes[BookSearch.stem("Darcy").lowercased()]?.resolved == .male)
        #expect(votes[BookSearch.stem("Bennet").lowercased()]?.resolved == nil) // 0,3 — меньше полуголоса
        #expect(CharacterGenders.nameFormVote("Наташа", language: "ru") == .female)
        #expect(CharacterGenders.nameFormVote("Болконский", language: "ru") == .male)
        #expect(CharacterGenders.nameFormVote("Илья", language: "ru") == nil)
        #expect(CharacterGenders.nameFormVote("Наташа", language: "en") == nil)
        #expect(CharacterGenders.relationVote(label: "старшая сестра") == .female)
        #expect(CharacterGenders.relationVote(label: "husband") == .male)
    }

    let voices = [
        RoleVoice(id: "f1", name: "Milena", language: "ru-RU", gender: .female, quality: .enhanced),
        RoleVoice(id: "f2", name: "Katya", language: "ru-RU", gender: .female),
        RoleVoice(id: "m1", name: "Yuri", language: "ru-RU", gender: .male),
    ]

    @Test func assignsByGenderAvoidingNarrator() {
        var cast = RoleCast()
        cast.note([LineAttribution(speaker: "наташ", name: "Наташа", gender: .female, source: .remark),
                   LineAttribution(speaker: "пьер", name: "Пьер", gender: .male, source: .remark)],
                  votes: ["наташ": GenderVotes(female: 1), "пьер": GenderVotes(male: 1)])
        RoleCasting.assign(&cast, voices: voices, narratorVoiceID: "f1")
        #expect(cast.members["наташ"]?.voiceID == "f2")
        #expect(cast.members["пьер"]?.voiceID == "m1")
    }

    @Test func reuseGetsPitchVariationAndStaysStable() {
        var cast = RoleCast()
        let men = ["a", "b", "c"].map { LineAttribution(speaker: $0, name: $0, gender: .male, source: .remark) }
        cast.note(men, votes: Dictionary(uniqueKeysWithValues: ["a", "b", "c"].map { ($0, GenderVotes(male: 1)) }))
        RoleCasting.assign(&cast, voices: voices, narratorVoiceID: nil)
        #expect(cast.members["a"]?.voiceID == "m1")
        #expect(cast.members["b"]?.voiceID == "m1")
        #expect(cast.members["a"]?.pitch != cast.members["b"]?.pitch)
        let before = cast
        // Новый персонаж не сдвигает старых.
        cast.note([LineAttribution(speaker: "d", name: "d", gender: .female, source: .remark)], votes: ["d": GenderVotes(female: 1)])
        RoleCasting.assign(&cast, voices: voices, narratorVoiceID: nil)
        for id in ["a", "b", "c"] { #expect(cast.members[id] == before.members[id]) }
    }

    @Test func manualVoiceAndMerge() {
        var cast = RoleCast()
        cast.note([LineAttribution(speaker: "наташ", name: "Наташа", gender: .female, source: .remark),
                   LineAttribution(speaker: "натали", name: "Натали", gender: .female, source: .remark)], votes: [:])
        RoleCasting.assign(&cast, voices: voices, narratorVoiceID: nil)
        cast.setVoice("m1", for: "наташ")
        RoleCasting.assign(&cast, voices: voices, narratorVoiceID: nil)
        #expect(cast.members["наташ"]?.voiceID == "m1")
        cast.merge("натали", into: "наташ")
        #expect(cast.member(for: LineAttribution(speaker: "натали"))?.id == "наташ")
        #expect(cast.visibleMembers.map(\.id).contains("натали") == false)
        cast.unmerge("натали")
        #expect(cast.member(for: LineAttribution(speaker: "натали"))?.id == "натали")
    }

    @Test func genderLearnedLaterReassignsAutomaticVoice() {
        var cast = RoleCast()
        cast.note([LineAttribution(speaker: "x", name: "X")], votes: [:])
        RoleCasting.assign(&cast, voices: voices, narratorVoiceID: nil)
        #expect(cast.members["x"]?.voiceID == "f1") // лучший из всех
        cast.note([], votes: ["x": GenderVotes(male: 2)])
        RoleCasting.assign(&cast, voices: voices, narratorVoiceID: nil)
        #expect(cast.members["x"]?.voiceID == "m1")
    }

    @Test func unknownSpeakersByGender() {
        var cast = RoleCast()
        cast.note([LineAttribution(gender: .female, source: .remark), LineAttribution()], votes: [:])
        #expect(cast.member(for: LineAttribution(gender: .female))?.id == RoleCast.unknownFemale)
        #expect(cast.member(for: LineAttribution())?.id == RoleCast.unknown)
        #expect(cast.visibleMembers.last?.isUnknown == true)
    }
}

@Suite("Радиоспектакль: куски для голоса")
struct RolePlannerTests {
    @Test func sentenceSplitAtSpeechBoundaries() {
        let text = "Был вечер.\n— Пойдём, — сказал он, — пора."
        let script = DialogueMarkup.script(for: text)
        let pieces = RolePlanner.pieces(RolePlanner.sentences(in: text), in: text, script: script)
        #expect(pieces.map(\.sentence.text) == ["Был вечер.", "Пойдём,", "сказал он,", "пора."])
        #expect(pieces.map(\.line) == [nil, 0, nil, 0])
        // Диапазоны — в исходной строке: по ним подсветка.
        for piece in pieces {
            #expect((text as NSString).substring(with: piece.sentence.range).contains(piece.sentence.text))
        }
    }
}
