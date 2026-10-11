import Foundation
import MBookDomain
import MBookLibrary
import MBookTypeset
import NaturalLanguage

// MARK: - Сложность книги до открытия (ADR-087)

/// Что в тексте книги есть по словам — без уровня и знаний читателя. Считается один
/// раз на файл (по хешу) и лежит на диске; всё, что зависит от читателя, — дешёвый
/// проход по этому профилю (`BookDifficulty.evaluate`).
///
/// Слова из головы частотного списка (ранг до порога A2, 1 500) знакомы читателю
/// любого уровня, поэтому в профиле их нет — только их число. Остальные хранятся по
/// форме с леммой, рангом и числом вхождений по главам.
public struct BookTextProfile: Codable, Sendable, Equatable {
    /// Поменялись правила разбора — профили пересчитываются.
    public static let currentVersion = 1

    public struct Chapter: Codable, Sendable, Equatable {
        public var characters: Int
        public var words: Int
    }

    /// Слово реже порога A2 (или вне списка).
    public struct Entry: Codable, Sendable, Equatable {
        /// Форма без регистра — ключ «знаю» и словарика (`WordWiseKey`).
        public var key: String
        /// Форма, как встретилась первой.
        public var surface: String
        public var lemma: String
        /// Меньший из рангов формы и леммы; nil — нет в списке.
        public var rank: Int?
        /// Пары «глава, сколько раз» подряд: [глава, число, глава, число…].
        public var counts: [Int]
        /// Где встретилось первым: для предложения в словарике.
        public var firstChapter: Int
        public var firstOffset: Int
        public var firstLength: Int

        public var total: Int { stride(from: 1, to: counts.count, by: 2).reduce(0) { $0 + counts[$1] } }
        public var lemmaKey: String { WordWiseKey.make(lemma) }
    }

    public var version: Int
    public var language: String?
    /// Слова считались: язык известен, есть частотный список и книга не на языке
    /// читателя. Иначе профиль — только отметка «смотрели, считать нечего».
    public var isAnalyzed: Bool
    public var characters: Int
    public var words: Int
    public var sentences: Int
    public var chapters: [Chapter]
    public var entries: [Entry]

    public init(version: Int = currentVersion, language: String?, isAnalyzed: Bool, characters: Int = 0, words: Int = 0,
                sentences: Int = 0, chapters: [Chapter] = [], entries: [Entry] = []) {
        self.version = version
        self.language = language
        self.isAnalyzed = isAnalyzed
        self.characters = characters
        self.words = words
        self.sentences = sentences
        self.chapters = chapters
        self.entries = entries
    }

    /// Книга на языке читателя, без списка или без текста: считать нечего.
    public static func skipped(language: String?) -> BookTextProfile {
        BookTextProfile(language: language, isAnalyzed: false)
    }
}

/// Сборщик профиля: главы подаются по одной, текст главы после разбора не хранится.
/// Слова режутся тем же разбором, что у подсказок над строкой (ADR-065): имена,
/// аббревиатуры и слова короче четырёх букв не считаются незнакомыми.
public struct BookTextProfiler {
    /// До этого ранга слово знакомо читателю любого уровня — порог A2.
    public static let commonRank = WordWiseLevel.a2.knownRank

    public let language: String
    public let frequency: WordFrequency
    public let lemmatizer: any WordLemmatizer

    private var chapters: [BookTextProfile.Chapter] = []
    private var characters = 0
    private var words = 0
    private var sentences = 0
    private var entries: [String: BookTextProfile.Entry] = [:]
    /// Форма → лемма (уже найденная): лемматизатор спрашивается один раз на форму.
    private var lemmas: [String: String] = [:]
    /// Формы, которые оказались частыми по лемме: «ran» → «run».
    private var commonForms: Set<String> = []
    private var lowercase: Set<String> = []
    private var capitalizedInside: Set<String> = []

