import Foundation
import MBookDomain
import Testing
@testable import MBookLibrary

@Suite("Умные коллекции")
struct SmartCollectionTests {
    static let now = Date(timeIntervalSince1970: 1_790_000_000)

    static var books: [BookRecord] {
        var forgotten = ShelfTests.book("Забытая", "Лев Толстой", progress: 0.3, added: 1, opened: now.timeIntervalSince1970 - 200 * 86400)
        forgotten.language = "ru"
        var loved = ShelfTests.book("Любимая", "Анна Ахматова", progress: 1, added: 2, opened: now.timeIntervalSince1970 - 86400)
        loved.rating = 5
        var fic = ShelfTests.book("Фанфик", "Автор", progress: 0.1, added: now.timeIntervalSince1970 - 5 * 86400, opened: now.timeIntervalSince1970)
        fic.sourceURL = URL(string: "https://ficbook.net/readfic/123/download")
        return [forgotten, loved, fic]
    }

    @Test("Правила и шаблоны", arguments: [
        ("Брошенные", ["Забытая"]),
        ("Любимые", ["Любимая"]),
        ("Фанфики", ["Фанфик"]),
    ])
    func presets(name: String, expected: [String]) {
        let smart = SmartCollection.presets.first { $0.name == name }!
        #expect(Self.books.filter { smart.matches($0, now: Self.now) }.map(\.title) == expected)
    }

    @Test("Все правила или любое; фильтр полки")
    func combine() {
        var smart = SmartCollection(name: "Толстой или любимое", rules: [.author("Толст"), .ratingAtLeast(5)], matchAll: false)
        #expect(Self.books.filter { smart.matches($0, now: Self.now) }.map(\.title) == ["Забытая", "Любимая"])
        smart.matchAll = true
        #expect(Self.books.filter { smart.matches($0, now: Self.now) }.isEmpty)
        let shelf = Shelf.arrange(Self.books, sort: .title, filter: .smart(SmartCollection.presets[5].id),
                                  smart: SmartCollection.presets, now: Self.now)
        #expect(shelf.map(\.title) == ["Любимая"])
        #expect(SmartCollection(name: "Пусто", rules: []).matches(Self.books[0]) == false)
    }

    @Test("Сохраняются и читаются")
    func persistence() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("smart-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LibraryStore(root: root)
        try await store.saveSmartCollections(SmartCollection.presets)
        #expect(await store.smartCollections() == SmartCollection.presets)
    }
}
