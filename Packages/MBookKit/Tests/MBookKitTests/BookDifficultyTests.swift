import Foundation
import MBookDomain
import MBookLibrary
import Testing
@testable import MBookFormatFB2
@testable import MBookReader

@Suite("Сложность книги до открытия (ADR-087)")
struct BookDifficultyTests {
    /// Частые слова — в голове списка, «middling» — ранг 2 000 (трудное для A2,
    /// знакомое для B1), «uncommon» — ранг 4 000 (трудное до B1 включительно).
    static func frequency() -> WordFrequency {
        var words = ["the", "house", "was", "and", "run", "had", "a", "they", "said", "with", "old", "man", "went", "home"]
        words += (0..<(1999 - words.count)).map { "filler\($0)" }
        words.append("middling")
        words += (0..<1999).map { "more\($0)" }
        words.append("uncommon")
        return WordFrequency(words: words)
    }

    struct StubLemmatizer: WordLemmatizer {
        var map: [String: String] = [:]
        func lemmas(in text: String, at ranges: [NSRange], language: String) -> [String?] {
            let string = text as NSString
            return ranges.map { map[string.substring(with: $0).lowercased()] }
        }
    }

    static func profile(_ chapters: [String], language: String = "en", map: [String: String] = [:]) -> BookTextProfile {
        var profiler = BookTextProfiler(language: language, frequency: frequency(), lemmatizer: StubLemmatizer(map: map))
        for chapter in chapters { profiler.add(chapter: chapter) }
        return profiler.finish()
    }

    // MARK: - Профиль

    @Test("Профиль: частые слова только числом, редкие — с главами; имена, короткие и аббревиатуры не в счёт")
    func profileEntries() throws {
        let profile = Self.profile([
            "The old man went home. Then Zorbuk said: the house was middling and uncommon. NASA had gone.",
            "They said the house was uncommon. Zorbuk went home with a quizzical frown.",
        ], map: ["went": "go"])
        #expect(profile.isAnalyzed)
        #expect(profile.chapters.count == 2)
        #expect(profile.words == profile.chapters.map(\.words).reduce(0, +))
        let keys = Set(profile.entries.map(\.key))
        #expect(!keys.contains("house"))           // частое
        #expect(!keys.contains("zorbuk"))          // имя: заглавная посреди предложения, строчной нигде нет
        #expect(!keys.contains("nasa"))            // аббревиатура
        #expect(keys.contains("gone"))             // нет в тестовом списке — редкое
        #expect(keys.contains("middling"))
        #expect(keys.contains("quizzical"))
        let uncommon = try #require(profile.entries.first { $0.key == "uncommon" })
        #expect(uncommon.counts == [0, 1, 1, 1])
        #expect(uncommon.total == 2)
        #expect(uncommon.rank == 4000)
        #expect(profile.sentences >= 5)
    }

    @Test("Лемма частая — форма знакома: «ran» → «run»")
    func lemmaMakesCommon() {
        let profile = Self.profile(["They ran home and ranted."], map: ["ran": "run", "ranted": "rant"])
        let keys = Set(profile.entries.map(\.key))
        #expect(!keys.contains("ran"))
        #expect(keys.contains("ranted"))
        #expect(profile.entries.first { $0.key == "ranted" }?.lemma == "rant")
    }

    @Test("Немецкий: правило имён выключено — существительные с заглавной считаются")
    func germanNouns() {
        let profile = Self.profile(["Der alte Mann sah eine Wolke. Die Wolke war grau."], language: "de")
        #expect(profile.entries.contains { $0.key == "wolke" })
    }

    // MARK: - Оценка

    @Test("Оценка: доля незнакомых, уровень читателя и «знаю» меняют её без нового разбора")
    func evaluateByLevel() throws {
        let chapter = Array(repeating: "The old man went home and the house was middling.", count: 30).joined(separator: " ")
            + " The house was uncommon."
        let profile = Self.profile([chapter])
        let a2 = try #require(BookDifficulty.evaluate(profile, level: .a2, known: [], knownVersion: "0"))
        let b1 = try #require(BookDifficulty.evaluate(profile, level: .b1, known: [], knownVersion: "0"))
        let b2 = try #require(BookDifficulty.evaluate(profile, level: .b2, known: [], knownVersion: "0"))
        #expect(a2.unknownShare > b1.unknownShare)
        #expect(b1.unknownShare > b2.unknownShare)
        #expect(b2.unknownShare == 0)
        #expect(a2.topUnknown.first?.lemma == "middling")
        #expect(a2.topUnknown.first?.count == 30)
        let known = try #require(BookDifficulty.evaluate(profile, level: .a2, known: ["middling"], knownVersion: "1"))
        #expect(known.unknownShare < a2.unknownShare)
        #expect(!known.topUnknown.contains { $0.lemma == "middling" })
        #expect(known.isCurrent(level: .a2, knownVersion: "1"))
        #expect(!known.isCurrent(level: .b1, knownVersion: "1"))
    }