    public init(language: String, frequency: WordFrequency, lemmatizer: any WordLemmatizer = SystemLemmatizer()) {
        self.language = language
        self.frequency = frequency
        self.lemmatizer = lemmatizer
    }

    public mutating func add(chapter text: String) {
        let index = chapters.count
        let tokens = WordWisePlanner.tokens(in: text, language: language)
        let length = (text as NSString).length
        chapters.append(.init(characters: length, words: tokens.count))
        characters += length
        words += tokens.count
        sentences += tokens.reduce(0) { $0 + ($1.startsSentence ? 1 : 0) }

        var candidates: [(token: WordWisePlanner.Token, key: String)] = []
        var needLemma: [String: NSRange] = [:]
        for token in tokens {
            let key = WordWiseKey.make(token.surface)
            if token.isCapitalized {
                if !token.startsSentence { capitalizedInside.insert(key) }
            } else {
                lowercase.insert(key)
            }
            if token.range.length < WordWisePlanner.minimumLength || WordWisePlanner.isShouting(token.surface) { continue }
            if commonForms.contains(key) { continue }
            if let rank = frequency.rank(of: token.surface), rank <= Self.commonRank { continue }
            candidates.append((token, key))
            if lemmas[key] == nil, needLemma[key] == nil { needLemma[key] = token.range }
        }
        if !needLemma.isEmpty {
            let keys = Array(needLemma.keys)
            let found = lemmatizer.lemmas(in: text, at: keys.map { needLemma[$0]! }, language: language)
            for (key, lemma) in zip(keys, found) {
                let range = needLemma[key]!
                lemmas[key] = WordWisePlanner.usable(lemma) ?? (text as NSString).substring(with: range)
            }
        }
        for (token, key) in candidates {
            if commonForms.contains(key) { continue }
            let lemma = lemmas[key] ?? token.surface
            if var entry = entries[key] {
                if entry.counts.count >= 2, entry.counts[entry.counts.count - 2] == index {
                    entry.counts[entry.counts.count - 1] += 1
                } else {
                    entry.counts += [index, 1]
                }
                entries[key] = entry
                continue
            }
            let ranks = [frequency.rank(of: token.surface), frequency.rank(of: lemma)].compactMap { $0 }
            let rank = ranks.min()
            if let rank, rank <= Self.commonRank {
                commonForms.insert(key)
                continue
            }
            entries[key] = .init(
                key: key, surface: token.surface, lemma: lemma, rank: rank, counts: [index, 1],
                firstChapter: index, firstOffset: token.range.location, firstLength: token.range.length
            )
        }
    }

    /// Профиль книги. Имена — слова с заглавной посреди предложения, которых нет
    /// строчными во всей книге (у немецкого заглавные — все существительные, правило выключено).
    public func finish() -> BookTextProfile {
        let names = language == "de" ? [] : capitalizedInside.subtracting(lowercase)
        let list = entries.values.filter { !names.contains($0.key) }
            .sorted { ($0.total, $1.key) > ($1.total, $0.key) }
        return BookTextProfile(language: language, isAnalyzed: true, characters: characters, words: words,
                               sentences: sentences, chapters: chapters, entries: list)
    }
}

/// Сложность книги для читателя: его уровень и знакомые слова поверх профиля текста.
public struct BookDifficulty: Codable, Sendable, Hashable {
    /// Условная страница — 2 000 знаков, как в ADR-065 (3 000 знаков — полторы страницы).
    public static let pageCharacters = 2000
    /// Текст «по силам» уровню, если вне его словаря не больше 5 % слов.
    public static let levelCoverage = 0.95
    public static let topCount = 30
    /// Глава короче — титул или эпиграф: точка кривой по ней ничего не скажет.
    public static let minimumChapterWords = 100

    public struct Word: Codable, Sendable, Hashable, Identifiable {
        public var lemma: String
        public var surface: String
        public var count: Int
        public var chapter: Int
        public var offset: Int
        public var length: Int
        public var id: String { WordWiseKey.make(lemma) }
    }

