import Foundation
import Testing
@testable import MBookLibrary

@Suite("Импорт истории чтения: CSV, Goodreads, StoryGraph, LiveLib")
struct ReadingImportTests {
    static let directory = Bundle.module.resourceURL!.appendingPathComponent("Fixtures/ReadingImport")

    static func fixture(_ name: String) throws -> Data {
        try Data(contentsOf: directory.appendingPathComponent(name))
    }

    static func day(_ year: Int, _ month: Int, _ day: Int) -> DateComponents {
        DateComponents(year: year, month: month, day: day)
    }

    static func components(_ date: Date?) -> DateComponents? {
        date.map { Calendar.current.dateComponents([.year, .month, .day], from: $0) }
    }

    // MARK: - CSV

    @Test("CSV: кавычки, «\"\"» внутри, перевод строки внутри поля, CRLF")
    func quotedFields() {
        let text = "a,b,c\r\n1,\"x, y\",\"он сказал \"\"да\"\"\"\r\n2,\"строка\nвторая\",\r\n"
        let table = CSVTable(text: text)
        #expect(table.delimiter == ",")
        #expect(table.header == ["a", "b", "c"])
        #expect(table.rows == [["1", "x, y", "он сказал \"да\""], ["2", "строка\nвторая", ""]])
    }

    @Test("CSV: разделитель — точка с запятой или табуляция, пустые строки пропускаются")
    func delimiters() {
        #expect(CSVTable(text: "Название;Автор\nМы;Замятин\n\n").rows == [["Мы", "Замятин"]])
        #expect(CSVTable(text: "Название;Автор\n").delimiter == ";")
        #expect(CSVTable(text: "a\tb\tc\n1\t2\t3").delimiter == "\t")
        #expect(CSVTable(text: "\"a;b\",c\n").delimiter == ",", "точка с запятой в кавычках не считается")
    }

    @Test("CSV: UTF-8 с BOM, Windows-1251, кавычка посреди поля и Excel-обёртка ISBN")
    func encodings() throws {
        let bom = Data([0xEF, 0xBB, 0xBF]) + Data("Title,Author\nМы,Замятин\n".utf8)
        #expect(CSVTable(data: bom).header == ["Title", "Author"])
        let cp1251 = try #require("Название;Автор\nМы;Евгений Замятин\n".data(using: .windowsCP1251))
        #expect(CSVTable(data: cp1251).rows == [["Мы", "Евгений Замятин"]])
        let table = CSVTable(text: "ISBN,Title\n=\"0441013597\",Dune\n")
        #expect(table.rows[0][0] == "=\"0441013597\"")
        #expect(table.value(table.rows[0], "isbn") == "0441013597")
    }

    // MARK: - Форматы

    @Test("Goodreads: статусы, даты, оценки, ISBN-10 в ISBN-13, отзыв без тегов, полки")
    func goodreads() throws {
        let export = try ReadingExport.parse(Self.fixture("goodreads_library_export.csv"))
        #expect(export.service == .goodreads)
        #expect(export.books.count == 6)
        let dune = try #require(export.books.first)
        #expect(dune.id == "goodreads:234225")
        #expect(dune.status == .read)
        #expect(dune.authors == ["Frank Herbert"])
        #expect(dune.isbn == "9780441013593")
        #expect(dune.rating == 5)
        #expect(Self.components(dune.finishedAt) == Self.day(2021, 3, 14))
        #expect(dune.review == "Пустыня и пряность.\n\nПеречитаю.")
        #expect(dune.shelves == ["favorites", "sci-fi"])

        let hobbit = export.books[2]
        #expect(hobbit.status == .toRead)
        #expect(hobbit.rating == nil, "0 — не оценена")
        #expect(hobbit.isbn == nil)
        #expect(hobbit.shelves.isEmpty, "to-read — не своя полка")
        #expect(export.books[3].status == .reading)
        #expect(export.books[4].review == "Первая строка\nвторая строка с \"кавычками\"")
        #expect(export.books[5].status == .read && export.books[5].finishedAt == nil, "прочитана, дата неизвестна")
    }

