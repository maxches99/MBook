import Foundation
import MBookDomain
@testable import MBookLibrary
import Testing

@Suite("Полка")
struct ShelfTests {
    static func book(_ title: String, _ author: String, progress: Double = 0, added: Double, opened: Double? = nil,
                     series: String? = nil, index: Double? = nil) -> BookRecord {
        BookRecord(title: title, authors: [author], series: series, seriesIndex: index, format: .fb2,
                   fileName: "x.fb2", fileSize: 1, contentHash: title, hasCover: false,
                   addedAt: Date(timeIntervalSince1970: added),
                   openedAt: opened.map { Date(timeIntervalSince1970: $0) }, progression: progress)
    }

    static let books = [
        book("«Мессия Дюны»", "Фрэнк Герберт", progress: 0.4, added: 10, opened: 50, series: "Дюна", index: 2),
        book("Дюна", "Фрэнк Герберт", progress: 1.0, added: 20, series: "Дюна", index: 1),
        book("Шинель", "Николай Гоголь", added: 30),
        book("Евгений Онегин", "Александр Сергеевич Пушкин", progress: 0.1, added: 40),
    ]

    @Test("Запомненная полка: пересчёт только при смене данных, порядка, отбора или поиска")
    func arrangementIsCached() {
        var arrangement = Shelf.Arrangement()
        func titles(_ books: [BookRecord], revision: Int, sort: Shelf.Sort = .title, query: String = "") -> [String] {
            arrangement.books(books, revision: revision, sort: sort, filter: .all, query: query, collections: [], smart: [])
                .map(\.title)
        }
        let first = titles(Self.books, revision: 1)
        #expect(first == ["Дюна", "Евгений Онегин", "«Мессия Дюны»", "Шинель"])
        // Та же версия данных — берётся запомненное, даже если передан другой список.
        #expect(titles([Self.books[0]], revision: 1) == first)
        // Новая версия данных, другой порядок и поиск — считается заново.
        #expect(titles([Self.books[0]], revision: 2) == ["«Мессия Дюны»"])
        #expect(titles(Self.books, revision: 2, sort: .added).first == "Евгений Онегин")
        #expect(titles(Self.books, revision: 2, sort: .added, query: "шинель") == ["Шинель"])
    }

    @Test("Сортировка: недавние, название без кавычек, автор по фамилии и номеру в серии, прогресс")
    func sorting() {
        let titles = { (sort: Shelf.Sort) in Shelf.arrange(Self.books, sort: sort).map(\.title) }
        #expect(titles(.recent) == ["«Мессия Дюны»", "Евгений Онегин", "Шинель", "Дюна"])
        #expect(titles(.added) == ["Евгений Онегин", "Шинель", "Дюна", "«Мессия Дюны»"])
        #expect(titles(.title) == ["Дюна", "Евгений Онегин", "«Мессия Дюны»", "Шинель"])
        #expect(titles(.author) == ["Дюна", "«Мессия Дюны»", "Шинель", "Евгений Онегин"])
        #expect(titles(.progress).prefix(3) == ["Дюна", "«Мессия Дюны»", "Евгений Онегин"])
    }

    @Test("Фильтры и поиск без учёта регистра и «ё»")
    func filtering() {
        let titles = { (filter: Shelf.Filter, query: String) in
            Set(Shelf.arrange(Self.books, sort: .title, filter: filter, query: query).map(\.title))
        }
        #expect(titles(.reading, "") == ["«Мессия Дюны»", "Евгений Онегин"])
        #expect(titles(.finished, "") == ["Дюна"])
        #expect(titles(.unread, "") == ["Шинель"])
        #expect(titles(.series("Дюна"), "") == ["Дюна", "«Мессия Дюны»"])
        #expect(titles(.all, "пушкин") == ["Евгений Онегин"])
        #expect(titles(.all, "ДЮН") == ["Дюна", "«Мессия Дюны»"])
        #expect(Shelf.series(in: Self.books) == ["Дюна"])
    }

