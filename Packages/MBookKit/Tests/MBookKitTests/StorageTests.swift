import Foundation
import Testing
@testable import MBookLibrary
@testable import MBookSync

@Suite("Хранилище")
struct StorageTests {
    @Test("Выгрузка в облако: файл уходит, запись остаётся, при открытии возвращается")
    func offloadAndRestore() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("storage-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let cloud = root.appendingPathComponent("cloud", isDirectory: true)
        let store = LibraryStore(root: root.appendingPathComponent("library"))
        guard case .imported(let book) = try await store.importBook(from: CorpusTests.directory.appendingPathComponent("fb2-utf8.fb2")) else {
            Issue.record("не импортировалась")
            return
        }
        let before = await store.storageUsage()
        #expect(before.books.first?.fileBytes ?? 0 > 0)

        let offloader = BookOffloader(root: cloud)
        try await offloader.upload(await store.fileURL(for: book), hash: book.contentHash)
        try await store.markOffloaded(bookID: book.id)
        #expect(!FileManager.default.fileExists(atPath: await store.fileURL(for: book).path))
        #expect(await store.book(id: book.id)?.isOffloaded == true)
        let after = await store.storageUsage()
        #expect(after.books.first?.fileBytes == 0)
        #expect(after.offloadedBytes == Int64(book.fileSize))

        LibraryStore.setCloudRestorer { record, destination in
            try await BookOffloader(root: cloud).download(hash: record.contentHash, to: destination, timeout: .seconds(1))
        }
        defer { LibraryStore.setCloudRestorer(nil) }
        let document = try await store.open(book)
        #expect(!document.metadata.title.isEmpty)
        #expect(await store.book(id: book.id)?.isOffloaded == false)
        #expect(FileManager.default.fileExists(atPath: await store.fileURL(for: book).path))
    }

    @Test("Синхронизация файлов не спотыкается о выгруженную книгу")
    func exchangeSkipsOffloaded() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("storage-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LibraryStore(root: root.appendingPathComponent("library"))
        guard case .imported(let book) = try await store.importBook(from: CorpusTests.directory.appendingPathComponent("fb2-utf8.fb2")) else {
            Issue.record("не импортировалась")
            return
        }
        try await store.markOffloaded(bookID: book.id)
        // Другая папка синхронизации: файла книги в ней нет и взять его негде.
        let engine = SyncEngine(store: store, transport: FolderSyncTransport(root: root.appendingPathComponent("other")),
                                device: SyncDevice(id: "a", name: "A"), syncFiles: true)
        let report = await engine.syncAll()
        #expect(report.failures.isEmpty)
    }
}