    @Test("StoryGraph: четверти звёзд, последнее прочтение, брошенные")
    func storyGraph() throws {
        let export = try ReadingExport.parse(Self.fixture("storygraph_export.csv"))
        #expect(export.service == .storyGraph)
        #expect(export.books.map(\.status) == [.read, .toRead, .didNotFinish, .read])
        let hailMary = export.books[0]
        #expect(hailMary.rating == 5, "4.75 округляется до 5")
        #expect(hailMary.isbn == "9780593135204")
        #expect(Self.components(hailMary.finishedAt) == Self.day(2023, 2, 1))
        #expect(hailMary.shelves == ["sci-fi", "space"])
        let klara = export.books[3]
        #expect(klara.rating == 4, "3.5 — половинка вверх")
        #expect(Self.components(klara.finishedAt) == Self.day(2022, 12, 5), "конец последнего прочтения")
        #expect(export.books[2].rating == 2)
    }

    @Test("LiveLib: Windows-1251, «;», «Март 2024 г.», статус из имени файла, половинки оценок")
    func liveLib() throws {
        let name = "livelib-reader-read-28.09.2026.csv"
        let export = try ReadingExport.parse(Self.fixture(name), fileName: name)
        #expect(export.service == .liveLib)
        #expect(export.books.map(\.title) == ["Пикник на обочине", "Мы", "Трудно быть богом"])
        let picnic = export.books[0]
        #expect(picnic.authors == ["Аркадий Стругацкий", "Борис Стругацкий"])
        #expect(picnic.status == .read)
        #expect(picnic.rating == 5)
        #expect(picnic.isbn == "9785170903686")
        #expect(Self.components(picnic.finishedAt) == Self.day(2024, 3, 1))
        #expect(Self.components(export.books[1].finishedAt) == Self.day(2023, 12, 1))
        #expect(export.books[2].rating == 4)

        #expect(ReadingExport.liveLibStatus(fileName: "livelib-reader-wish-28.09.2026.csv") == .toRead)
        #expect(ReadingExport.liveLibStatus(fileName: "livelib-reader-reading-1.csv") == .reading)
    }

    @Test("LiveLib через табуляцию: статус в колонке, ссылка — ключ")
    func liveLibTabs() throws {
        let export = try ReadingExport.parse(Self.fixture("livelib-backup.tsv"))
        #expect(export.service == .liveLib)
        #expect(export.books.map(\.status) == [.read, .toRead])
        #expect(export.books[0].id == "livelib:https://www.livelib.ru/book/1000000001-solyaris")
        #expect(Self.components(export.books[0].finishedAt) == Self.day(2022, 5, 12))
    }