    @Test("Новые слова на страницу: слово считается не чаще раза на страницу своей главы")
    func newWordsPerPage() throws {
        // Глава короче страницы: «middling» сорок раз — одно новое слово на страницу.
        let text = Array(repeating: "middling", count: 40).joined(separator: " ")
        let profile = Self.profile([text])
        let result = try #require(BookDifficulty.evaluate(profile, level: .a2, known: [], knownVersion: "0"))
        #expect(result.unknownShare == 1)
        #expect(result.newWordsPerPage == 1)
        #expect(result.roundedNewWords == 1)
        #expect(result.verdict == .hard)
    }

    @Test("Уровень текста — младший, чьего словаря хватает на 95 % слов")
    func textLevel() throws {
        var words = Array(repeating: "the house", count: 50).joined(separator: " ")
        words += " middling middling middling middling middling"  // 5 из 105 — вне A2
        let profile = Self.profile([words])
        let result = try #require(BookDifficulty.evaluate(profile, level: .c2, known: [], knownVersion: "0"))
        #expect(result.textLevel == .a2)
        let harder = Self.profile([words + " middling middling middling uncommon"])
        #expect(BookDifficulty.evaluate(harder, level: .c2, known: [], knownVersion: "0")?.textLevel == .b1)
    }

    @Test("Кривая по главам: короткая глава — без точки")
    func chapterCurve() throws {
        let long = Array(repeating: "the house was middling", count: 40).joined(separator: " ")
        let profile = Self.profile(["Title", long])
        let result = try #require(BookDifficulty.evaluate(profile, level: .a2, known: [], knownVersion: "0"))
        #expect(result.chapters.count == 2)
        #expect(result.chapters[0] == nil)
        #expect(abs((result.chapters[1] ?? 0) - 0.25) < 0.001)
    }

    @Test("Книга без разбора (родной язык) — оценки нет")
    func skippedProfile() {
        #expect(BookDifficulty.evaluate(.skipped(language: "ru"), level: .b1, known: [], knownVersion: "0") == nil)
    }

    @Test("Пороги вердикта: 2 % и 5 %")
    func verdicts() {
        #expect(ReadingDifficulty.of(unknownShare: 0.01) == .easy)
        #expect(ReadingDifficulty.of(unknownShare: 0.04) == .fit)
        #expect(ReadingDifficulty.of(unknownShare: 0.08) == .hard)
    }

    // MARK: - Текст книги

    static func fb2(language: String) -> Data {
        let paragraph = Array(repeating: "The old man went home and the house was middling.", count: 20).joined(separator: " ")
        return Data("""
        <?xml version="1.0" encoding="utf-8"?>
        <FictionBook><description><title-info><book-title>Test</book-title><lang>\(language)</lang></title-info></description>
        <body><section><title><p>One</p></title><p>\(paragraph)</p></section>
        <section><title><p>Two</p></title><p>\(paragraph) It was uncommon.</p></section></body></FictionBook>
        """.utf8)
    }

    @Test("Профиль по книге: иностранная — слова по главам, на языке читателя — отметка без слов")
    func profileFromDocument() async throws {
        let foreign = try FB2Document(data: Self.fb2(language: "en"))
        let profile = try await BookPlainText.profile(
            document: foreign, declaredLanguage: "en", readerLanguage: "ru",
            lemmatizer: StubLemmatizer(), frequency: { _ in Self.frequency() }
        )
        #expect(profile.isAnalyzed)
        #expect(profile.language == "en")
        #expect(profile.chapters.count == foreign.spine.count)
        #expect(profile.entries.contains { $0.key == "middling" })

        let native = try await BookPlainText.profile(
            document: foreign, declaredLanguage: "en", readerLanguage: "en-GB",
            lemmatizer: StubLemmatizer(), frequency: { _ in Self.frequency() }
        )
        #expect(!native.isAnalyzed)
        #expect(native.entries.isEmpty)

        let unsupported = try await BookPlainText.profile(
            document: foreign, declaredLanguage: "ja", readerLanguage: "ru",
            lemmatizer: StubLemmatizer(), frequency: { _ in nil }
        )
        #expect(!unsupported.isAnalyzed)
    }

    // MARK: - Кэш

    @Test("Кэш: профиль по хешу и оценки; профиль старой версии не читается")
    func cacheRoundTrip() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("difficulty-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = BookDifficultyCache(root: root)
        let profile = Self.profile(["The house was middling and uncommon."])
        cache.save(profile, hash: "abc123")
        #expect(cache.profile(hash: "abc123") == profile)
        #expect(cache.profile(hash: "other") == nil)

        var old = profile
        old.version = BookTextProfile.currentVersion - 1
        cache.save(old, hash: "old")
        #expect(cache.profile(hash: "old") == nil)

        let difficulty = BookDifficulty.evaluate(profile, level: .a2, known: [], knownVersion: "v")
        cache.saveSummaries(["abc123": .init(language: "en", difficulty: difficulty), "native": .init(language: "ru", difficulty: nil)])
        let summaries = cache.summaries()
        #expect(summaries["abc123"]?.difficulty == difficulty)
        #expect(summaries["native"]?.difficulty == nil)
        #expect(summaries["native"]?.language == "ru")
    }

