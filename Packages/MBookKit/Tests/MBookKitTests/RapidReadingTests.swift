import Foundation
import MBookDomain
import Testing
@testable import MBookLibrary
@testable import MBookReader
@testable import MBookTypeset

@Suite("Быстрое чтение по слову")
struct RapidReadingTests {
    private func plan(_ text: String, language: String = "ru", start: Int = 0) -> RapidPlan {
        RapidTokenizer.plan(spineIndex: 0, paragraphs: [.hyphenated(text, start: start)], language: language)
    }

    private func words(_ text: String, language: String = "ru") -> [String] {
        plan(text, language: language).frames.map(\.text)
    }

    // MARK: - Слова

    @Test("Русский: пунктуация прилипает к слову, тире — отдельно, «кто-то» — одно слово")
    func russianTokens() {
        #expect(words("«Привет, — сказал он, — кто-то пришёл?» Это т. е. ясно.")
            == ["«Привет,", "—", "сказал", "он,", "—", "кто-то", "пришёл?»", "Это", "т.", "е.", "ясно."])
        // Реплика с тире в начале абзаца и тире без пробелов.
        #expect(words("— Да.") == ["—", "Да."])
        #expect(words("слово—слово") == ["слово", "—", "слово"])
        // Дефис, отбитый пробелами, — тоже тире; «по-моему» и «2-й» — слова.
        #expect(words("по-моему - 2-й раз") == ["по-моему", "-", "2-й", "раз"])
        // Многоточие и скобки.
        #expect(words("Ну...да (вот так)…") == ["Ну...да", "(вот", "так)…"])
    }

    @Test("Английский: сокращения, апострофы, составные слова")
    func englishTokens() {
        #expect(words("Don't stop—it's state-of-the-art, e.g. U.S.A. in the 1990s!", language: "en")
            == ["Don't", "stop", "—", "it's", "state-of-", "the-art,", "e.g.", "U.S.A.", "in", "the", "1990s!"],
                "длинное составное слово режется по своим дефисам")
    }

    @Test("Числа: разряды через пробел — одно число, и оно держится дольше")
    func numbers() {
        let frames = plan("Всего 1 000 000 рублей и 3,14 процента.").frames
        #expect(frames.map(\.text) == ["Всего", "1 000 000", "рублей", "и", "3,14", "процента."])
        #expect(frames[1].pauses.contains(.number))
        #expect(frames[4].pauses.contains(.number))
        #expect(!frames[2].pauses.contains(.number))
    }

    @Test("Маркер списка — не слово; одна пунктуация без слов — не кадр")
    func bulletsAndOrnaments() {
        #expect(words("• Пункт первый") == ["Пункт", "первый"])
        #expect(plan("* * *").frames.isEmpty)
    }

    @Test("Языки без пробелов делятся на слова, а не склеиваются в строку")
    func ideographic() {
        let frames = words("日本語の文章です。", language: "ja")
        #expect(frames.count >= 3)
        #expect(frames.last?.hasSuffix("。") == true)
    }

    // MARK: - Опорная буква

    @Test("Опорная буква — около 35 % слова, кавычка перед словом не считается")
    func focus() {
        #expect(RapidTokenizer.focusIndex(in: "я", leading: 0, letters: 1) == 0)
        #expect(RapidTokenizer.focusIndex(in: "он", leading: 0, letters: 2) == 0)
        #expect(RapidTokenizer.focusIndex(in: "слово", leading: 0, letters: 5) == 1)
        #expect(RapidTokenizer.focusIndex(in: "читатель", leading: 0, letters: 8) == 2)
        #expect(RapidTokenizer.focusIndex(in: "библиотека", leading: 0, letters: 10) == 3)
        // «Привет, — опорная буква та же, что у «Привет», просто сдвинута на кавычку.
        let quoted = plan("«Привет, мир").frames[0]
        #expect(quoted.text == "«Привет,")
        #expect(quoted.focus == 3)
        #expect(quoted.parts.before == "«Пр")
        #expect(quoted.parts.focus == "и")
        #expect(quoted.parts.after == "вет,")
        // Тире — само себе опорная буква.
        #expect(plan("— Да").frames[0].focus == 0)
    }

    // MARK: - Паузы и фразы

    @Test("Паузы: запятая, конец предложения, конец абзаца; «т. е.» предложение не кончает")
    func pauses() {
        let frames = plan("Он шёл, т. е. бежал. Потом стоял").frames
        #expect(frames.map(\.text) == ["Он", "шёл,", "т.", "е.", "бежал.", "Потом", "стоял"])
        #expect(frames[1].pauses.contains(.clause))
        #expect(!frames[2].pauses.contains(.sentence))
        #expect(!frames[3].pauses.contains(.sentence))
        #expect(frames[4].pauses.contains(.sentence))
        #expect(frames[6].pauses.contains(.paragraph))
        // Фразы — с первого слова и после конца предложения.
        #expect(frames.map(\.startsPhrase) == [true, false, false, false, false, true, false])
    }

    @Test("Время кадра: обычное слово — такт, дальше запятая, предложение, абзац")
    func timing() {
        let frames = plan("Слово, ещё слово. Конец").frames
        let wpm = 300
        let beat = RapidTiming.beat(wpm)
        #expect(beat == 0.2)
        #expect(frames.map(\.text) == ["Слово,", "ещё", "слово.", "Конец"])
        let plain = RapidTiming.seconds(for: frames[1], wordsPerMinute: wpm)
        let clause = RapidTiming.seconds(for: frames[0], wordsPerMinute: wpm)
        let sentence = RapidTiming.seconds(for: frames[2], wordsPerMinute: wpm)
        let paragraph = RapidTiming.seconds(for: frames[3], wordsPerMinute: wpm)
        #expect(abs(plain - beat) < 0.0001)
        #expect(plain < clause && clause < sentence && sentence < paragraph)
        // Длинное слово дольше короткого, но не бесконечно.
        let long = RapidFrame(kind: .word, text: "достопримечательность", focus: 7, pauses: .long, letters: 21,
                              plainOffset: 0, plainLength: 21)
        let longSeconds = RapidTiming.seconds(for: long, wordsPerMinute: wpm)
        #expect(longSeconds > beat)
        #expect(longSeconds <= beat * 1.5 + 0.0001)
        // Плашка — коротко и не быстрее, чем можно разглядеть; заголовок — в пределах.
        let skipped = RapidFrame(kind: .skipped(.image), text: "", focus: nil, plainOffset: 0, plainLength: 1)
        #expect(RapidTiming.seconds(for: skipped, wordsPerMinute: 1000) == RapidTiming.skippedSeconds)
        let heading = RapidFrame(kind: .heading, text: "Глава первая", focus: nil, plainOffset: 0, plainLength: 12)
        #expect(RapidTiming.seconds(for: heading, wordsPerMinute: 1000) >= 1)
        #expect(RapidTiming.seconds(for: heading, wordsPerMinute: 100) <= 4)
        // Темп вне пределов прижимается к ним.
        #expect(RapidTiming.beat(5000) == RapidTiming.beat(1000))
        #expect(RapidTiming.beat(10) == RapidTiming.beat(100))
        // Разгон после паузы.
        #expect(RapidTiming.warmup(0) > RapidTiming.warmup(1))
        #expect(RapidTiming.warmup(5) == 1)
    }

    @Test("Темп из статистики: знаки в секунду — в слова в минуту по длине слова книги")
    func paceFromStats() {
        // 15 знаков в секунду, 7,5 знака на слово с пробелом — 120 слов в минуту.
        #expect(RapidTiming.wordsPerMinute(charactersPerSecond: 15, charactersPerWord: 7.5) == 120)
        #expect(RapidTiming.wordsPerMinute(charactersPerSecond: 23.4, charactersPerWord: 6) == 230)
        #expect(RapidTiming.wordsPerMinute(charactersPerSecond: 500, charactersPerWord: 6) == 1000)
        #expect(RapidTiming.wordsPerMinute(charactersPerSecond: nil, charactersPerWord: 6) == nil)
        #expect(RapidTiming.wordsPerMinute(charactersPerSecond: 15, charactersPerWord: nil) == nil)
        #expect(RapidTiming.wordsPerMinute(charactersPerSecond: 0, charactersPerWord: 6) == nil)
        let made = plan("Раз два три четыре пять")
        // 23 знака + перевод строки на 5 слов.
        #expect(made.charactersPerWord == 24.0 / 5)
    }

    // MARK: - Длинные слова

    @Test("Длинное слово дробится по мягким переносам книги, и переносы в тексте не видны")
    func softHyphenChunks() {
        let made = plan("пре\u{00AD}вы\u{00AD}со\u{00AD}ко\u{00AD}пре\u{00AD}вос\u{00AD}хо\u{00AD}ди\u{00AD}тель\u{00AD}ство, да")
        let texts = made.frames.map(\.text)
        #expect(texts.allSatisfy { !$0.contains("\u{00AD}") })
        #expect(texts.count >= 3)
        #expect(texts.last == "да")
        let pieces = texts.dropLast()
        #expect(pieces.dropLast().allSatisfy { $0.hasSuffix("-") })
        #expect(pieces.last?.hasSuffix("ство,") == true)
        #expect(pieces.map { $0.replacingOccurrences(of: "-", with: "") }.joined() == "превысокопревосходительство,")
        #expect(pieces.allSatisfy { $0.filter(\.isLetter).count <= RapidTokenizer.chunkLetters })
        // Не последний кусок — с паузой куска, последний несёт запятую.
        #expect(made.frames[0].pauses.contains(.chunk))
        #expect(made.frames[pieces.count - 1].pauses.contains(.clause))
        // Смещения кусков идут подряд, без мягких переносов: начало и конец — слова.
        #expect(made.frames[0].plainOffset == 0)
        let last = made.frames[pieces.count - 1]
        #expect(last.plainOffset + last.plainLength == 28)
        for (left, right) in zip(made.frames, made.frames.dropFirst()).prefix(pieces.count - 1) {
            #expect(left.plainOffset + left.plainLength == right.plainOffset)
        }
    }

    @Test("Переносов в тексте нет — слова дробятся по слогам системного словаря")
    func syllableChunks() {
        let texts = words("Достопримечательность")
        #expect(texts.count >= 2)
        #expect(texts.map { $0.replacingOccurrences(of: "-", with: "") }.joined() == "Достопримечательность")
        // Короткое слово не дробится, число — тоже.
        #expect(words("читатель") == ["читатель"])
        #expect(words("12345678901234") == ["12345678901234"])
    }

    @Test("Составное слово режется по своему дефису")
    func hyphenatedCompound() {
        let texts = words("северо-северо-восточный")
        #expect(texts.count >= 2)
        #expect(texts.first == "северо-")
        #expect(texts.joined() == "северо-северо-восточный")
    }

    // MARK: - Позиция

    @Test("Кадр от места: тот, что содержит смещение, или следующий; фразы вперёд и назад")
    func navigation() {
        let made = plan("Первое предложение тут. Второе идёт. Третье в конце.", start: 100)
        let frames = made.frames
        #expect(frames[0].plainOffset == 100)
        #expect(made.frameIndex(atPlainOffset: 0) == 0)
        #expect(made.frameIndex(atPlainOffset: 100) == 0)
        // Внутри слова «предложение» — оно же.
        #expect(made.frameIndex(atPlainOffset: 110) == 1)
        // На пробеле — следующее слово.
        #expect(made.frameIndex(atPlainOffset: 106) == 1)
        #expect(made.frameIndex(atPlainOffset: 10_000) == frames.count - 1)

        #expect(frames.map(\.text) == ["Первое", "предложение", "тут.", "Второе", "идёт.", "Третье", "в", "конце."])
        #expect(made.nextPhrase(from: 0) == 3)
        #expect(made.nextPhrase(from: 3) == 5)
        #expect(made.nextPhrase(from: 6) == nil)
        // Назад из середины фразы — к её началу, с её начала — к предыдущей.
        #expect(made.previousPhrase(from: 7) == 5)
        #expect(made.previousPhrase(from: 5) == 3)
        #expect(made.previousPhrase(from: 6) == 3)
        #expect(made.previousPhrase(from: 1) == nil)
        // Контекст — абзац и место слова в нём.
        let context = made.context(of: 3)
        #expect(context.map { ($0.text as NSString).substring(with: $0.range) } == "Второе")
        #expect(made.progress(at: 0) == 0)
        #expect(made.progress(at: frames.count - 1) == 1)
    }

    // MARK: - Из сверстанной главы

    private func chapter(_ children: [DocumentNode], hyphenation: Bool = true) -> TypesetChapter {
        var settings = ReaderSettings()
        settings.hyphenation = hyphenation
        return AttributedBuilder(settings: settings).build(.init(
            node: .block(.section(id: nil), attrs: NodeAttributes(), children: children),
            spineIndex: 3, columnWidth: 220, columnHeight: 500,
            imageSizes: ["рис": CGSize(width: 100, height: 80)], bookLanguage: "ru"
        ))
    }

    @Test("Глава: заголовок кадром, сноска, картинка, таблица и формула — плашками")
    func fromChapter() {
        let typeset = chapter([
            .block(.heading(level: 1), attrs: NodeAttributes(), children: [.text("Глава первая")]),
            .block(.paragraph, attrs: NodeAttributes(), children: [
                .text("Прошло уже больше месяца"),
                .inline(.footnote(id: "n1"), children: [.text("1")]),
                .text(", как он вернулся из далёкого путешествия."),
            ]),
            .image(ResourceRef("рис"), alt: "Карта", intrinsicSize: nil),
            .block(.table, attrs: NodeAttributes(), children: [
                .block(.tableRow, attrs: NodeAttributes(), children: [
                    .block(.tableCell(header: false), attrs: NodeAttributes(), children: [.text("Один")]),
                    .block(.tableCell(header: false), attrs: NodeAttributes(), children: [.text("Два")]),
                ]),
                .block(.tableRow, attrs: NodeAttributes(), children: [
                    .block(.tableCell(header: false), attrs: NodeAttributes(), children: [.text("Три")]),
                    .block(.tableCell(header: false), attrs: NodeAttributes(), children: [.text("Четыре")]),
                ]),
            ]),
            .block(.paragraph, attrs: NodeAttributes(), children: [
                .text("Где "),
                .math(MathFormula(root: MathNode(name: "mi", text: "q"), display: false)),
                .text(" растёт."),
            ]),
        ])
        #expect((typeset.attributed.string as NSString).contains("\u{00AD}"), "в главе должны быть мягкие переносы")
        let made = RapidTokenizer.plan(spineIndex: 3, paragraphs: RapidSource.paragraphs(of: typeset), language: "ru")
        let kinds = made.frames.map(\.kind)
        #expect(made.spineIndex == 3)
        #expect(kinds.first == .heading)
        #expect(made.frames.first?.text == "Глава первая")
        #expect(made.frames[1].startsPhrase)
        #expect(kinds.filter { $0 == .skipped(.footnote) }.count == 1)
        #expect(kinds.filter { $0 == .skipped(.image) }.count == 1)
        #expect(kinds.filter { $0 == .skipped(.table) }.count == 1, "таблица — одной плашкой, а не по строке")
        #expect(kinds.filter { $0 == .skipped(.formula) }.count == 1)

        let texts = made.frames.filter { $0.kind == .word }.map(\.text)
        #expect(texts.allSatisfy { !$0.contains("\u{00AD}") })
        #expect(texts.contains("месяца,"), "запятая после сноски прилипает к слову")
        #expect(!texts.contains { $0.contains("Один") || $0 == "q" })
        #expect(texts.contains("Где") && texts.contains("растёт."))
        // Сноска — сразу за словом, перед которым стояла.
        let footnote = made.frames.firstIndex { $0.kind == .skipped(.footnote) }!
        #expect(made.frames[footnote - 1].text == "месяца,")

        // Смещения кадров — смещения читателя: текст главы в этом месте — то же слово.
        let plain = typeset.plainString as NSString
        for frame in made.frames where frame.kind == .word && !frame.pauses.contains(.chunk) {
            let range = NSRange(location: frame.plainOffset, length: frame.plainLength)
            let original = plain.substring(with: range)
            let shown = frame.text.replacingOccurrences(of: "-", with: "")
            #expect(original.hasPrefix(shown.prefix(3)), "\(original) ≠ \(frame.text)")
        }
        // Слово «месяца» — ровно там, где оно в главе.
        let month = made.frames.first { $0.text == "месяца," }!
        #expect(plain.substring(with: NSRange(location: month.plainOffset, length: 6)) == "месяца")
        // Начало и место по смещению сходятся.
        #expect(made.frameIndex(atPlainOffset: month.plainOffset) == made.frames.firstIndex(of: month))
    }

    @Test("Вставленный перевод в кадры не попадает")
    func skipsTranslation() {
        var settings = ReaderSettings()
        settings.hyphenation = false
        let builder = AttributedBuilder(settings: settings)
        func input(_ insert: InterlinearInsert?) -> AttributedBuilder.Input {
            .init(node: .block(.section(id: nil), attrs: NodeAttributes(), children: [
                .block(.paragraph, attrs: NodeAttributes(), children: [.text("Доброе утро.")]),
            ]), spineIndex: 0, columnWidth: 300, columnHeight: 500, bookLanguage: "ru", interlinear: insert)
        }
        let units = builder.translationUnits(input(nil), granularity: .paragraph)
        let insert = InterlinearInsert(
            layout: InterlinearLayout(targetLanguage: "en", granularity: .paragraph),
            translations: Dictionary(uniqueKeysWithValues: units.map { ($0, "Good morning.") })
        )
        let typeset = builder.build(input(insert))
        #expect(!typeset.translationRanges.isEmpty, "перевод должен был вставиться")
        let made = RapidTokenizer.plan(spineIndex: 0, paragraphs: RapidSource.paragraphs(of: typeset), language: "ru")
        #expect(made.frames.map(\.text) == ["Доброе", "утро."])
    }

    // MARK: - Статистика

    @Test("Время быстрого чтения — активное, с пометкой, но не в участки карты и не в темп")
    func statistics() {
        let book = UUID()
        let start = Date(timeIntervalSince1970: 1_790_000_000)
        var tracker = ReadingTracker(bookID: book, progression: 0.30, now: start)
        tracker.pageTurned(forward: true, characters: 1200, progression: 0.31, at: start + 60)
        tracker.rapidReading(true, at: start + 90)
        tracker.activity(at: start + 150)
        tracker.activity(at: start + 210)
        tracker.rapidReading(false, at: start + 240)
        tracker.resume(at: start + 240)
        tracker.moved(to: 0.36, at: start + 240)
        tracker.activity(at: start + 270)
        let session = tracker.session
        #expect(session.activeSeconds == 270)
        #expect(session.rapidSeconds == 150)
        #expect(session.pagedSeconds == 120)
        // Участкам — только обычное чтение: 60 + 30 на 30 %, 30 на 36 %.
        let spanSeconds = session.spans?.reduce(0) { $0 + $1.seconds } ?? 0
        #expect(spanSeconds == 120)
        #expect(session.spans?.first { $0.bin == 36 }?.seconds == 30)

        // Пауза в режиме — время не идёт, после неё снова идёт с пометкой.
        var paused = ReadingTracker(bookID: book, progression: 0.5, now: start)
        paused.rapidReading(true, at: start)
        paused.pause(at: start + 20)
        paused.resume(at: start + 500)
        paused.activity(at: start + 510)
        #expect(paused.session.activeSeconds == 30)
        #expect(paused.session.rapidSeconds == 30)

        // Темп — по времени листания: быстрое чтение его не разбавляет.
        let paged = ReadingSession(bookID: book, startedAt: start, activeSeconds: 600, pagesForward: 10,
                                   charactersRead: 9000, rapidSeconds: 300)
        #expect(ReadingStats.charactersPerSecond([paged]) == 30)
    }

    @Test("Тепловая карта не раскладывает время быстрого чтения по книге")
    func heatmapIgnoresRapid() {
        let book = UUID()
        let start = Date(timeIntervalSince1970: 1_790_000_000)
        var tracker = ReadingTracker(bookID: book, progression: 0.2, now: start)
        tracker.rapidReading(true, at: start)
        tracker.activity(at: start + 200)
        tracker.rapidReading(false, at: start + 200)
        tracker.moved(to: 0.6, at: start + 200)
        let session = tracker.session
        #expect(session.spans == [])
        #expect(session.activeSeconds == 200)
        let map = BookHeatmap.build(sessions: [session], outline: nil)
        #expect(map.cells.reduce(0) { $0 + $1.seconds } == 0)
    }

    @Test("Старый файл статистики без пометки читается, новая сессия без режима её не пишет")
    func compatibility() throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let plain = ReadingSession(bookID: UUID(), startedAt: Date(timeIntervalSince1970: 0), activeSeconds: 30)
        let json = String(decoding: try encoder.encode(plain), as: UTF8.self)
        #expect(!json.contains("rapidSeconds"))
        let decoded = try decoder.decode(ReadingSession.self, from: Data(json.utf8))
        #expect(decoded.rapidSeconds == nil)
        let marked = ReadingSession(bookID: UUID(), startedAt: Date(timeIntervalSince1970: 0), activeSeconds: 30, rapidSeconds: 12)
        let back = try decoder.decode(ReadingSession.self, from: encoder.encode(marked))
        #expect(back.rapidSeconds == 12)
    }
}