    @Test("Чужой CSV — понятная ошибка")
    func unknownFormat() {
        #expect(throws: ReadingExport.ParseError.unknownFormat) {
            try ReadingExport.parse(Data("date,amount\n2024-01-01,10\n".utf8))
        }
    }

    @Test("Шкалы оценок и имена авторов")
    func fields() {
        #expect(ReadingExport.rating("0") == nil)
        #expect(ReadingExport.rating("3,25") == 3)
        #expect(ReadingExport.rating("8") == 4, "десятибалльная шкала")
        #expect(ReadingExport.splitNames("Herbert, Frank") == ["Frank Herbert"])
        #expect(ReadingExport.splitNames("Brian Herbert, Kevin J. Anderson") == ["Brian Herbert", "Kevin J. Anderson"])
    }

    // MARK: - Сопоставление

    @Test("Сопоставление: без регистра, серии в скобках, ё, подзаголовка; фамилия в любом порядке; ISBN")
    func matching() {
        func key(_ title: String, _ authors: [String], isbn: String? = nil) -> BookMatching.Key {
            BookMatching.Key(title: title, authors: authors, isbn: isbn)
        }
        #expect(BookMatching.matches(key("The Hunger Games (The Hunger Games, #1)", ["Suzanne Collins"]),
                                     key("Hunger games", ["Collins, Suzanne"])))
        #expect(BookMatching.matches(key("Ёжик в тумане", ["Козлов Сергей"]), key("ежик в тумане", ["Сергей Козлов"])))
        #expect(BookMatching.matches(key("Sapiens: A Brief History of Humankind", ["Yuval Noah Harari"]),
                                     key("Sapiens", ["Harari"])))
        #expect(BookMatching.matches(key("Дюна", ["Фрэнк Герберт"]), key("Дюна", ["Герберт Ф."])), "инициалы — не фамилия")
        #expect(!BookMatching.matches(key("Солярис", ["Станислав Лем"]), key("Солярис", ["Другой Автор"])))
        #expect(!BookMatching.matches(key("Дом", []), key("Дом", [])), "короткое название без автора — не повод")
        #expect(BookMatching.matches(key("Другое название", ["X"], isbn: "0441013597"), key("Dune", ["Y"], isbn: "978-0-441-01359-3")))
        #expect(BookMatching.normalizedISBN("0-8044-2957-X") == "9780804429573")
        #expect(BookMatching.titleWithoutSeries("The Hunger Games (The Hunger Games, #1)") == "The Hunger Games")
        #expect(BookMatching.stableID("goodreads:1") == BookMatching.stableID("goodreads:1"))
    }

    static func book(_ title: String, _ authors: [String], progression: Double = 0, rating: Int? = nil,
                     finishedAt: Date? = nil) -> BookRecord {
        var record = BookRecord(title: title, authors: authors, format: .epub, fileName: "original.epub", fileSize: 1,
                                contentHash: UUID().uuidString, hasCover: false, progression: progression)
        record.rating = rating
        record.finishedAt = finishedAt
        return record
    }

    @Test("План: заполнить пустое, конфликты, «Хочу прочитать», история, брошенные")
    func plan() throws {
        let export = try ReadingExport.parse(Self.fixture("goodreads_library_export.csv"))
        let dune = Self.book("Дюна", ["Фрэнк Герберт"])
        let duneEN = Self.book("Dune", ["Frank Herbert"])
        let hunger = Self.book("The Hunger Games", ["Suzanne Collins"], progression: 0.4)
        let master = Self.book("Мастер и Маргарита", ["Булгаков Михаил Афанасьевич"], rating: 4)
        let plan = ReadingImporter.plan(export, books: [dune, duneEN, hunger, master], wishlist: [], history: [])

        #expect(Set(plan.matched.map(\.book.id)) == [duneEN.id, hunger.id, master.id], "по-русски «Дюна» — другое название")
        let duneChanges = try #require(plan.matched.first { $0.book.id == duneEN.id }).changes
        #expect(Set(duneChanges.map(\.field)) == [.finished, .rating, .review])
        #expect(duneChanges.allSatisfy { !$0.isConflict }, "у книги ничего не заполнено — только заполняем")

        #expect(Set(plan.conflicts.map(\.field)) == [.finished, .rating],
                "«Голодные игры» начаты (40 %), у «Мастера» своя оценка")
        #expect(plan.conflicts.first { $0.field == .rating }?.current == "★★★★")
        #expect(plan.fills.contains { $0.bookID == master.id && $0.field == .review })

        #expect(plan.wishlist.map(\.title) == ["The Hobbit", "The Martian"])
        #expect(plan.wishlist.allSatisfy { $0.recommendedBy == "Goodreads" })
        #expect(plan.history.map(\.title) == ["1984"])
        #expect(plan.history.first?.finishedAt == nil)
        #expect(plan.shelves == ["favorites": [duneEN.id], "sci-fi": [duneEN.id, master.id]])
    }

    @Test("Применение: пустое заполняется, заполненное — только по согласию; повторный импорт ничего не меняет")
    func applyIsIdempotent() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("reading-import-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LibraryStore(root: root)
        let dune = Self.book("Dune", ["Frank Herbert"])
        let master = Self.book("Мастер и Маргарита", ["Михаил Булгаков"], rating: 4)
        await store.load()
        await store.appendForTests([dune, master])

        let export = try ReadingExport.parse(Self.fixture("goodreads_library_export.csv"))
        let plan = await store.planReadingImport(export)
        let report = try await store.applyReadingImport(plan, shelvesAsCollections: true)
        #expect(report.updatedBooks == 2)
        #expect(report.wishlist == 2, "The Hobbit и The Martian")
        #expect(report.history == 2, "«Голодные игры» и «1984» — прочитаны, файла нет")
        #expect(report.collections == 2)

        let books = await store.books()
        let savedDune = try #require(books.first { $0.id == dune.id })
        #expect(savedDune.rating == 5)
        #expect(Self.components(savedDune.finishedAt) == Self.day(2021, 3, 14))
        #expect(savedDune.reviewUpdatedAt != nil, "уйдёт в синхронизацию")
        let savedMaster = try #require(books.first { $0.id == master.id })
        #expect(savedMaster.rating == 4, "своя оценка не затёрта без спроса")
        #expect(savedMaster.review?.hasPrefix("Первая строка") == true)

        let history = await store.readingHistory()
        #expect(history.map(\.title) == ["The Hunger Games", "1984"], "серия в скобках из названия убрана")

        // Тот же файл ещё раз: нового нет, конфликт остаётся конфликтом.
        let again = await store.planReadingImport(export)
        #expect(again.fills.isEmpty)
        #expect(again.wishlist.isEmpty && again.history.isEmpty)
        #expect(again.conflicts.map(\.field) == [.rating])
        #expect(again.alreadyKnown == 4)

        // Согласились заменить — оценка из файла.
        _ = try await store.applyReadingImport(again, replacing: Set(again.conflicts.map(\.id)))
        #expect(await store.book(id: master.id)?.rating == 5)
        #expect(await store.planReadingImport(export).isEmpty)
        #expect(await store.collections().count == 2)
    }

    @Test("Удалённое после импорта не возвращается повторным импортом")
    func deletedStaysDeleted() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("reading-import-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LibraryStore(root: root)
        let export = try ReadingExport.parse(Self.fixture("storygraph_export.csv"))
        _ = try await store.applyReadingImport(await store.planReadingImport(export))
        let wish = try #require(await store.wishlist().first)
        try await store.deleteWishlistItems([wish.id])
        let plan = await store.planReadingImport(export)
        #expect(plan.wishlist.isEmpty)
        #expect(plan.skipped.contains { $0.title == "Circe" })
    }

    @Test("Одна книга из двух сервисов в истории не удваивается")
    func crossServiceHistory() throws {
        let goodreads = ImportedBook(id: "goodreads:1", title: "Solaris", authors: ["Stanisław Lem"], status: .read,
                                     finishedAt: Date(), shelves: [])
        let existing = ReadingHistoryEntry(title: "Solaris", authors: ["Lem, Stanislaw"], source: "StoryGraph")
        let plan = ReadingImporter.plan(ReadingExport(service: .goodreads, books: [goodreads]), books: [],
                                        wishlist: [], history: [existing])
        #expect(plan.history.isEmpty)
        #expect(plan.alreadyKnown == 1)
    }

    @Test("Итоги года и цель: книги без файла считаются, время — нет")
    func yearRecapWithHistory() {
        let calendar = Calendar.current
        let date = calendar.date(from: DateComponents(year: 2023, month: 6, day: 1, hour: 12))!
        let history = [
            ReadingHistoryEntry(title: "Мы", authors: ["Евгений Замятин"], finishedAt: date, rating: 5, source: "LiveLib"),
            ReadingHistoryEntry(title: "Без даты", authors: [], source: "LiveLib"),
        ]
        let recap = YearRecap.make(year: 2023, books: [], sessions: [], highlights: [:], goal: 10, history: history)
        #expect(recap.finished.map(\.book.title) == ["Мы"])
        #expect(recap.finished.first?.withoutFile == true)
        #expect(recap.totalSeconds == 0)
        #expect(recap.topAuthors.first?.name == "Евгений Замятин")
        #expect(YearRecap.finishedCount(year: 2023, books: [], sessions: [], history: history) == 1)
        #expect(YearRecap.years(sessions: [], history: history, now: date).contains(2023))
    }
}

extension LibraryStore {
    /// Книги без файлов — для тестов сопоставления.
    func appendForTests(_ books: [BookRecord]) {
        records += books
        try? save()
    }
}
