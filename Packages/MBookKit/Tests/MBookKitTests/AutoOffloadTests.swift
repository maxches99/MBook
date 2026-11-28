import Foundation
import Testing
@testable import MBookLibrary
@testable import MBookSharedUI
@testable import MBookSync

@Suite("Автовыгрузка прочитанного")
struct AutoOffloadTests {
    static let now = Date(timeIntervalSince1970: 1_790_000_000)
    static let day = 86400.0
    static let megabyte = 1_048_576

    static func record(
        _ title: String, megabytes: Int = 20, progress: Double = 1, finishedDaysAgo: Double? = nil,
        openedDaysAgo: Double? = nil, movedDaysAgo: Double? = nil
    ) -> BookRecord {
        var book = BookRecord(
            title: title, authors: ["Автор"], format: .cbz, fileName: "original.cbz", fileSize: megabytes * megabyte,
            contentHash: title, hasCover: false, addedAt: now.addingTimeInterval(-100 * day),
            openedAt: openedDaysAgo.map { now.addingTimeInterval(-$0 * day) }, progression: progress
        )
        book.finishedAt = finishedDaysAgo.map { now.addingTimeInterval(-$0 * day) }
        book.progressUpdatedAt = movedDaysAgo.map { now.addingTimeInterval(-$0 * day) }
        return book
    }

    static func titles(_ policy: AutoOffload, _ books: [BookRecord], excluding: Set<UUID> = []) -> Set<String> {
        Set(policy.candidates(books, now: now, excluding: excluding).map(\.title))
    }

    @Test("Уходит дочитанное, что лежит нетронутым весь срок")
    func delay() {
        let books = [
            Self.record("давно", finishedDaysAgo: 10, openedDaysAgo: 10, movedDaysAgo: 10),
            Self.record("вчера", finishedDaysAgo: 1.5, openedDaysAgo: 1.5, movedDaysAgo: 1.5),
            Self.record("открывали позавчера", finishedDaysAgo: 40, openedDaysAgo: 2, movedDaysAgo: 40),
            Self.record("не дочитана", progress: 0.5, openedDaysAgo: 60, movedDaysAgo: 60),
            Self.record("дочитана по месту", progress: 0.98, openedDaysAgo: 9, movedDaysAgo: 9),
            Self.record("без дат"),
        ]
        #expect(Self.titles(AutoOffload(delay: .week), books) == ["давно", "дочитана по месту"])
        #expect(Self.titles(AutoOffload(delay: .day), books) == ["давно", "вчера", "открывали позавчера", "дочитана по месту"])
        #expect(Self.titles(AutoOffload(delay: .month), books).isEmpty)
    }

    @Test("Порог размера, уже выгруженные и исключённые")
    func sizeAndState() {
        var offloaded = Self.record("в облаке", finishedDaysAgo: 30)
        offloaded.offloadedAt = Self.now
        let open = Self.record("на экране", megabytes: 60, finishedDaysAgo: 30)
        let books = [
            Self.record("текст", megabytes: 1, finishedDaysAgo: 30),
            Self.record("комикс", megabytes: 10, finishedDaysAgo: 30),
            Self.record("аудио", megabytes: 300, finishedDaysAgo: 30),
            offloaded, open,
        ]
        #expect(Self.titles(AutoOffload(minimumSize: .any), books) == ["текст", "комикс", "аудио", "на экране"])
        #expect(Self.titles(AutoOffload(minimumSize: .medium), books) == ["комикс", "аудио", "на экране"])
        #expect(Self.titles(AutoOffload(minimumSize: .large), books, excluding: [open.id]) == ["аудио"])
    }

    @Test("Перечитываемая остаётся, пока её снова не дочитают")
    func reread() {
        let rereading = Self.record("перечитывают", progress: 0.3, finishedDaysAgo: 200, openedDaysAgo: 20, movedDaysAgo: 20)
        let reread = Self.record("перечитали", progress: 1, finishedDaysAgo: 200, openedDaysAgo: 20, movedDaysAgo: 20)
        // Отметили прочитанной на 80 % и больше не листали — не перечитывание.
        let early = Self.record("бросили с отметкой", progress: 0.8, finishedDaysAgo: 20, openedDaysAgo: 20, movedDaysAgo: 20)
        #expect(Self.titles(AutoOffload(), [rereading, reread, early]) == ["перечитали", "бросили с отметкой"])
    }

    @Test("Контроллер: включили — дочитанное ушло в папку, остальное на месте; выключено — ничего")
    @MainActor
    func controller() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("auto-offload-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let cloud = root.appendingPathComponent("cloud", isDirectory: true)
        try FileManager.default.createDirectory(at: cloud, withIntermediateDirectories: true)
        let store = LibraryStore(root: root.appendingPathComponent("library"))
        let suite = "auto-offload-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        var books: [BookRecord] = []
        for name in ["fb2-utf8.fb2", "epub-basic.epub"] {
            let file = CorpusTests.directory.appendingPathComponent(name)
            guard FileManager.default.fileExists(atPath: file.path),
                  case .imported(let book) = try await store.importBook(from: file) else { continue }
            books.append(book)
        }
        try #require(books.count == 2, "нужны две книги из корпуса")
        let finished = books[0]
        await store.setFinished(bookID: finished.id, rating: nil, review: nil)
        let later = Date().addingTimeInterval(10 * Self.day)

        let sync = SyncController(store: store, defaults: defaults)
        defer { LibraryStore.setCloudRestorer(nil) }
        sync.chooseFolder(cloud)
        sync.isEnabled = false
        try #require(sync.canOffload)
        sync.setAutoOffload(AutoOffload(delay: .week, minimumSize: .any))

        // Выключена — не проверяет вовсе.
        #expect(sync.autoOffloadIfNeeded(force: true, now: later) == nil)

        // Включили: дочитана только что — срок не вышел, книга на месте.
        sync.setAutoOffload(enabled: true)
        var check: Task<Void, Never>?
        for _ in 0..<200 where check == nil {
            try await Task.sleep(for: .milliseconds(25))
            check = sync.autoOffloadIfNeeded(force: true)
        }
        await check?.value
        #expect(sync.lastAutoOffload == nil)
        #expect(await store.book(id: finished.id)?.isOffloaded == false)

        // Через десять дней — ушла; недочитанная осталась.
        let task = try #require(sync.autoOffloadIfNeeded(force: true, now: later))
        // Проверка уже идёт — вторая не начинается.
        #expect(sync.autoOffloadIfNeeded(force: true, now: later) == nil)
        await task.value
        #expect(sync.lastAutoOffload?.count == 1)
        #expect(sync.autoOffloadFailure == nil)
        #expect(await store.book(id: finished.id)?.isOffloaded == true)
        #expect(await store.book(id: books[1].id)?.isOffloaded == false)
        #expect(BookOffloader(root: cloud).isUploaded(hash: finished.contentHash) == true)

        // Настройки и последний итог переживают перезапуск.
        let again = SyncController(store: store, defaults: defaults)
        #expect(again.autoOffloadEnabled)
        #expect(again.autoOffload == AutoOffload(delay: .week, minimumSize: .any))
        #expect(again.lastAutoOffload?.count == 1)
        // Только что проверяли — без `force` раньше срока не проверяет.
        #expect(again.autoOffloadIfNeeded(now: later.addingTimeInterval(60)) == nil)
    }
}