    public var language: String
    /// Уровень читателя, для которого считали.
    public var level: WordWiseLevel
    public var knownVersion: String
    /// Доля слов текста вне словаря читателя, 0…1.
    public var unknownShare: Double
    /// Новых слов на условную страницу: слово — не чаще раза на страницу своей главы.
    public var newWordsPerPage: Double
    /// Сколько разных незнакомых слов (по лемме).
    public var distinctUnknown: Int
    /// Уровень текста: младший, чьего словаря хватает на 95 % слов. Не зависит от читателя.
    public var textLevel: WordWiseLevel
    public var averageSentenceLength: Double
    public var topUnknown: [Word]
    /// Доля незнакомых слов по главам; nil — глава слишком короткая.
    public var chapters: [Double?]

    public var verdict: ReadingDifficulty { ReadingDifficulty.of(unknownShare: unknownShare) }

    public var roundedNewWords: Int { Int(newWordsPerPage.rounded()) }

    /// «~6 новых слов на страницу».
    public var newWordsLine: String {
        let count = roundedNewWords
        return count == 0 ? String(localized: "почти без новых слов") : String(localized: "~\(count) новых слов на страницу")
    }

    /// «Для вас: B2, ~6 новых слов на страницу» — уровень текста и что он значит для читателя.
    public var summary: String {
        String(localized: "Для вас: \(textLevel.title), \(newWordsLine)")
    }

    /// Короткая метка на обложку: «B2 · 6».
    public var badge: String { "\(textLevel.title) · \(roundedNewWords)" }

    /// Оценка ещё годна для читателя с этим уровнем и этими знакомыми словами.
    public func isCurrent(level: WordWiseLevel, knownVersion: String) -> Bool {
        self.level == level && self.knownVersion == knownVersion
    }

    /// Профиль + читатель. Дёшево: проход по редким словам профиля, без текста.
    public static func evaluate(_ profile: BookTextProfile, level: WordWiseLevel, known: Set<String>, knownVersion: String) -> BookDifficulty? {
        guard profile.isAnalyzed, profile.words > 0, let language = profile.language else { return nil }
        let threshold = level.knownRank
        let pages = max(Double(profile.characters) / Double(pageCharacters), 1)
        let chapterPages = profile.chapters.map { max(Int((Double($0.characters) / Double(pageCharacters)).rounded(.up)), 1) }

        var unknownTokens = 0
        var perPage = 0
        var perChapter = Array(repeating: 0, count: profile.chapters.count)
        var byLemma: [String: Word] = [:]
        var outside: [WordWiseLevel: Int] = [:]
        for entry in profile.entries {
            let total = entry.total
            for candidate in WordWiseLevel.allCases where (entry.rank ?? .max) > candidate.knownRank {
                outside[candidate, default: 0] += total
            }
            guard (entry.rank ?? .max) > threshold,
                  !known.contains(entry.key), !known.contains(entry.lemmaKey) else { continue }
            unknownTokens += total
            for pair in stride(from: 0, to: entry.counts.count - 1, by: 2) {
                let chapter = entry.counts[pair], count = entry.counts[pair + 1]
                if chapter < perChapter.count {
                    perChapter[chapter] += count
                    perPage += min(count, chapterPages[chapter])
                }
            }
            let id = entry.lemmaKey
            if var word = byLemma[id] {
                word.count += total
                byLemma[id] = word
            } else {
                byLemma[id] = Word(lemma: entry.lemma, surface: entry.surface, count: total, chapter: entry.firstChapter,
                                   offset: entry.firstOffset, length: entry.firstLength)
            }
        }
        let words = Double(profile.words)
        let textLevel = WordWiseLevel.allCases.first { Double(profile.words - (outside[$0] ?? 0)) / words >= levelCoverage } ?? .c2
        let top = byLemma.values.sorted { ($0.count, $1.id) > ($1.count, $0.id) }.prefix(topCount)
        let curve: [Double?] = zip(profile.chapters, perChapter).map { chapter, unknown in
            chapter.words >= minimumChapterWords ? Double(unknown) / Double(chapter.words) : nil
        }
        return BookDifficulty(
            language: language, level: level, knownVersion: knownVersion,
            unknownShare: Double(unknownTokens) / words, newWordsPerPage: Double(perPage) / pages,
            distinctUnknown: byLemma.count, textLevel: textLevel,
            averageSentenceLength: words / Double(max(profile.sentences, 1)),
            topUnknown: Array(top), chapters: curve
        )
    }
}

