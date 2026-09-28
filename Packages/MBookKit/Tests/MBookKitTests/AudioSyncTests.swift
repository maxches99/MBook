@preconcurrency import AVFoundation
import Foundation
@testable import MBookAudio
import MBookLibrary
import MBookReader
import MBookSpeech
import MBookTypeset
import Testing

/// Выравнивание текста с «распознанной» речью (ADR-049). Речь синтетическая:
/// слова текста с ошибками распознавателя — другие окончания, пропуски, вставки,
/// вступление чтеца, — и время каждому слову.
@Suite("Текст и аудиокнига")
struct AudioSyncTests {
    static let russian = Locale(identifier: "ru_RU")

    /// Повторяемый генератор: тест не должен зависеть от случая.
    struct Random {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        mutating func below(_ bound: Int) -> Int { Int(next() % UInt64(bound)) }
        mutating func chance(_ p: Double) -> Bool { Double(next() % 10_000) / 10_000 < p }
    }

    /// Слова текста главы по порядку — такими их «слышит» распознаватель.
    static func spokenWords(_ text: String) -> [String] {
        text.components(separatedBy: CharacterSet.alphanumerics.inverted.subtracting(CharacterSet(charactersIn: "-")))
            .filter { !$0.isEmpty && $0 != "-" }
    }

    /// Распознавание с ошибками: окончание заменено, слово пропало, лишнее слово.
    static func recognize(
        _ words: [String], from start: Double, random: inout Random,
        inflect: Double = 0.1, drop: Double = 0.04, insert: Double = 0.04
    ) -> (words: [RecognizedWord], times: [Double]) {
        var result: [RecognizedWord] = []
        var times: [Double] = []
        var clock = start
        for word in words {
            times.append(clock)
            if random.chance(insert) {
                result.append(RecognizedWord(text: "ну", start: clock, end: clock + 0.2))
                clock += 0.25
                times[times.count - 1] = clock
            }
            if random.chance(drop) {
                clock += 0.4
                continue
            }
            var heard = word
            if random.chance(inflect), word.count > 5 { heard = String(word.dropLast(2)) + "ую" }
            result.append(RecognizedWord(text: heard, start: clock, end: clock + 0.35))
            clock += 0.4
        }
        return (result, times)
    }

    @Test func normalization() {
        #expect(AudioAligner.normalize("Ёлка") == "елка")
        #expect(AudioAligner.normalize("За\u{301}мок") == "замок")
        #expect(AudioAligner.keys(in: "Кот, пёс и «дом»!", locale: Self.russian) == ["кот", "пес", "и", "дом"])
        // Дефис делит слово одинаково в тексте и в речи.
        #expect(AudioAligner.keys(in: "по-своему", locale: Self.russian) == ["по", "своему"])
        // Число в тексте и число с окончанием в речи — одни и те же слова.
        let text = AudioAligner.keys(in: "в 1905 году", locale: Self.russian)
        let heard = AudioAligner.keys(in: "в 1905-м году", locale: Self.russian)
        #expect(text == heard)
        #expect(text.count > 3)
        // А записанное словами число совпадает по основам.
        let words = AudioAligner.keys(in: "двадцать пять", locale: Self.russian)
        #expect(words == AudioAligner.keys(in: "25", locale: Self.russian))
    }

    @Test func similarity() {
        func sim(_ a: String, _ b: String) -> Float {
            AudioAligner.similarity(Array(a.unicodeScalars), Array(b.unicodeScalars))
        }
        #expect(sim("окно", "окно") == 1)
        #expect(sim("учительницею", "учительница") > 0)
        #expect(sim("смотрела", "смотрели") > 0)
        #expect(sim("дождь", "дожди") > 0)
        #expect(sim("кот", "дом") == 0)
        #expect(sim("в", "и") == 0)
    }

