import Foundation
import Testing
@testable import MBookLibrary
@testable import MBookSync

@Suite("«Хочу прочитать»")
struct WishlistTests {
    static func book(_ title: String, _ authors: [String], hash: String = UUID().uuidString) -> BookRecord {
        BookRecord(title: title, authors: authors, format: .epub, fileName: "original.epub", fileSize: 1,
                   contentHash: hash, hasCover: false)
    }

    @Test("Книга появилась на полке — запись уходит из списка; «Вернуть в список» — больше с ней не совпадает")
    func reconcile() {
        let wish = WishlistItem(title: "Солярис", authors: ["Станислав Лем"])
        let other = WishlistItem(title: "Непобедимый", authors: ["Станислав Лем"])
        let books = [Self.book("СОЛЯРИС", ["Лем Станислав"], hash: "h1")]
        let result = Wishlist.reconcile([wish, other], with: books)
        #expect(result.shelved == [wish.id])
        #expect(result.items[0].shelvedHash == "h1")
        #expect(Wishlist.pending(result.items).map(\.id) == [other.id])
        #expect(Wishlist.recentlyShelved(result.items).map(\.id) == [wish.id])

        let back = Wishlist.unshelve(result.items[0])
        #expect(!back.isShelved)
        #expect(back.ignoredHashes == ["h1"])
        #expect(Wishlist.reconcile([back], with: books).shelved.isEmpty, "та же книга больше не забирает запись")
        #expect(Wishlist.reconcile([back], with: books + [Self.book("Солярис", ["Лем"], hash: "h2")]).shelved == [back.id],
                "другое издание — забирает")
    }

    @Test("Импорт книги на полку отмечает запись; правка названия — тоже")
    func storeReconcilesOnImport() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("wishlist-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LibraryStore(root: root)
        let saved = try await store.saveWishlistItem(WishlistItem(title: "Мёртвые души", authors: ["Николай Гоголь"]))
        #expect(!saved.isShelved)

        let file = CorpusTests.directory.appendingPathComponent("epub-basic.epub")
        guard case .imported(var record) = try await store.importBook(from: file) else {
            Issue.record("книга не добавилась")
            return
        }
        #expect(await store.wishlist().first?.isShelved == false, "у книги другое название")
        record.title = "Мертвые души"
        record.authors = ["Гоголь Н. В."]
        try await store.update(record)
        let item = try #require(await store.wishlist().first)
        #expect(item.isShelved)
        #expect(item.shelvedHash == record.contentHash)

        try await store.unshelveWishlistItem(item.id)
        #expect(await store.wishlist().first?.isShelved == false)
        try await store.update(record)
        #expect(await store.wishlist().first?.isShelved == false, "«не та книга» помнится")

        // Добавить то, что уже на полке, — запись сразу отмечена.
        let duplicate = try await store.saveWishlistItem(WishlistItem(title: "Мертвые души", authors: ["Гоголь"]))
        #expect(duplicate.isShelved)
    }

    @Test("Слияние: свежая правка побеждает, удалённое не воскресает, правка после удаления — воскресает")
    func merge() {
        let old = Date(timeIntervalSince1970: 1_000)
        let new = Date(timeIntervalSince1970: 2_000)
        var a = WishlistItem(title: "А", addedAt: old)
        var b = a
        b.note = "Посоветовала Лена"
        b.updatedAt = new
        let c = WishlistItem(title: "В", addedAt: old)
        let merged = ListMerge.merged([[a], [b, c]], deleted: [[c.id: new]], updatedAt: \.updatedAt)
        #expect(merged.items.count == 1)
        #expect(merged.items.first?.note == "Посоветовала Лена")
        #expect(merged.deleted[c.id] == new)

        a.updatedAt = Date(timeIntervalSince1970: 3_000)
        a.title = "А2"
        let revived = ListMerge.merged([[a]], deleted: [[a.id: new]], updatedAt: \.updatedAt)
        #expect(revived.items.map(\.title) == ["А2"])
    }

    @Test("Синхронизация: список и история переезжают, удаление — тоже")
    func sync() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("wishlist-sync-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let transport = FolderSyncTransport(root: base.appendingPathComponent("shared"))
        let phone = LibraryStore(root: base.appendingPathComponent("phone"))
        let mac = LibraryStore(root: base.appendingPathComponent("mac"))
        let phoneEngine = SyncEngine(store: phone, transport: transport, device: SyncDevice(id: "phone", name: "iPhone"))
        let macEngine = SyncEngine(store: mac, transport: transport, device: SyncDevice(id: "mac", name: "Mac"))

        let wish = try await phone.saveWishlistItem(WishlistItem(title: "Шантарам", authors: ["Грегори Дэвид Робертс"],
                                                                  recommendedBy: "Лена"))
        try await phone.saveReadingHistory([ReadingHistoryEntry(title: "Мы", authors: ["Евгений Замятин"], source: "LiveLib")])
        try await phoneEngine.syncCollections()
        #expect(try await macEngine.syncCollections())
        #expect(await mac.wishlist().map(\.recommendedBy) == ["Лена"])
        #expect(await mac.readingHistory().map(\.title) == ["Мы"])

        try await mac.deleteWishlistItems([wish.id])
        try await macEngine.syncCollections()
        try await phoneEngine.syncCollections()
        #expect(await phone.wishlist().isEmpty)
        #expect(try await phoneEngine.syncCollections() == false, "второй проход — без изменений")
    }
}