    @Test("Коллекции и правка метаданных сохраняются; удалённая книга уходит из коллекций")
    func collections() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("shelf-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LibraryStore(root: root)
        let url = root.appendingPathComponent("book.epub")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try EPUBTests.makeEPUB().write(to: url)
        guard case .imported(var record) = try await store.importBook(from: url) else {
            Issue.record("книга не импортировалась")
            return
        }

        let shelf = try await store.createCollection(named: "Перечитать")
        try await store.setBook(record.id, in: shelf.id, member: true)
        let reopened = LibraryStore(root: root)
        #expect(await reopened.collections().first?.bookIDs == [record.id])
        #expect(Shelf.arrange(await reopened.books(), sort: .title, filter: .collection(shelf.id),
                              collections: await reopened.collections()).count == 1)

        record.title = "Исправленное название"
        record.authors = ["Автор Исправленный"]
        record.series = "Цикл"
        try await store.update(record)
        #expect(await LibraryStore(root: root).book(id: record.id)?.title == "Исправленное название")

        await store.delete(record)
        #expect(await LibraryStore(root: root).collections().first?.bookIDs.isEmpty == true)
    }
}

@Suite("Серии и конец книги")
struct SeriesTests {
    static let series = [
        ShelfTests.book("Дети Дюны", "Фрэнк Герберт", added: 1, series: "Дюна", index: 3),
        ShelfTests.book("Дюна", "Фрэнк Герберт", progress: 1.0, added: 2, series: "Дюна", index: 1),
        ShelfTests.book("Мессия Дюны", "Фрэнк Герберт", progress: 0.2, added: 3, series: " Дюна ", index: 2),
        ShelfTests.book("Бог-император Дюны", "Фрэнк Герберт", added: 4, series: "дюна", index: nil),
        ShelfTests.book("Солярис", "Станислав Лем", added: 5),
    ]

    @Test("Серия по порядку: по номеру, без номера — в конце; пробелы и регистр не мешают")
    func order() {
        let dune = Self.series[1]
        #expect(Shelf.seriesBooks(of: dune, in: Self.series).map(\.title)
            == ["Дюна", "Мессия Дюны", "Дети Дюны", "Бог-император Дюны"])
        #expect(Shelf.seriesBooks(of: Self.series[4], in: Self.series).isEmpty)
    }

    @Test("Дальше — следующая недочитанная книга серии")
    func next() {
        #expect(Shelf.nextInSeries(after: Self.series[1], in: Self.series)?.title == "Мессия Дюны")
        var books = Self.series
        books[2].finishedAt = Date()
        #expect(Shelf.nextInSeries(after: books[1], in: books)?.title == "Дети Дюны", "дочитанную пропускаем")
        #expect(Shelf.nextInSeries(after: books[3], in: books) == nil, "после последней — ничего")
    }

    @Test("Отмеченная прочитанной — в «Прочитанных», не в «Читаю»; оценка и отзыв сохраняются")
    func finish() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("finish-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LibraryStore(root: root)
        guard case .imported(let record) = try await store.importBook(from: CorpusTests.directory.appendingPathComponent("fb2-utf8.fb2")) else {
            Issue.record("не импортировалась")
            return
        }
        await store.updateProgress(bookID: record.id, locator: ReadingLocator(spineIndex: 0, characterOffset: 10, progression: 0.6))
        await store.setFinished(bookID: record.id, rating: 7, review: "  Сильно.  ")
        let finished = try #require(await store.book(id: record.id))
        #expect(finished.isFinished)
        #expect(finished.rating == 5, "оценка — от 1 до 5")
        #expect(finished.review == "Сильно.")
        #expect(Shelf.arrange([finished], sort: .recent, filter: .finished).count == 1)
        #expect(Shelf.arrange([finished], sort: .recent, filter: .reading).isEmpty)

        // Перечитать: отметка снимается.
        await store.clearFinished(bookID: record.id)
        #expect(await store.book(id: record.id)?.finishedAt == nil)
    }
}
