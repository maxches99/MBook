import Foundation
import MBookDomain
@testable import MBookFormatEPUB
@testable import MBookLibrary
import Testing

@Suite("Серии стопкой")
struct SeriesStackTests {
    static func issue(_ title: String, series: String?, index: Double?, format: BookFormat = .cbz,
                      added: Double = 0, opened: Double? = nil, progress: Double = 0, cover: Bool = true) -> BookRecord {
        BookRecord(title: title, authors: ["Автор"], series: series, seriesIndex: index, format: format,
                   fileName: "x", fileSize: 1, contentHash: title, hasCover: cover,
                   addedAt: Date(timeIntervalSince1970: added),
                   openedAt: opened.map { Date(timeIntervalSince1970: $0) }, progression: progress)
    }

    @Test("Выпуски одной серии — одна ячейка на месте первого по порядку полки; одиночки — книгами")
    func stacking() {
        let books = [
            Self.issue("Берсерк 2", series: "Берсерк", index: 2, added: 50),
            Self.issue("Шинель", series: nil, index: nil, format: .fb2, added: 40),
            Self.issue("Берсерк 1", series: " берсерк ", index: 1, added: 30),
            Self.issue("Одинокий", series: "Хеллбой", index: 1, added: 20),
            Self.issue("Дюна", series: "Дюна", index: 1, format: .epub, added: 10),
            Self.issue("Мессия Дюны", series: "Дюна", index: 2, format: .epub, added: 5),
        ]
        let items = Shelf.stack(Shelf.arrange(books, sort: .added), mode: .comics)
        #expect(items.map(\.id).count == 5)
        guard case .series(let berserk) = items[0] else { Issue.record("первой должна быть стопка"); return }
        #expect(berserk.books.map(\.title) == ["Берсерк 1", "Берсерк 2"])
        #expect(berserk.name == "Берсерк")
        // Прозу при «Комиксы и манга» не собираем, при «Все серии» — собираем.
        #expect(items.filter { if case .series = $0 { true } else { false } }.count == 1)
        let all = Shelf.stack(Shelf.arrange(books, sort: .added), mode: .all)
        #expect(all.count == 4)
        #expect(Shelf.stack(books, mode: .off).count == books.count)
    }

    @Test("Продолжить: начатый последним, после дочитанного — следующий, иначе первый непрочитанный")
    func next() {
        var books = (1...4).map { Self.issue("№\($0)", series: "S", index: Double($0)) }
        #expect(SeriesStack(name: "S", books: books).next?.title == "№1")
        books[1].openedAt = Date(timeIntervalSince1970: 10)
        books[1].progression = 0.5
        #expect(SeriesStack(name: "S", books: books).next?.title == "№2")
        books[1].progression = 1
        #expect(SeriesStack(name: "S", books: books).next?.title == "№3")
        for index in books.indices { books[index].progression = 1 }
        let done = SeriesStack(name: "S", books: books)
        #expect(done.next == nil && done.isFinished && done.progression == 1)
    }

    @Test("Обложка — первого выпуска с обложкой; пропуски в нумерации")
    func coverAndGaps() {
        let books = [
            Self.issue("1", series: "S", index: 1, cover: false),
            Self.issue("2", series: "S", index: 2),
            Self.issue("5", series: "S", index: 5),
            Self.issue("5.5", series: "S", index: 5.5),
            Self.issue("8", series: "S", index: 8),
        ]
        let stack = SeriesStack(name: "S", books: books)
        #expect(stack.cover.title == "2")
        #expect(stack.missingNumbers == [3, 4, 6, 7])
    }

    @Test("Диапазон: «1-10», «5–10», «1, 3, 7-9», «12-», мусор")
    func range() {
        #expect(IssueRange("1-10")?.contains(10) == true)
        #expect(IssueRange("1-10")?.contains(11) == false)
        #expect(IssueRange("10-5")?.contains(7) == true)
        #expect(IssueRange("5–10")?.contains(5) == true)
        let list = IssueRange("1, 3, 7-9")
        #expect([1, 3, 8].allSatisfy { list?.contains($0) == true })
        #expect(list?.contains(2) == false)
        #expect(IssueRange("12-")?.contains(500) == true)
        #expect(IssueRange("12-")?.contains(11) == false)
        #expect(IssueRange("") == nil)
        #expect(IssueRange("abc") == nil)

        let books = (1...12).map { Self.issue("№\($0)", series: "S", index: Double($0)) }
        let stack = SeriesStack(name: "S", books: books)
        #expect(stack.books(in: IssueRange("5-10")!).map(\.title) == (5...10).map { "№\($0)" })
    }

