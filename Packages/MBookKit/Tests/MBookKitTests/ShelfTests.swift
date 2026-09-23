import Foundation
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
