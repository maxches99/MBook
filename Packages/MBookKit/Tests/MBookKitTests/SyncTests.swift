import Foundation
import MBookDomain
import Testing
@testable import MBookLibrary
@testable import MBookSync

@Suite("Синхронизация")
struct SyncTests {
    static let t0 = Date(timeIntervalSince1970: 1_790_000_000)

    static func highlight(_ id: UUID = UUID(), color: HighlightColor = .yellow, at date: Date = t0, modified: Date? = nil) -> Highlight {
        var highlight = Highlight(id: id, spineIndex: 1, startOffset: 10, endOffset: 20, text: "цитата", color: color, createdAt: date)
        highlight.modifiedAt = modified
        return highlight
    }

    @Test("Слияние: объединение, свежая правка побеждает, удалённое не воскресает")
    func merge() {
        let shared = UUID()
        let a = BookAnnotations(highlights: [Self.highlight(shared, color: .yellow), Self.highlight()])
        let b = BookAnnotations(highlights: [Self.highlight(shared, color: .pink, modified: Self.t0 + 60)])
        let merged = BookAnnotations.merged(a, b)
        #expect(merged.highlights.count == 2)
        #expect(merged.highlights.first { $0.id == shared }?.color == .pink)
        // Порядок слияния не важен.
        #expect(BookAnnotations.merged(b, a) == merged)
        #expect(BookAnnotations.merged(merged, merged) == merged)

        var deleted = merged
        deleted.removeHighlights([shared], at: Self.t0 + 120)
        let back = BookAnnotations.merged(deleted, a)
        #expect(!back.highlights.contains { $0.id == shared }, "удалённая цитата вернулась со старой копии")

        // Правка после удаления на другом устройстве — цитата остаётся: свежее намерение.
        let revived = BookAnnotations(highlights: [Self.highlight(shared, color: .green, modified: Self.t0 + 300)])
        #expect(BookAnnotations.merged(deleted, revived).highlights.contains { $0.id == shared })
    }

    @Test("Старый файл цитат без меток удаления читается")
    func legacyFile() throws {
        let json = #"{"bookmarks":[],"highlights":[]}"#
        let decoded = try JSONDecoder().decode(BookAnnotations.self, from: Data(json.utf8))
        #expect(decoded.deleted.isEmpty)
    }

    /// Два устройства — две библиотеки с одной и той же книгой и общая папка.
    struct Pair {
        let root: URL
        let phone: LibraryStore
        let mac: LibraryStore
        let phoneEngine: SyncEngine
        let macEngine: SyncEngine
        let phoneBook: BookRecord
        let macBook: BookRecord

        static func make() async throws -> Pair {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("sync-\(UUID().uuidString)")
            let book = CorpusTests.directory.appendingPathComponent("fb2-utf8.fb2")
            let phone = LibraryStore(root: root.appendingPathComponent("phone"))
            let mac = LibraryStore(root: root.appendingPathComponent("mac"))
            guard case .imported(let phoneBook) = try await phone.importBook(from: book),
                  case .imported(let macBook) = try await mac.importBook(from: book) else {
                throw CocoaError(.fileReadUnknown)
            }
            let folder = FolderSyncTransport(root: root.appendingPathComponent("iCloud Drive/MBook Sync"))
            return Pair(
                root: root, phone: phone, mac: mac,
                phoneEngine: SyncEngine(store: phone, transport: folder, device: SyncDevice(id: "phone", name: "iPhone")),
                macEngine: SyncEngine(store: mac, transport: folder, device: SyncDevice(id: "mac", name: "Mac")),
                phoneBook: phoneBook, macBook: macBook
            )
        }
    }

    @Test("Место чтения и цитаты переезжают на другое устройство, удаление — тоже")
    func roundTrip() async throws {
        let pair = try await Pair.make()
        defer { try? FileManager.default.removeItem(at: pair.root) }
        #expect(pair.phoneBook.id != pair.macBook.id, "у одной книги разные id — узнаём по хешу файла")

        await pair.phone.updateProgress(bookID: pair.phoneBook.id, locator: ReadingLocator(spineIndex: 1, characterOffset: 300, progression: 0.4))
        let quote = Self.highlight()
        try await pair.phone.save(BookAnnotations(highlights: [quote]), for: pair.phoneBook.id)
        _ = await pair.phoneEngine.syncAll()

        let report = await pair.macEngine.syncAll()
        #expect(report.updated == 1)
        #expect(report.failures.isEmpty)
        let onMac = try #require(await pair.mac.book(id: pair.macBook.id))
        #expect(onMac.locator?.characterOffset == 300)
        #expect(onMac.progression == 0.4)
        #expect(onMac.syncedFrom == "iPhone")
        #expect(await pair.mac.annotations(for: pair.macBook.id).highlights.map(\.id) == [quote.id])

        // Повторный проход ничего не меняет.
        #expect(await pair.macEngine.syncAll().updated == 0)

        // На Mac цитату удалили — на iPhone она пропадает.
        var macNotes = await pair.mac.annotations(for: pair.macBook.id)
        macNotes.removeHighlights([quote.id])
        try await pair.mac.save(macNotes, for: pair.macBook.id)
        _ = await pair.macEngine.syncAll()
        _ = await pair.phoneEngine.syncAll()
        #expect(await pair.phone.annotations(for: pair.phoneBook.id).highlights.isEmpty)
    }

    @Test("Открыть книгу и не листать — не повод перебить место с другого устройства")
    func openingDoesNotWin() async throws {
        let pair = try await Pair.make()
        defer { try? FileManager.default.removeItem(at: pair.root) }
        await pair.mac.updateProgress(bookID: pair.macBook.id, locator: ReadingLocator(spineIndex: 1, characterOffset: 100, progression: 0.1))
        _ = await pair.macEngine.syncAll()
        try await Task.sleep(for: .milliseconds(1100))

        // На iPhone дочитали дальше.
        await pair.phone.updateProgress(bookID: pair.phoneBook.id, locator: ReadingLocator(spineIndex: 1, characterOffset: 900, progression: 0.8))
        _ = await pair.phoneEngine.syncAll()

        // На Mac книгу просто открыли — это не сдвиг места.
        await pair.mac.markOpened(bookID: pair.macBook.id)
        _ = await pair.macEngine.syncAll()
        #expect(await pair.mac.book(id: pair.macBook.id)?.locator?.characterOffset == 900)

        // А iPhone после этого не откатывается назад.
        _ = await pair.phoneEngine.syncAll()
        #expect(await pair.phone.book(id: pair.phoneBook.id)?.locator?.characterOffset == 900)
    }

    @Test("Своя копия пишется, только когда что-то изменилось")
    func pushIsIdempotent() async throws {
        let pair = try await Pair.make()
        defer { try? FileManager.default.removeItem(at: pair.root) }
        _ = await pair.phoneEngine.syncAll()
        let file = pair.root.appendingPathComponent("iCloud Drive/MBook Sync/\(pair.phoneBook.contentHash)/phone.json")
        let first = try FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date
        try await Task.sleep(for: .milliseconds(1100))
        _ = await pair.phoneEngine.syncAll()
        let second = try FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date
        #expect(first == second)
    }
}