// MARK: - Знакомые слова читателя

/// Что читатель знает на языке: «знаю» из подсказок и выученные слова словарика всех
/// книг. Версия — отпечаток набора: сменился набор — сменилась версия и ключ кэша.
public struct KnownVocabulary: Sendable, Equatable {
    public var words: [String: Set<String>]
    /// Слова словарика (выученные и нет) — чтобы карточка показала «уже в словарике».
    public var inVocabulary: [String: Set<String>]

    public init(words: [String: Set<String>] = [:], inVocabulary: [String: Set<String>] = [:]) {
        self.words = words
        self.inVocabulary = inVocabulary
    }

    public func known(_ language: String) -> Set<String> { words[language] ?? [] }

    /// Стабильный отпечаток набора (FNV-1a по отсортированным ключам).
    public func version(_ language: String) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for key in known(language).sorted() {
            for byte in key.utf8 + [0] {
                hash ^= UInt64(byte)
                hash = hash &* 0x0100_0000_01b3
            }
        }
        return String(hash, radix: 16)
    }

    /// Собрать из «знаю» и словарика: слово словарика — по своему языку, иначе по языку книги.
    public static func collect(known: WordWiseKnown, vocabulary: [(word: VocabularyWord, bookLanguage: String?)],
                               languages: [String] = WordFrequency.supportedLanguages) -> KnownVocabulary {
        var result = KnownVocabulary()
        for language in languages { result.words[language] = known.words(language: language) }
        for item in vocabulary {
            guard let language = WordFrequency.baseLanguage(item.word.language ?? item.bookLanguage) else { continue }
            result.inVocabulary[language, default: []].insert(item.word.key)
            if item.word.card.isLearned { result.words[language, default: []].insert(item.word.key) }
        }
        return result
    }
}

// MARK: - Текст книги без вёрстки

/// Текст книги по главам — тот же, что у поиска по библиотеке (ADR-051): сборка
/// атрибутной строки без переносов и без разбивки на страницы. Смещения — в единицах
/// читателя, поэтому слово из «топа незнакомых» ложится в словарик со своим местом.
public enum BookPlainText {
    /// Есть ли у книги текст для разбора: не аудио, не комикс, не скан, не макет.
    public static func isSupported(_ record: BookRecord) -> Bool {
        !(record.format.isAudio || record.isComic || record.format == .pdf || record.format == .djvu)
    }

    public static func open(_ url: URL, record: BookRecord) async throws -> (any BookDocument)? {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        let (document, _) = try await BookOpener.open(data: data, format: record.format, name: record.originalFileName)
        return document.layout.isFixed ? nil : document
    }

    public static func chapter(_ document: any BookDocument, at index: Int) async -> String {
        guard document.spine.indices.contains(index),
              let node = try? await document.content(of: document.spine[index]) else { return "" }
        var settings = ReaderSettings()
        settings.hyphenation = false
        return AttributedBuilder(settings: settings).build(.init(
            node: node, spineIndex: index, columnWidth: 320, columnHeight: 520,
            bookLanguage: document.metadata.language, textOnly: true
        )).attributed.string
    }