    /// Небольшая глава: титульный лист, которого никто не читал, вступление чтеца
    /// и ошибки распознавателя. Каждое прочитанное предложение — на своём месте.
    @Test func smallChapter() {
        let front = "Издательство Синяя Птица. Все права защищены. Никакая часть этого издания не может быть воспроизведена в какой бы то ни было форме без письменного разрешения владельцев авторских прав. Художник обложки Анна Смирнова. Редактор Олег Кузнецов. Корректор Мария Лебедева. Отпечатано в типографии."
        let body = [
            "Кот сидел на окне и смотрел на дождь.",
            "Во дворе мокли качели, а по стеклу бежали прозрачные капли.",
            "Хозяйка варила суп и напевала что-то без слов.",
            "В 1905 году этот дом построил купец Барабанов.",
            "Кот зевнул, спрыгнул на подоконник и потянулся.",
            "Потом он пошёл на кухню проверять миску.",
            "Миска оказалась пустой, и кот обиженно мяукнул.",
            "Хозяйка рассмеялась и налила ему молока.",
        ]
        let text = front + " " + body.joined(separator: " ")
        let chapter = AudioAligner.Chapter(spine: 0, text: text, sentences: SentenceSplitter.ranges(in: text))

        var random = Random(state: 7)
        var words = [RecognizedWord(text: "Аудиокнига", start: 0, end: 0.8),
                     RecognizedWord(text: "читает", start: 0.9, end: 1.3),
                     RecognizedWord(text: "Пётр", start: 1.4, end: 1.8),
                     RecognizedWord(text: "Иванов", start: 1.9, end: 2.4)]
        var expected: [Double] = []
        var clock = 4.0
        for sentence in body {
            let spoken = Self.spokenWords(sentence).map { $0 == "1905" ? "1905-м" : $0 }
            let heard = Self.recognize(spoken, from: clock, random: &random, inflect: 0.15, drop: 0.05, insert: 0.03)
            expected.append(heard.times[0])
            words += heard.words
            clock = (heard.words.last?.end ?? clock) + 0.8
        }

        let result = AudioAligner.align(chapters: [chapter], words: words, locale: Self.russian)
        let nsText = text as NSString
        // Титульного листа в карте нет.
        let frontLength = (front as NSString).length
        #expect(result.sentences.allSatisfy { $0.offset >= frontLength - 40 })
        for (index, sentence) in body.enumerated() {
            let location = nsText.range(of: sentence).location
            let found = result.sentences.first { $0.offset <= location && $0.offset + $0.length > location }
            #expect(found != nil, "нет предложения \(index)")
            if let found { #expect(abs(found.start - expected[index]) < 1.2, "предложение \(index): \(found.start) вместо \(expected[index])") }
        }
        #expect(zip(result.sentences, result.sentences.dropFirst()).allSatisfy { $0.start <= $1.start })
        #expect(result.coverage > 0.4)
    }

    /// Большая книга из выдуманных слов: две главы, два файла с титрами между ними,
    /// около пятнадцати тысяч слов. Проверяем якоря, полосу и скорость.
    @Test func largeBook() {
        var random = Random(state: 42)
        let syllables = ["ка", "ро", "ми", "ту", "ле", "сна", "вор", "гил", "да", "пен", "ус", "ня", "бра", "тко", "зо", "ри"]
        let vocabulary: [String] = (0..<2500).map { _ in
            (0..<(2 + random.below(3))).map { _ in syllables[random.below(syllables.count)] }.joined()
        } + ["и", "в", "на", "не", "он", "она", "что"]

        func makeChapter() -> String {
            var sentences: [String] = []
            for _ in 0..<700 {
                let count = 6 + random.below(10)
                // Частые служебные слова, как в настоящем тексте.
                let words = (0..<count).map { _ in
                    random.chance(0.25) ? vocabulary[2500 + random.below(7)] : vocabulary[random.below(2500)]
                }
                sentences.append(words.joined(separator: " ").capitalizedFirst + ".")
            }
            return sentences.joined(separator: " ")
        }
        let texts = [makeChapter(), makeChapter()]
        let chapters = texts.enumerated().map { index, text in
            AudioAligner.Chapter(spine: index + 1, text: text, sentences: SentenceSplitter.ranges(in: text))
        }

        var words: [RecognizedWord] = []
        var starts: [[Double]] = []
        var clock = 0.0
        for text in texts {
            // Титры в начале каждого файла.
            for title in ["глава", "запись", "студия", "звукорежиссёр"] {
                words.append(RecognizedWord(text: title, start: clock, end: clock + 0.5))
                clock += 0.6
            }
            let heard = Self.recognize(Self.spokenWords(text), from: clock, random: &random)
            words += heard.words
            starts.append(heard.times)
            clock = (heard.words.last?.end ?? clock) + 3
        }

        let began = Date()
        let result = AudioAligner.align(chapters: chapters, words: words, locale: Self.russian)
        let elapsed = Date().timeIntervalSince(began)
        #expect(elapsed < 20, "выравнивание заняло \(elapsed) с")

        var checked = 0, close = 0
        for (index, chapter) in chapters.enumerated() {
            let text = texts[index] as NSString
            // Номер первого слова каждого предложения — счётом слов между ними.
            var wordIndex = 0
            var counted = 0
            for range in chapter.sentences.sorted(by: { $0.location < $1.location }) {
                wordIndex += Self.spokenWords(text.substring(with: NSRange(location: counted, length: range.location - counted))).count
                counted = range.location
                guard wordIndex < starts[index].count,
                      let found = result.sentences.first(where: { $0.spine == chapter.spine && $0.offset == range.location }) else { continue }
                checked += 1
                if abs(found.start - starts[index][wordIndex]) < 2 { close += 1 }
            }
        }
        #expect(checked > 1300)
        #expect(Double(close) / Double(max(checked, 1)) > 0.95, "\(close) из \(checked)")
        #expect(result.coverage > 0.8)
    }

    /// Весь конвейер на настоящем звуке: `say` начитывает текст, распознаватель
    /// на устройстве слушает его кусками, выравнивание находит предложения.
    /// Нужны голос Milena и модель русской речи — поэтому только по просьбе:
    /// `MBOOK_SPEECH_TESTS=1 swift test --filter AudioSyncTests`.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MBOOK_SPEECH_TESTS"] == "1"))
    func recognitionPipeline() async throws {
        let body = [
            "Кот сидел на окне и смотрел на дождь.",
            "Во дворе мокли качели, а по стеклу бежали прозрачные капли.",
            "Хозяйка варила суп и напевала песенку без слов.",
            "Этот дом построил купец Барабанов в 1905 году.",
            "Кот зевнул, спрыгнул на пол и пошёл на кухню проверять миску.",
            "Миска оказалась пустой, и кот обиженно мяукнул.",
            "Хозяйка рассмеялась и налила ему тёплого молока.",
            "После обеда дождь кончился, и над крышами показалась радуга.",
        ]
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("speech-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let audio = folder.appendingPathComponent("book.m4a")
        let say = Process()
        say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        // Вступление чтеца, которого нет в тексте.
        say.arguments = ["-v", "Milena", "-o", audio.path, "--file-format=m4af",
                         "Аудиокнига. Читает Милена. " + body.joined(separator: " ")]
        try say.run()
        say.waitUntilExit()
        try #require(say.terminationStatus == 0)

        let support = await SpeechRecognizer.support(language: "ru")
        guard case .available(let engine, let locale) = support else {
            Issue.record("русский не распознаётся: \(support)")
            return
        }
        let recognizer = SpeechRecognizer(engine: engine, locale: Locale(identifier: locale))
        try await recognizer.prepare { _ in }
        let file = try AVAudioFile(forReading: audio)
        let duration = Double(file.length) / file.processingFormat.sampleRate
        let manifest = AudiobookManifest(title: "Кот", tracks: [AudioTrack(fileName: "book.m4a", duration: duration)], chapters: [])
        // Мелкие куски — чтобы проверить и склейку на границах.
        var words: [RecognizedWord] = []
        for chunk in AudioChunk.plan(manifest, seconds: 9) {
            words += try await recognizer.transcribe(audio, chunk: chunk)
        }
        #expect(words.count > 60)
        // Слова на границах кусков не двоятся.
        #expect(zip(words, words.dropFirst()).allSatisfy { $0.start <= $1.start })

        let front = "Издательство Синяя Птица. Все права защищены. Никакая часть этого издания не может быть воспроизведена без разрешения. Художник обложки Анна Смирнова. Редактор Олег Кузнецов."
        let text = front + " " + body.joined(separator: " ")
        let chapter = AudioAligner.Chapter(spine: 0, text: text, sentences: SentenceSplitter.ranges(in: text))
        let result = AudioAligner.align(chapters: [chapter], words: words, locale: Locale(identifier: locale))
        #expect(result.coverage > 0.6)
        let nsText = text as NSString
        var previous = -1.0
        for sentence in body {
            let location = nsText.range(of: sentence).location
            let found = result.sentences.first { $0.offset <= location && $0.offset + $0.length > location }
            #expect(found != nil, "нет «\(sentence)»")
            if let found {
                #expect(found.start > previous)
                previous = found.start
            }
        }
        #expect(result.sentences.allSatisfy { $0.offset >= (front as NSString).length - 30 })
    }

    /// Библиотека целиком: текст и аудиокнига на полке, связь, распознавание через
    /// `AudioSyncCenter`, карта на диске и «Читать с этого места» по ней.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MBOOK_SPEECH_TESTS"] == "1"))
    @MainActor
    func syncCenter() async throws {
        let sentences = [
            "Лодочник привязал лодку к старому причалу.",
            "Туман над рекой густел, и берег почти пропал.",
            "Где-то за излучиной протяжно гудел пароход.",
            "Лодочник достал фонарь и поставил его на корму.",
            "Огонёк дрожал в сыром воздухе, как светлячок.",
            "Ближе к ночи туман рассеялся, и проступили звёзды.",
        ]
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("sync-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let textURL = folder.appendingPathComponent("Причал.txt")
        try ("Причал\n\n" + sentences.joined(separator: " ")).write(to: textURL, atomically: true, encoding: .utf8)
        let audioURL = folder.appendingPathComponent("Причал.m4a")
        let say = Process()
        say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        say.arguments = ["-v", "Milena", "-o", audioURL.path, "--file-format=m4af", sentences.joined(separator: " ")]
        try say.run()
        say.waitUntilExit()
        try #require(say.terminationStatus == 0)

        let store = LibraryStore(root: folder.appendingPathComponent("Library"))
        guard case .imported(let text) = try await store.importBook(from: textURL),
              case .imported(let audio) = try await store.importBook(from: audioURL) else {
            Issue.record("не импортировалось")
            return
        }
        await store.linkAudiobook(bookID: text.id, audiobookID: audio.id)

        let center = AudioSyncCenter.shared
        center.start(audiobookID: audio.id, store: store)
        for _ in 0..<600 where center.phase(for: audio.id).isRunning {
            try await Task.sleep(for: .milliseconds(200))
        }
        guard case .ready(let coverage) = center.phase(for: audio.id) else {
            Issue.record("состояние: \(center.phase(for: audio.id))")
            return
        }
        #expect(coverage > 0.6)
        let map = try #require(await center.map(audiobookID: audio.id, store: store))
        #expect(map.sentences.count >= sentences.count - 1)
        let folderFiles = try FileManager.default.contentsOfDirectory(atPath: await store.audiobookFolder(audio.id).path)
        #expect(folderFiles.contains("transcript.json"))
        #expect(folderFiles.contains { $0.hasPrefix("sync-") })

        // Место пятого предложения в звуке → в тексте начало этого предложения.
        let document = try await store.open(text)
        let fifth = map.sentences[4]
        let locator = try #require(AudiobookLink.textLocator(seconds: fifth.start + 0.3, map: map, document: document))
        #expect(locator.spineIndex == fifth.spine && locator.characterOffset == fifth.offset)
        let search = BookSearchService(document: document, settings: ReaderSettings())
        let chapterText: String = await search.chapterText(at: fifth.spine)
        #expect((chapterText as NSString).substring(with: NSRange(location: fifth.offset, length: fifth.length)).contains("Огонёк"))
    }

    /// Посреди главы — примечание, которого чтец не читал: его предложений в карте
    /// нет, а следующие за ним — на своих местах.
    @Test func skippedNote() {
        let before = [
            "Утром на станцию пришёл длинный товарный поезд.",
            "Машинист вышел из кабины и закурил у семафора.",
            "Дежурная махнула ему флажком и ушла пить чай.",
        ]
        let note = "Примечание составителя: семафор старого образца с двумя крыльями применялся на узкоколейных линиях до середины прошлого века, после чего его повсеместно заменили светофорами с линзовыми головками, а сохранившиеся экземпляры передали в железнодорожные музеи и депо, где их можно увидеть и сегодня рядом с паровозами и дрезинами."
        let after = [
            "К полудню поезд тронулся дальше на север.",
            "Над лесом кружили вороны, и ветер гнал облака.",
        ]
        let text = (before + [note] + after).joined(separator: " ")
        let chapter = AudioAligner.Chapter(spine: 3, text: text, sentences: SentenceSplitter.ranges(in: text))
        var random = Random(state: 11)
        var words: [RecognizedWord] = []
        var expected: [String: Double] = [:]
        var clock = 1.0
        for sentence in before + after {
            let heard = Self.recognize(Self.spokenWords(sentence), from: clock, random: &random, inflect: 0.1, drop: 0.03, insert: 0.02)
            expected[sentence] = heard.times[0]
            words += heard.words
            clock = (heard.words.last?.end ?? clock) + 0.7
        }
        let result = AudioAligner.align(chapters: [chapter], words: words, locale: Self.russian)
        let nsText = text as NSString
        let noteRange = nsText.range(of: note)
        #expect(!result.sentences.contains { $0.offset >= noteRange.location && $0.offset < noteRange.location + noteRange.length })
        for sentence in before + after {
            let location = nsText.range(of: sentence).location
            let found = result.sentences.first { $0.offset <= location && $0.offset + $0.length > location }
            #expect(found.map { abs($0.start - expected[sentence]!) < 1.2 } == true, "«\(sentence)»")
        }
        #expect(result.sentences.allSatisfy { $0.spine == 3 })
    }

    @Test func mapLookup() {
        let map = AudioSyncMap(textHash: "t", audioHash: "a", locale: "ru_RU", coverage: 1, sentences: [
            .init(spine: 1, offset: 0, length: 10, start: 5, end: 8),
            .init(spine: 1, offset: 10, length: 20, start: 8, end: 12),
            .init(spine: 2, offset: 0, length: 15, start: 20, end: 25),
        ])
        #expect(map.sentenceIndex(at: 0) == nil)
        #expect(map.sentenceIndex(at: 5) == 0)
        #expect(map.sentenceIndex(at: 9) == 1)
        #expect(map.sentenceIndex(at: 15) == 1)
        #expect(map.sentenceIndex(at: 100) == 2)
        #expect(map.seconds(spine: 1, offset: 12) == 8)
        // Глава, которой в карте нет, — ближайшее предложение после неё.
        #expect(map.seconds(spine: 0, offset: 50) == 5)
        #expect(map.seconds(spine: 1, offset: 40) == 20)
        #expect(map.sentenceCount(spine: 1) == 2)

        let data = try? JSONEncoder().encode(map)
        #expect(data.flatMap { try? JSONDecoder().decode(AudioSyncMap.self, from: $0) } == map)
    }

    @Test func chunkPlan() {
        let manifest = AudiobookManifest(title: "К", tracks: [
            AudioTrack(fileName: "1.mp3", duration: 250), AudioTrack(fileName: "2.mp3", duration: 100),
        ], chapters: [])
        let chunks = AudioChunk.plan(manifest, seconds: 120)
        #expect(chunks.map(\.track) == [0, 0, 0, 1])
        #expect(chunks[2].from == 240 && chunks[2].to == 250)
        #expect(chunks[3].from == 0 && chunks[3].to == 100)
    }
}

private extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}
