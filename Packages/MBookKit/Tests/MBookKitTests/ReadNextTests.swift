import Foundation
import MBookDomain
import NaturalLanguage
import Testing
@testable import MBookLibrary
@testable import MBookSync

@Suite("Что почитать дальше")
struct ReadNextTests {
    static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()

    /// 8 ноября 2026, полдень.
    static let now = calendar.date(from: DateComponents(year: 2026, month: 11, day: 8, hour: 12))!

    static func daysAgo(_ days: Double) -> Date { now.addingTimeInterval(-days * 86400) }

    static func id(_ number: Int) -> UUID {
        UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", number))!
    }

    /// Книга полки. `size` для EPUB — знаков (17 знаков в секунду: 25 500 — 25 минут).
    static func book(
        _ number: Int, _ title: String, authors: [String]? = nil, series: String? = nil, index: Double? = nil,
        language: String? = "ru", format: BookFormat = .epub, size: Int = 600_000, tags: [String]? = nil,
        added: Double = 100, opened: Double? = nil, progress: Double = 0, finished: Double? = nil, rating: Int? = nil
    ) -> BookRecord {
        var record = BookRecord(
            id: id(number), title: title, authors: authors ?? ["Автор \(number)"], series: series, seriesIndex: index,
            language: language, format: format, fileName: "book", fileSize: size, contentHash: "hash\(number)",
            hasCover: false, addedAt: daysAgo(added), openedAt: opened.map(daysAgo), progression: progress
        )
        record.tags = tags
        if progress > 0 { record.progressUpdatedAt = opened.map(daysAgo) }
        if let finished {
            record.finishedAt = daysAgo(finished)
            record.progression = 1
        }
        record.rating = rating
        return record
    }

    static func context(
        outlines: [UUID: BookOutline] = [:], history: [ReadingHistoryEntry] = [], vectors: [UUID: [Float]] = [:],
        difficulty: [UUID: ReadingDifficulty] = [:], lastRead: [UUID: Date] = [:]
    ) -> ReadNextContext {
        ReadNextContext(
            now: now, calendar: calendar, reading: ReadingProfile(charactersPerSecond: 17), outlines: outlines,
            lastRead: lastRead, difficulty: difficulty, readerLanguage: "ru", history: history, vectors: vectors
        )
    }

    static func pick(
        _ books: [BookRecord], _ request: ReadNextRequest = ReadNextRequest(), context: ReadNextContext = context(),
        excluding: Set<UUID> = [], limit: Int = ReadNext.pageSize
    ) -> ReadNext.Result {
        ReadNext.pick(books, request: request, context: context, excluding: excluding, limit: limit)
    }

    /// Пять глав по 60 000 знаков: «Глава 1» … «Глава 5».
    static let fiveChapters = BookOutline(
        spineCharacters: Array(repeating: 60_000, count: 5),
        toc: (0..<5).map { TOCEntry(title: "Глава \($0 + 1)", spineIndex: $0) }
    )

    // MARK: - Кандидаты