    // MARK: - Знакомые слова

    @Test("Знакомые слова: «знаю» и выученные слова словарика; версия меняется вместе с набором")
    func knownVocabulary() throws {
        let defaults = try #require(UserDefaults(suiteName: "difficulty-\(UUID().uuidString)"))
        let known = WordWiseKnown(defaults: defaults)
        known.insert("Middling", language: "en")
        var learned = VocabularyWord(term: "uncommon", context: "", spineIndex: 0, characterOffset: 0, language: "en")
        learned.card = ReviewCard(repetitions: 5, interval: 30)
        let learning = VocabularyWord(term: "quizzical", context: "", spineIndex: 0, characterOffset: 0)
        let vocabulary = KnownVocabulary.collect(known: known, vocabulary: [(learned, nil), (learning, "en-US")])
        #expect(vocabulary.known("en") == ["middling", "uncommon"])
        #expect(vocabulary.inVocabulary["en"] == ["uncommon", "quizzical"])
        let version = vocabulary.version("en")
        #expect(version == KnownVocabulary.collect(known: known, vocabulary: [(learned, nil)]).version("en"))
        known.insert("quizzical", language: "en")
        #expect(KnownVocabulary.collect(known: known, vocabulary: [(learned, nil)]).version("en") != version)
        // Дата отметки пишется — для графика словарного запаса.
        #expect(known.dates(language: "en")["quizzical"] != nil)
        known.remove("quizzical", language: "en")
        #expect(known.dates(language: "en")["quizzical"] == nil)
    }

    // MARK: - Словарный запас

    @Test("Когда слово выучено — по журналу повторений")
    func learnedAt() {
        var card = ReviewCard()
        let calendar = Calendar(identifier: .gregorian)
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        var dates: [Date] = []
        var day = start
        for _ in 0..<5 {
            card = card.reviewed(.remembered, at: day, calendar: calendar)
            dates.append(day)
            day = card.due!.addingTimeInterval(3600)
        }
        #expect(card.isLearned)
        // Четвёртое «помню» подряд — выучено.
        #expect(card.learnedAt(calendar: calendar) == dates[3])
        #expect(ReviewCard().learnedAt() == nil)
        // Карточка старой версии без журнала — по последнему повторению.
        let legacy = ReviewCard(repetitions: 6, interval: 40, lastReviewedAt: start)
        #expect(legacy.learnedAt() == start)
    }

    @Test("Рост по месяцам: нарастающим итогом, без пропусков, одно слово — один раз")
    func growthByMonth() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        func date(_ month: Int, _ day: Int) -> Date {
            calendar.date(from: DateComponents(year: 2026, month: month, day: day))!
        }
        let marks: [VocabularyGrowth.Mark] = [
            .init(language: "en", key: "a", date: date(1, 5)),
            .init(language: "en", key: "b", date: date(1, 20)),
            .init(language: "en", key: "a", date: date(3, 1)),   // то же слово позже — не считается
            .init(language: "de", key: "a", date: date(3, 2)),   // другой язык — другое слово
            .init(language: "en", key: "old", date: nil),        // до дат — начальный запас
        ]
        let growth = VocabularyGrowth.months(marks, now: date(4, 10), calendar: calendar)
        #expect(growth.initial == 1)
        #expect(growth.months.map(\.added) == [2, 0, 1, 0])
        #expect(growth.months.map(\.total) == [3, 3, 4, 4])
        #expect(VocabularyGrowth.months([], now: date(4, 1), calendar: calendar).months.isEmpty)
    }

    // MARK: - Умная полка

    @Test("Условие «По сложности для меня»: только посчитанные книги нужной сложности")
    func smartShelfCondition() throws {
        let easy = BookRecord(id: UUID(), title: "A", authors: [], format: .epub, fileName: "a.epub", fileSize: 1, contentHash: "a", hasCover: false)
        let hard = BookRecord(id: UUID(), title: "B", authors: [], format: .epub, fileName: "b.epub", fileSize: 1, contentHash: "b", hasCover: false)
        let unknown = BookRecord(id: UUID(), title: "C", authors: [], format: .epub, fileName: "c.epub", fileSize: 1, contentHash: "c", hasCover: false)
        var context = SmartShelfContext()
        context.difficulty = [easy.id: .easy, hard.id: .hard]
        let shelf = SmartCollection(name: "Мне по силам", rules: [.difficulty(.easy)])
        #expect(shelf.matches(easy, context: context))
        #expect(!shelf.matches(hard, context: context))
        #expect(!shelf.matches(unknown, context: context))
        #expect(shelf.needsDifficulty)
        #expect(SmartCollection.Condition.difficulty.defaultRule == .difficulty(.fit))
        // Круг кодирования: условие переезжает с полкой.
        let data = try JSONEncoder().encode(shelf)
        #expect(try JSONDecoder().decode(SmartCollection.self, from: data).rules == [.difficulty(.easy)])
    }
}