    /// Язык по тексту, если метаданные молчат.
    public static func detectLanguage(_ sample: String) -> String? {
        guard sample.count > 40 else { return nil }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(String(sample.prefix(4000)))
        return recognizer.dominantLanguage.flatMap { WordFrequency.baseLanguage($0.rawValue) }
    }

    /// Профиль книги целиком: главы по одной, между главами — проверка отмены.
    /// Книга на языке читателя или без списка — профиль-отметка без слов.
    public static func profile(
        document: any BookDocument, declaredLanguage: String?, readerLanguage: String,
        lemmatizer: any WordLemmatizer = SystemLemmatizer(),
        frequency: (String?) -> WordFrequency? = { WordFrequency.bundled(for: $0) }
    ) async throws -> BookTextProfile {
        var language = WordFrequency.baseLanguage(declaredLanguage)
        var first: [String] = []
        var index = 0
        let count = document.spine.count
        // Язык не назван — по первым главам с текстом.
        if language == nil {
            var sample = ""
            while index < count, sample.count < 4000 {
                try Task.checkCancellation()
                let text = await chapter(document, at: index)
                first.append(text)
                sample += text
                index += 1
            }
            language = detectLanguage(sample)
        }
        guard let language, !InterlinearSettings.sameLanguage(language, readerLanguage),
              let list = frequency(language) else { return .skipped(language: language) }
        var profiler = BookTextProfiler(language: language, frequency: list, lemmatizer: lemmatizer)
        for text in first { profiler.add(chapter: text) }
        while index < count {
            try Task.checkCancellation()
            profiler.add(chapter: await chapter(document, at: index))
            index += 1
            await Task.yield()
        }
        return profiler.finish()
    }
}

// MARK: - Кэш

/// Профили на диске — по хешу файла, в Caches (расходные: стёрла система —
/// посчитаются заново). Рядом — готовые оценки по хешу с уровнем и версией знакомых
/// слов, для которых считали, — чтобы метки на полке были с первого кадра.
///
///     Caches/difficulty/<хеш>.json
///     Caches/difficulty/summaries.json
public struct BookDifficultyCache: Sendable {
    public let root: URL

    public init(root: URL? = nil) {
        self.root = root ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("difficulty", isDirectory: true)
    }

    private func file(_ hash: String) -> URL {
        root.appendingPathComponent(hash.filter { $0.isLetter || $0.isNumber } + ".json")
    }

    public func profile(hash: String) -> BookTextProfile? {
        guard let data = try? Data(contentsOf: file(hash)),
              let profile = try? JSONDecoder().decode(BookTextProfile.self, from: data),
              profile.version == BookTextProfile.currentVersion else { return nil }
        return profile
    }

    public func save(_ profile: BookTextProfile, hash: String) {
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try? JSONEncoder().encode(profile).write(to: file(hash), options: .atomic)
    }

    /// Готовая оценка книги: язык и оценка; оценки нет — считать нечего (родной язык,
    /// нет списка, нет текста). Оценка годна, пока у читателя тот же уровень и та же
    /// версия знакомых слов: ключ кэша — «хеш · уровень · версия».
    public struct Summary: Codable, Sendable, Equatable {
        public var language: String?
        public var difficulty: BookDifficulty?

        public init(language: String?, difficulty: BookDifficulty?) {
            self.language = language
            self.difficulty = difficulty
        }
    }

    private var summariesURL: URL { root.appendingPathComponent("summaries.json") }

    /// Хеш файла → оценка.
    public func summaries() -> [String: Summary] {
        guard let data = try? Data(contentsOf: summariesURL) else { return [:] }
        return (try? JSONDecoder().decode([String: Summary].self, from: data)) ?? [:]
    }

    public func saveSummaries(_ table: [String: Summary]) {
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try? JSONEncoder().encode(table).write(to: summariesURL, options: .atomic)
    }

    public func remove(hash: String) {
        try? FileManager.default.removeItem(at: file(hash))
    }
}