    @Test("Кандидаты: непрочитанные и брошенные; без дочитанных, спрятанных и открытых сегодня")
    func candidates() {
        var hidden = Self.book(3, "Не интересно")
        hidden.readNextMark = .notInterested
        var snoozed = Self.book(4, "Не сейчас")
        snoozed.readNextMark = .notNow(from: Self.daysAgo(10), calendar: Self.calendar)
        var expired = Self.book(5, "Не сейчас, но месяц прошёл")
        expired.readNextMark = .notNow(from: Self.daysAgo(31), calendar: Self.calendar)
        let books = [
            Self.book(1, "Новая"),
            Self.book(2, "Дочитанная", finished: 20, rating: 5),
            hidden, snoozed, expired,
            Self.book(6, "Открыта сегодня", opened: 0.1, progress: 0.3),
            Self.book(7, "Брошенная", opened: 180, progress: 0.34),
            Self.book(8, "Читаю", opened: 3, progress: 0.5),
            Self.book(9, "Почти дочитана", opened: 60, progress: 0.95),
            Self.book(10, "Две недели не открывали", opened: 14, progress: 0.5),
            Self.book(11, "Тринадцать дней", opened: 13, progress: 0.5),
            Self.book(12, "Только открыли сегодня", opened: 0.2),
        ]
        let pool = ReadNext.candidates(books, context: Self.context())
        let kinds = Dictionary(uniqueKeysWithValues: pool.list.map { ($0.book.title, $0.kind) })
        #expect(kinds == [
            "Новая": .unread, "Не сейчас, но месяц прошёл": .unread, "Брошенная": .abandoned, "Читаю": .inProgress,
            "Почти дочитана": .inProgress, "Две недели не открывали": .abandoned, "Тринадцать дней": .inProgress,
        ])
        #expect(pool.hidden == 2)

        // Начатые недавно — только с «продолжить начатое».
        let plain = Self.pick(books, limit: 10)
        #expect(Set(plain.picks.map(\.book.title)) == ["Новая", "Не сейчас, но месяц прошёл", "Брошенная", "Две недели не открывали"])
        #expect(plain.hidden == 2)
        let started = Self.pick(books, ReadNextRequest(moods: [.continueStarted]), limit: 10)
        #expect(Set(started.picks.map(\.book.title)) == ["Брошенная", "Читаю", "Почти дочитана", "Две недели не открывали", "Тринадцать дней"])
        // Брошенные — первыми: им «продолжить начатое» и нужно.
        #expect(started.picks.allSatisfy { $0.kind.isStarted })

        // Конец сессии на этом устройстве — тоже «трогали».
        let withSession = ReadNext.candidates(books, context: Self.context(lastRead: [Self.id(7): Self.daysAgo(2)]))
        #expect(withSession.list.first { $0.book.id == Self.id(7) }?.kind == .inProgress)
    }

    @Test("Брошенная: «бросили на 34 % полгода назад», глава, где остановились, и напоминание перед чтением")
    func abandoned() throws {
        let books = [Self.book(1, "Брошенная", opened: 180, progress: 0.34), Self.book(2, "Брошенная PDF", format: .pdf, opened: 40, progress: 0.2)]
        let result = Self.pick(books, context: Self.context(outlines: [Self.id(1): Self.fiveChapters]))
        let pick = try #require(result.picks.first { $0.book.id == Self.id(1) })
        #expect(pick.kind == .abandoned)
        #expect(pick.reasons.first == .abandoned(percent: 34, days: 180, chapter: "Глава 2"))
        #expect(pick.reasons.first?.text == "бросили на 34 % полгода назад — остановились в главе «Глава 2»")
        #expect(pick.remindsBeforeReading)
        let scan = try #require(result.picks.first { $0.book.id == Self.id(2) })
        #expect(scan.reasons.first == .abandoned(percent: 20, days: 40, chapter: nil))
        #expect(scan.reasons.first?.text == "бросили на 20 % 5 нед. назад")
        #expect(!scan.remindsBeforeReading, "у PDF нет карточки «Напомнить перед чтением»")
    }

    @Test("Цикл: следующая в начатом, первая в непочатом, не навязываем продолжение после оценки 2")
    func series() throws {
        let books = [
            Self.book(1, "Дюна", series: "Дюна", index: 1, finished: 30, rating: 5),
            Self.book(2, "Мессия Дюны", series: "Дюна", index: 2),
            Self.book(3, "Дети Дюны", series: "Дюна", index: 3),
            Self.book(4, "Последнее желание", series: "Ведьмак", index: 1),
            Self.book(5, "Меч предназначения", series: "Ведьмак", index: 2),
            Self.book(6, "Кровь эльфов", series: "Ведьмак", index: 3),
            Self.book(7, "Сага 1", series: "Сага", index: 1, finished: 30, rating: 2),
            Self.book(8, "Сага 2", series: "Сага", index: 2),
            Self.book(9, "Одиночка"),
        ]
        let pool = ReadNext.candidates(books, context: Self.context())
        let byTitle = Dictionary(uniqueKeysWithValues: pool.list.map { ($0.book.title, $0) })
        #expect(Set(byTitle.keys) == ["Мессия Дюны", "Последнее желание", "Сага 2", "Одиночка"])
        #expect(byTitle["Мессия Дюны"]?.kind == .nextInSeries)
        #expect(byTitle["Последнее желание"]?.kind == .unread)
        #expect(byTitle["Последнее желание"]?.seriesStart == true)
        #expect(byTitle["Сага 2"]?.kind == .unread)
        #expect(byTitle["Сага 2"]?.seriesStart == false)

        let result = Self.pick(books)
        let next = try #require(result.picks.first)
        #expect(next.book.title == "Мессия Дюны", "следующая в цикле с пятёркой — первой")
        #expect(next.reasons.first?.text == "следующая в цикле «Дюна»")
        // «Похожа на „Дюну“» — не повтор цикла.
        #expect(!next.reasons.contains { if case .sameAuthor = $0 { true } else { false } })

        let only = Self.pick(books, ReadNextRequest(moods: [.series]))
        #expect(Set(only.picks.map(\.book.title)) == ["Мессия Дюны", "Последнее желание", "Сага 2"])
        let start = try #require(only.picks.first { $0.book.title == "Последнее желание" })
        #expect(start.reasons.contains(.seriesStart(series: "Ведьмак")))
    }

    // MARK: - Сходство

    @Test("Похожа: тот же автор (имя в другом порядке), редкий общий жанр, оценка из истории, разонравившийся автор")
    func similarity() throws {
        let fillers = (20..<25).map { Self.book($0, "Фантастика \($0)", tags: ["фантастика"]) }
        let books = [
            Self.book(1, "Пикник на обочине", authors: ["Аркадий Стругацкий", "Борис Стругацкий"],
                      tags: ["фантастика", "сталкеры"], finished: 40, rating: 5),
            Self.book(2, "Трудно быть богом", authors: ["Стругацкий Аркадий"]),
            Self.book(3, "Метро 2033", authors: ["Дмитрий Глуховский"], tags: ["фантастика", "сталкеры", "постапокалипсис"]),
            Self.book(4, "Непобедимый", authors: ["Лем Станислав"]),
            Self.book(5, "Скука", authors: ["Иван Скучный"], finished: 50, rating: 1),
            Self.book(6, "Скука 2", authors: ["Иван Скучный"]),
            Self.book(7, "Нейтральная", authors: ["Пётр Средний"]),
        ] + fillers
        let history = [ReadingHistoryEntry(title: "Солярис", authors: ["Станислав Лем"], finishedAt: Self.daysAgo(400),
                                           rating: 5, source: "Goodreads")]
        let result = Self.pick(books, context: Self.context(history: history), limit: 20)
        let byTitle = Dictionary(uniqueKeysWithValues: result.picks.map { ($0.book.title, $0) })

        #expect(byTitle["Трудно быть богом"]?.reasons.first?.text
            == "того же автора, что и «Пикник на обочине», которой вы поставили 5")
        #expect(byTitle["Метро 2033"]?.reasons.first == .similar(title: "Пикник на обочине", rating: 5, genre: "сталкеры"))
        #expect(byTitle["Метро 2033"]?.reasons.first?.text
            == "похожа на «Пикник на обочине» (сталкеры), которой вы поставили 5")
        #expect(byTitle["Непобедимый"]?.reasons.first == .sameAuthor(title: "Солярис", rating: 5))
        let disliked = try #require(byTitle["Скука 2"]), neutral = try #require(byTitle["Нейтральная"])
        #expect(disliked.score < neutral.score)
        // Сходство поднимает книгу над нейтральной.
        #expect(try #require(byTitle["Трудно быть богом"]).score > neutral.score)
        #expect(result.picks.prefix(3).map(\.book.title).contains("Трудно быть богом"))
    }

    @Test("Сходство аннотаций: вектор близок к понравившейся — «похожа на» без жанра, выше в выдаче")
    func embeddings() throws {
        let books = [
            Self.book(1, "Любимая", authors: ["А"], finished: 30, rating: 5),
            Self.book(2, "Близкая по аннотации", authors: ["Б"]),
            Self.book(3, "Далёкая", authors: ["В"]),
        ]
        let vectors: [UUID: [Float]] = [Self.id(1): [1, 0, 0], Self.id(2): [0.9, 0.43589, 0], Self.id(3): [0, 1, 0]]
        let result = Self.pick(books, context: Self.context(vectors: vectors))
        #expect(result.picks.map(\.book.title) == ["Близкая по аннотации", "Далёкая"])
        #expect(result.picks.first?.reasons.first == .similar(title: "Любимая", rating: 5, genre: nil))
        // Без векторов — порядок по остальным признакам, причины сходства нет.
        let plain = Self.pick(books)
        #expect(!(plain.picks.first?.reasons.contains { if case .similar = $0 { true } else { false } } ?? true))
        #expect(ReadNext.Scorer.annotationPart(0.2) == 0)
        #expect(ReadNext.Scorer.annotationPart(0.9) == 0.6)
    }

    @Test("Векторы: центрирование по среднему и длина 1")
    func centering() throws {
        let a = UUID(), b = UUID(), c = UUID()
        let two = AnnotationVectors.centered([(a, [3, 4]), (b, [0, 2])])
        #expect(two[a] == [0.6, 0.8], "двух мало для среднего — только нормировка")
        let three = AnnotationVectors.centered([(a, [1, 0]), (b, [0, 1]), (c, [1, 1])])
        for vector in three.values {
            #expect(abs(vector.reduce(0) { $0 + $1 * $1 } - 1) < 1e-5)
        }
        #expect(ReadNext.cosine(try #require(three[a]), try #require(three[b])) < 0)
    }

    @Test("Векторы на устройстве: кэш по хешу аннотации (если у системы есть модель)")
    func onDeviceVectors() async throws {
        guard NLEmbedding.sentenceEmbedding(for: .english) != nil else { return }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("vectors-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        var space = Self.book(1, "Space", language: "en")
        space.annotation = "A crew of astronauts travels to a distant planet and discovers an ancient alien civilization."
        var ships = Self.book(2, "Ships", language: "en")
        ships.annotation = "Explorers fly a starship across the galaxy to meet extraterrestrial beings on another world."
        var cooking = Self.book(3, "Cooking", language: "en")
        cooking.annotation = "Simple recipes for soups, bread and pies that anyone can bake at home on a weekend."
        var short = Self.book(4, "Short", language: "en")
        short.annotation = "Too short."
        let vectors = AnnotationVectors(directory: directory)
        #expect(await vectors.compute(for: [space, ships, cooking, short], limit: 10) == 3)
        #expect(await vectors.compute(for: [space, ships, cooking], limit: 10) == 0, "уже в кэше")
        // Новый экземпляр читает кэш с диска.
        let found = await AnnotationVectors(directory: directory).vectors(for: [space, ships, cooking, short])
        #expect(found.count == 3)
        let near = ReadNext.cosine(try #require(found[space.id]), try #require(found[ships.id]))
        let far = ReadNext.cosine(try #require(found[space.id]), try #require(found[cooking.id]))
        #expect(near > far)
        // Правка аннотации — старый вектор не годится.
        space.annotation = "A completely different description of a quiet village and its gardens through the year."
        #expect(await AnnotationVectors(directory: directory).vectors(for: [space]).isEmpty)
    }

    // MARK: - Время, лёгкость, разнообразие

    @Test("Время: дочитаете за ~25 мин, до конца главы ~30 мин, длинная на 15 минут — ниже")
    func time() throws {
        let books = [
            Self.book(1, "Рассказ", size: 25_500),
            Self.book(2, "Брошенный роман", opened: 100, progress: 0.5),
            Self.book(3, "Толстый роман", size: 3_000_000),
        ]
        let context = Self.context(outlines: [Self.id(2): Self.fiveChapters])
        let result = Self.pick(books, ReadNextRequest(time: .halfHour), context: context)
        let byTitle = Dictionary(uniqueKeysWithValues: result.picks.map { ($0.book.title, $0) })
        #expect(byTitle["Рассказ"]?.reasons == [.finishFits(minutes: 25)])
        #expect(byTitle["Рассказ"]?.reasons.first?.text == "дочитаете за ~25 мин")
        #expect(byTitle["Брошенный роман"]?.reasons.count == 2)
        #expect(byTitle["Брошенный роман"]?.reasons.last == .chapterFits(minutes: 30))
        #expect(byTitle["Брошенный роман"]?.reasons.last?.text == "до конца главы ~30 мин")
        #expect(result.picks.last?.book.title == "Толстый роман")
        let minutes = try #require(byTitle["Рассказ"]?.minutesLeft)
        #expect(abs(minutes - 25) < 0.01)

        // «Покороче»: короткая выше, причина — сколько всего читать.
        let short = Self.pick(books, ReadNextRequest(moods: [.shorter]), context: context)
        #expect(short.picks.first?.book.title == "Рассказ")
        #expect(short.picks.first?.reasons.contains(.short(minutes: 25)) == true)
        #expect(ReadNextReason.short(minutes: 25).text == "всего ~25 мин чтения")
    }

    @Test("Полегче и посерьёзнее: жанры, длина; причины с жанром")
    func heaviness() throws {
        let books = [
            Self.book(1, "Смешная", size: 100_000, tags: ["юмор"]),
            Self.book(2, "Философская", size: 1_200_000, tags: ["философия"]),
            Self.book(3, "Комикс", format: .cbz, size: 1),
        ]
        let light = Self.pick(books, ReadNextRequest(moods: [.lighter]))
        #expect(light.picks.last?.book.title == "Философская")
        let funny = try #require(light.picks.first { $0.book.title == "Смешная" })
        #expect(funny.reasons.contains(.light("юмор")))
        #expect(ReadNextReason.light("юмор").text == "лёгкое чтение: юмор")
        let comic = try #require(light.picks.first { $0.book.title == "Комикс" })
        #expect(comic.reasons.contains(.light("комикс")))

        let serious = Self.pick(books, ReadNextRequest(moods: [.serious]))
        #expect(serious.picks.first?.book.title == "Философская")
        #expect(serious.picks.first?.reasons.contains(.serious("философия")) == true)
        #expect(ReadNextReason.serious("философия").text == "серьёзное чтение: философия")

        // Нон-фикшн (ADR-110) — посерьёзнее; исторический роман — нет.
        let history = [Self.book(1, "Нон-фикшн", size: 1_200_000, tags: ["История", "биография"]),
                       Self.book(2, "Исторический роман", size: 1_200_000, tags: ["история", "роман"])]
        let nonfiction = Self.pick(history, ReadNextRequest(moods: [.serious]))
        #expect(nonfiction.picks.first?.book.title == "Нон-фикшн")
        #expect(nonfiction.picks.first?.reasons.contains(.serious("история")) == true)
        #expect(!(nonfiction.picks.last?.reasons.contains { if case .serious = $0 { true } else { false } } ?? true))
        for tags in [["История", "биография"], ["история", "роман"], ["Научно-популярное", "фантастика"], ["детектив"], []] {
            let flags = tags.map { tag in
                ReadNext.Scorer.Markers(explicit: NonfictionGenre.explicit.contains { tag.lowercased().contains($0) },
                                        fiction: NonfictionGenre.fiction.contains { tag.lowercased().contains($0) },
                                        positive: NonfictionGenre.positive.contains { tag.lowercased().contains($0) })
            }
            #expect(ReadNext.Scorer.isNonfiction(flags) == NonfictionGenre.isLikely(tags: tags), "\(tags)")
        }
    }

    @Test("На иностранном: отбор по языку, сложность для читателя в причине")
    func foreign() throws {
        let books = [
            Self.book(1, "Русская"),
            Self.book(2, "English", language: "en-GB"),
            Self.book(3, "Deutsch", language: "de"),
        ]
        let result = Self.pick(books, ReadNextRequest(moods: [.foreign]),
                               context: Self.context(difficulty: [Self.id(2): .fit, Self.id(3): .hard]))
        #expect(result.picks.map(\.book.title) == ["English", "Deutsch"])
        let english = try #require(result.picks.first)
        #expect(english.reasons.first == .foreign(language: "en", level: .fit))
        #expect(!ReadNext.isForeign(books[0], readerLanguage: "ru-RU"))
        #expect(ReadNext.isForeign(books[1], readerLanguage: "ru"))
    }

    @Test("Разнообразие: не больше двух книг одного автора в выдаче, если есть другие")
    func diversity() {
        let liked = Self.book(1, "Любимая", authors: ["Дарья Донцова"], finished: 10, rating: 5)
        let same = (2..<9).map { Self.book($0, "Донцова \($0)", authors: ["Донцова Дарья"]) }
        let others = (20..<24).map { Self.book($0, "Другая \($0)") }
        let result = Self.pick([liked] + same + others)
        #expect(result.picks.count == 5)
        #expect(result.picks.filter { $0.book.authors == ["Донцова Дарья"] }.count == 2)
        #expect(result.picks.first?.book.authors == ["Донцова Дарья"])
        #expect(ReadNext.authorKey("Стругацкий Аркадий") == ReadNext.authorKey("Аркадий  Стругацкий"))
        #expect(ReadNext.authorKey("Пётр Иванов") == ReadNext.authorKey("Петр Иванов"))
    }

    @Test("Срок «дочитать к» — первой и первой причиной")
    func deadline() throws {
        var due = Self.book(2, "К сроку", added: 300)
        due.deadline = ReadingDeadline(date: Self.now.addingTimeInterval(10 * 86400), setAt: Self.daysAgo(5),
                                       startProgression: 0, calendar: Self.calendar)
        let books = [Self.book(1, "Свежая", added: 1), due, Self.book(3, "Дюна 2", series: "Дюна", index: 2),
                     Self.book(4, "Дюна 1", series: "Дюна", index: 1, finished: 10, rating: 5)]
        let pick = try #require(Self.pick(books).picks.first)
        #expect(pick.book.title == "К сроку")
        guard case .deadline? = pick.reasons.first else { Issue.record("первая причина — срок"); return }
        #expect(pick.reasons.first?.text.hasPrefix("дочитать к ") == true)
    }

    // MARK: - Пустая выдача и «Ещё варианты»

    @Test("Пусто: нечего читать, отбор по виду и настроению, всё показано; «Ещё варианты» без повторов")
    func empties() {
        let finished = [Self.book(1, "Дочитана", finished: 3, rating: 4)]
        #expect(Self.pick(finished).empty == .nothingToRead)
        let shelf = (1...8).map { Self.book($0, "Книга \($0)", added: Double($0)) }
        #expect(Self.pick(shelf, ReadNextRequest(formats: [.audio])).empty == .filteredOut(.formats))
        #expect(Self.pick(shelf, ReadNextRequest(moods: [.foreign])).empty == .filteredOut(.mood(.foreign)))
        #expect(Self.pick(shelf, ReadNextRequest(moods: [.continueStarted])).empty == .filteredOut(.mood(.continueStarted)))
        #expect(Self.pick(shelf, ReadNextRequest(formats: [.text, .audio])).picks.count == 5)

        let first = Self.pick(shelf)
        #expect(first.picks.count == 5)
        #expect(first.matching == 8)
        #expect(first.empty == nil)
        let more = Self.pick(shelf, excluding: Set(first.picks.map(\.id)))
        #expect(more.picks.count == 3)
        #expect(Set(more.picks.map(\.id)).isDisjoint(with: first.picks.map(\.id)))
        let done = Self.pick(shelf, excluding: Set(shelf.map(\.id)))
        #expect(done.empty == .exhausted)
        #expect(done.matching == 8)

        // Все спрятаны — «нечего читать», а спрятанные посчитаны.
        let marked = shelf.map { book -> BookRecord in
            var book = book
            book.readNextMark = .notInterested
            return book
        }
        let hidden = Self.pick(marked)
        #expect(hidden.empty == .nothingToRead)
        #expect(hidden.hidden == 8)
    }

    @Test("Детерминированно: порядок книг на входе не меняет выдачу и причины")
    func deterministic() {
        let books = Self.syntheticShelf(count: 400)
        let request = ReadNextRequest(time: .hour, moods: [.lighter])
        let a = Self.pick(books, request)
        let b = Self.pick(books.reversed(), request)
        let c = Self.pick(books.shuffled(), request)
        #expect(a.picks.map(\.id) == b.picks.map(\.id))
        #expect(a.picks.map(\.id) == c.picks.map(\.id))
        #expect(a.picks.map(\.reasons) == c.picks.map(\.reasons))
        #expect(a.picks.allSatisfy { (1...2).contains($0.reasons.count) })
    }

    // MARK: - Тексты

    @Test("Давность, минуты и причины словами")
    func texts() {
        let cases: [(Int, String)] = [
            (0, "сегодня"), (1, "вчера"), (5, "5 дн. назад"), (20, "2 нед. назад"), (90, "3 мес. назад"),
            (180, "полгода назад"), (300, "10 мес. назад"), (400, "год назад"), (600, "полтора года назад"), (800, "2 г. назад"),
        ]
        for (days, text) in cases { #expect(ReadNextText.ago(days: days) == text) }
        #expect(ReadNextText.rounded(minutes: 7.4) == 7)
        #expect(ReadNextText.rounded(minutes: 23) == 25)
        #expect(ReadNextText.rounded(minutes: 94) == 90)
        #expect(ReadNextText.rounded(minutes: 200) == 210)
        #expect(ReadNextText.days(from: Self.now.addingTimeInterval(-13 * 3600), to: Self.now, calendar: Self.calendar) == 1,
                "вчера вечером — вчера")
        #expect(ReadNextReason.nextInSeries(series: "Дюна").text == "следующая в цикле «Дюна»")
        #expect(ReadNextReason.abandoned(percent: 34, days: 180, chapter: nil).text == "бросили на 34 % полгода назад")
        #expect(ReadNextReason.abandoned(percent: 34, days: nil, chapter: nil).text == "бросили на 34 % давно")
        #expect(ReadNextReason.inProgress(percent: 60, chapter: "Глава 4").text == "прочитано 60 %, сейчас глава «Глава 4»")
        #expect(ReadNextReason.similar(title: "Дюна", rating: 4, genre: nil).text == "похожа на «Дюна», которой вы поставили 4")
        #expect(ReadNextReason.finishFits(minutes: 80).text == "дочитаете за ~1 ч 20 мин")
        #expect(ReadNextReason.added(days: 1).text == "добавили вчера")
    }

    // MARK: - Запрос

    @Test("Запрос: противоположные настроения, все три вида — любой, хранение и неизвестные значения")
    func request() throws {
        var request = ReadNextRequest()
        request.toggle(.lighter)
        request.toggle(.serious)
        #expect(request.moods == [.serious])
        request.toggle(.serious)
        #expect(request.moods.isEmpty)
        request.toggle(.text)
        request.toggle(.audio)
        #expect(request.formats == [.text, .audio])
        request.toggle(.comic)
        #expect(request.formats.isEmpty)
        #expect(ReadNextRequest(moods: [.lighter, .serious]).moods == [.lighter])

        let suite = "readnext-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(ReadNextRequest.load(defaults: defaults) == ReadNextRequest())
        let saved = ReadNextRequest(time: .evening, moods: [.series, .shorter], formats: [.audio])
        saved.save(defaults: defaults)
        #expect(ReadNextRequest.load(defaults: defaults) == saved)

        let future = Data(#"{"time":"week","moods":["lighter","sleepy"],"formats":["vr","comic"]}"#.utf8)
        let decoded = try JSONDecoder().decode(ReadNextRequest.self, from: future)
        #expect(decoded == ReadNextRequest(time: .any, moods: [.lighter], formats: [.comic]))
        #expect(ReadNextRequest.Format.of(Self.book(1, "x", format: .cbz)) == .comic)
        #expect(ReadNextRequest.Format.of(Self.book(1, "x", format: .audio)) == .audio)
    }

    // MARK: - Пометки и синхронизация

    @Test("«Не сейчас» прячет на 30 дней, «Не интересно» — навсегда")
    func marks() {
        let snooze = ReadNextMark.notNow(from: Self.now, calendar: Self.calendar)
        #expect(snooze.hides(at: Self.now.addingTimeInterval(29 * 86400)))
        #expect(!snooze.hides(at: Self.now.addingTimeInterval(31 * 86400)))
        #expect(!snooze.isPermanent)
        #expect(ReadNextMark.notInterested.hides(at: .distantFuture))
        #expect(ReadNextMark.notInterested.isPermanent)
    }

    @Test("Хранилище: пометка пишется в запись и переживает перечитывание; синхронизация — свежая правка")
    func store() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("readnext-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LibraryStore(root: root)
        guard case .imported(let book) = try await store.importBook(from: CorpusTests.directory.appendingPathComponent("fb2-utf8.fb2")) else {
            Issue.record("книга не добавилась"); return
        }
        await store.setReadNextMark(bookID: book.id, .notInterested, at: Self.now)
        #expect(await store.hiddenFromReadNext().map(\.id) == [book.id])
        let reread = try #require(await LibraryStore(root: root).book(id: book.id))
        #expect(reread.readNextMark == .notInterested)
        #expect(reread.readNextMarkUpdatedAt == Self.now)
        await store.setReadNextMark(bookID: book.id, nil, at: Self.now.addingTimeInterval(60))
        #expect(await store.hiddenFromReadNext().isEmpty)
        #expect(await store.book(id: book.id)?.readNextMarkUpdatedAt == Self.now.addingTimeInterval(60))

        let context = await store.readNextContext(now: Self.now, calendar: Self.calendar, readerLanguage: "ru")
        #expect(context.readerLanguage == "ru")
        #expect(context.now == Self.now)

        let older = SyncedReadNextMark(mark: .notInterested, updatedAt: Self.daysAgo(2))
        let newer = SyncedReadNextMark(mark: nil, updatedAt: Self.daysAgo(1))
        let state = BookSyncState(bookHash: "h", title: "", deviceID: "x", deviceName: "", progress: nil,
                                  annotations: BookAnnotations(), readNext: newer)
        #expect(SyncMerge.readNextMark(local: older, remote: [state]) == newer)
        #expect(SyncMerge.readNextMark(local: nil, remote: []) == nil)
    }

    @Test("Синхронизация: «Не интересно» переезжает на другое устройство, снятие — тоже")
    func sync() async throws {
        let pair = try await SyncTests.Pair.make()
        defer { try? FileManager.default.removeItem(at: pair.root) }
        await pair.phone.setReadNextMark(bookID: pair.phoneBook.id, .notInterested)
        _ = await pair.phoneEngine.syncAll()
        _ = await pair.macEngine.syncAll()
        #expect(await pair.mac.book(id: pair.macBook.id)?.readNextMark == .notInterested)

        await pair.mac.setReadNextMark(bookID: pair.macBook.id, nil, at: Date().addingTimeInterval(5))
        _ = await pair.macEngine.syncAll()
        _ = await pair.phoneEngine.syncAll()
        #expect(await pair.phone.book(id: pair.phoneBook.id)?.readNextMark == nil)
        _ = await pair.macEngine.syncAll()
        #expect(await pair.mac.book(id: pair.macBook.id)?.readNextMark == nil)
    }

    // MARK: - Скорость

    /// Синтетическая полка: авторы, циклы, жанры, оценки, начатые и брошенные — детерминированно.
    static func syntheticShelf(count: Int) -> [BookRecord] {
        let genres = ["фантастика", "детектив", "юмор", "философия", "история", "роман", "фэнтези", "триллер",
                      "поэзия", "классическая проза", "биография", "приключения", "антиутопия", "психология"]
        var state: UInt64 = 42
        func next(_ bound: Int) -> Int {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int((state >> 33) % UInt64(bound))
        }
        return (0..<count).map { index in
            let roll = next(100)
            let tags = [genres[next(genres.count)], genres[next(genres.count)]]
            var record = book(
                10_000 + index, "Книга \(index)", authors: ["Автор \(next(count / 6 + 1))"],
                series: index % 7 == 0 ? "Цикл \(next(count / 20 + 1))" : nil, index: Double(next(6) + 1),
                language: roll < 8 ? "en" : "ru", format: roll < 5 ? .audio : roll < 10 ? .cbz : .epub,
                size: 20_000 + next(2_000_000), tags: tags, added: Double(next(900) + 1),
                opened: roll < 40 ? Double(next(600) + 1) : nil,
                progress: roll < 25 ? Double(next(95) + 2) / 100 : 0,
                finished: roll >= 85 ? Double(next(800) + 1) : nil, rating: roll >= 85 ? next(5) + 1 : nil
            )
            if record.format.isAudio { record.audioDuration = Double(3600 + next(40) * 1800) }
            return record
        }
    }

    @Test("Полка на 3000 книг: выдача и «Ещё варианты» — быстро")
    func shelf3000() {
        let books = Self.syntheticShelf(count: 3000)
        var vectors: [UUID: [Float]] = [:]
        for (index, book) in books.enumerated() where index % 2 == 0 {
            var vector = (0..<512).map { Float(sin(Double(index * 7 + $0))) }
            let length = sqrt(vector.reduce(0) { $0 + $1 * $1 })
            vector = vector.map { $0 / length }
            vectors[book.id] = vector
        }
        let context = Self.context(vectors: vectors)
        let requests = [
            ReadNextRequest(),
            ReadNextRequest(time: .halfHour, moods: [.lighter, .shorter]),
            ReadNextRequest(time: .evening, moods: [.serious, .series], formats: [.text]),
        ]
        // Время ЦП этого потока: тесты идут параллельно, стенные часы меряют и соседей.
        var worst = 0.0
        for request in requests {
            let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            let first = ReadNext.pick(books, request: request, context: context)
            #expect(first.picks.count == ReadNext.pageSize)
            _ = ReadNext.pick(books, request: request, context: context, excluding: Set(first.picks.map(\.id)))
            worst = max(worst, Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start) / 2e9)
        }
        print(String(format: "ReadNext 3000 книг, худшая выдача: %.0f мс ЦП", worst * 1000))
        // Отладочная сборка; выпускная в разы быстрее (mbook-dump --read-next --synth 3000).
        #expect(worst < 2)
    }
}