    @Test("Без номеров: номер выпуска — место в серии")
    func positionalNumbers() {
        let books = ["а", "б", "в"].map { Self.issue($0, series: "S", index: nil) }
        let stack = SeriesStack(name: "S", books: Shelf.seriesBooks(of: books[0], in: books))
        #expect(stack.books(in: IssueRange("2-3")!).map(\.title) == ["б", "в"])
    }

    @Test("Серия и номер по имени файла")
    func guess() {
        func check(_ name: String, _ series: String, _ number: Double) {
            #expect(SeriesGuess.parse(name) == .init(series: series, number: number), "\(name)")
        }
        check("One Piece v01.cbz", "One Piece", 1)
        check("Берсерк - Глава 012.cbz", "Берсерк", 12)
        check("[Group] Gantz Vol.02 Ch.015 (2004).cbz", "Gantz", 15)
        check("Hellboy #3.cbr", "Hellboy", 3)
        check("Saga_005.cbz", "Saga", 5)
        check("Tokyo Ghoul Chapter 10.5.cbz", "Tokyo Ghoul", 10.5)
    }

    @Test("Без названия или без номера — не угадывается")
    func noGuess() {
        #expect(SeriesGuess.parse("Том 3.cbz") == nil)
        #expect(SeriesGuess.parse("Watchmen.cbz") == nil)
        #expect(SeriesGuess.parse("20th Century Boys.cbz") == nil)
    }

    @Test("Пачка: серия только тем, чьё название повторилось")
    func assign() {
        let a = UUID(), b = UUID(), c = UUID()
        let result = SeriesGuess.assign([(a, "Saga 01.cbz"), (b, "saga 02.cbz"), (c, "Watchmen 1.cbz")])
        #expect(result[a] == .init(series: "Saga", number: 1))
        #expect(result[b] == .init(series: "Saga", number: 2))
        #expect(result[c] == nil)
    }

    /// CBZ без ComicInfo: две «страницы» со своим содержимым — у каждого файла свой хеш.
    static func cbz(_ name: String, in folder: URL) throws -> URL {
        var zip = ZIPWriter()
        for page in 1...2 { zip.add("\(page).jpg", Data("\(name)-\(page)".utf8) + Data(repeating: 0xFF, count: 64)) }
        let url = folder.appendingPathComponent(name)
        try zip.finish().write(to: url)
        return url
    }

    @Test("Хранилище: пачка без ComicInfo — серия по именам; дозагрузка — номер из имени или следующий")
    func storeAssignsSeries() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("series-\(UUID().uuidString)")
        let files = root.appendingPathComponent("in")
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LibraryStore(root: root.appendingPathComponent("library"))

        var ids: [String: UUID] = [:]
        for name in ["Saga 01.cbz", "Saga 02.cbz", "Watchmen 1.cbz"] {
            if case .imported(let record) = try await store.importBook(from: Self.cbz(name, in: files)) { ids[name] = record.id }
        }
        await store.guessSeries(for: Array(ids.values))
        let books = await store.books()
        func book(_ name: String) -> BookRecord? { books.first { $0.id == ids[name] } }
        #expect(book("Saga 01.cbz")?.series == "Saga")
        #expect(book("Saga 02.cbz")?.seriesIndex == 2)
        #expect(book("Watchmen 1.cbz")?.series == nil)

        var added: [UUID] = []
        for name in ["Saga 05.cbz", "Extras.cbz"] {
            if case .imported(let record) = try await store.importBook(from: Self.cbz(name, in: files)) { added.append(record.id) }
        }
        await store.addToSeries(added, name: "Saga")
        let after = await store.books().filter { added.contains($0.id) }.sorted { ($0.seriesIndex ?? 0) < ($1.seriesIndex ?? 0) }
        #expect(after.map(\.series) == ["Saga", "Saga"])
        // «Extras» без номера — следующий за последним в серии (5 — уже из имени «Saga 05»).
        #expect(after.map(\.seriesIndex) == [5, 6])
        let stack = Shelf.stack(named: "saga", in: await store.books())
        #expect(stack?.books.count == 4)
        #expect(stack?.missingNumbers == [3, 4])
    }
}
