import Foundation
import Testing
@testable import MBookLibrary
#if os(macOS)
import MBookSharedUI
#endif

@Suite("Папка «Входящие»")
struct InboxFolderTests {
    private func entry(_ name: String, size: Int64 = 100, modified: TimeInterval = 1_000, needsDownload: Bool = false) -> InboxFolder.Entry {
        InboxFolder.Entry(name: name, url: URL(fileURLWithPath: "/inbox/\(name)"), size: size,
                          modified: Date(timeIntervalSince1970: modified), needsDownload: needsDownload)
    }

    @Test("Кандидаты: только файлы книг, без скрытых, временных и «Добавлено»")
    func candidates() {
        #expect(InboxFolder.isCandidate(name: "Война и мир.fb2"))
        #expect(InboxFolder.isCandidate(name: "book.fb2.zip"))
        #expect(InboxFolder.isCandidate(name: "Аудио.m4b"))
        #expect(!InboxFolder.isCandidate(name: ".DS_Store"))
        #expect(!InboxFolder.isCandidate(name: ".book.epub.swp"))
        #expect(!InboxFolder.isCandidate(name: "~$doc.docx"))
        #expect(!InboxFolder.isCandidate(name: "book.epub.crdownload"))
        #expect(!InboxFolder.isCandidate(name: "book.epub.download"))
        #expect(!InboxFolder.isCandidate(name: "photo.jpg"))
        #expect(!InboxFolder.isCandidate(name: InboxFolder.doneFolderName))
        #expect(InboxFolder.placeholderName(".Война и мир.fb2.icloud") == "Война и мир.fb2")
        #expect(InboxFolder.placeholderName("book.icloud") == nil)
        #expect(InboxFolder.placeholderName("..icloud") == nil)
    }

    @Test("Новые: разобранная версия пропускается, изменённый файл — снова новый")
    func pending() {
        let entries = [entry("a.epub"), entry("b.epub", size: 200), entry("c.epub"), entry("d.epub", needsDownload: true)]
        let processed = ["a.epub": entry("a.epub").fingerprint, "b.epub": entry("b.epub", size: 100).fingerprint]
        #expect(InboxFolder.pending(entries, processed: processed).map(\.name) == ["b.epub", "c.epub", "d.epub"])
    }

    @Test("Стабильность: файл берётся, когда размер и дата не менялись N секунд")
    func stability() {
        var tracker = SizeStabilityTracker(interval: 5)
        let start = Date(timeIntervalSince1970: 10_000)
        func stable(_ entry: InboxFolder.Entry, at seconds: TimeInterval) -> Bool {
            tracker.isStable(entry, now: start.addingTimeInterval(seconds))
        }
        #expect(!stable(entry("a.epub", size: 10), at: 0), "первое наблюдение — ещё рано")
        #expect(!stable(entry("a.epub", size: 10), at: 3))
        #expect(stable(entry("a.epub", size: 10), at: 5))
        // Файл растёт — отсчёт заново.
        #expect(!stable(entry("b.epub", size: 10), at: 0))
        #expect(!stable(entry("b.epub", size: 20), at: 6))
        #expect(!stable(entry("b.epub", size: 20), at: 9))
        #expect(stable(entry("b.epub", size: 20), at: 11))
        // Размер тот же, но файл переписали — тоже заново.
        #expect(!stable(entry("b.epub", size: 20, modified: 2_000), at: 12))
        // Не скачанный из iCloud — никогда не стабилен.
        #expect(!stable(entry("c.epub", needsDownload: true), at: 0))
        #expect(!stable(entry("c.epub", needsDownload: true), at: 100))
        // Забытый файл начинает сначала.
        tracker.keep(only: ["b.epub"])
        #expect(!stable(entry("a.epub", size: 10), at: 20))
    }

    @Test("«Добавлено»: одноимённый файл не затирается")
    func destination() {
        let folder = URL(fileURLWithPath: "/inbox/Добавлено")
        let taken: Set<String> = ["Книга.epub", "Книга 2.epub", "b.fb2.zip"]
        let exists: (URL) -> Bool = { taken.contains($0.lastPathComponent) }
        #expect(InboxFolder.destination(for: "Новая.epub", in: folder, exists: exists).lastPathComponent == "Новая.epub")
        #expect(InboxFolder.destination(for: "Книга.epub", in: folder, exists: exists).lastPathComponent == "Книга 3.epub")
        #expect(InboxFolder.destination(for: "b.fb2.zip", in: folder, exists: exists).lastPathComponent == "b 2.fb2.zip")
    }

    @Test("Содержимое папки: подпапки, скрытые файлы и заглушки iCloud")
    func listing() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("inbox-list-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder.appendingPathComponent(InboxFolder.doneFolderName), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: folder.appendingPathComponent("a.txt"))
        try Data("x".utf8).write(to: folder.appendingPathComponent(".DS_Store"))
        try Data("x".utf8).write(to: folder.appendingPathComponent("note.jpg"))
        try Data("x".utf8).write(to: folder.appendingPathComponent(".Далеко.epub.icloud"))
        try Data("x".utf8).write(to: folder.appendingPathComponent(InboxFolder.doneFolderName).appendingPathComponent("old.txt"))
        let entries = InboxFolder.entries(in: folder)
        #expect(entries.map(\.name) == ["a.txt", "Далеко.epub"])
        #expect(entries.first { $0.name == "Далеко.epub" }?.needsDownload == true)
        #expect(entries.first { $0.name == "a.txt" }?.size == 1)
    }

    // MARK: - Проход целиком

    private final class Clock: @unchecked Sendable {
        var now = Date(timeIntervalSince1970: 50_000)
    }

    private func makeFolder() throws -> (folder: URL, library: URL, state: URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("inbox-scan-\(UUID().uuidString)")
        let folder = root.appendingPathComponent("Входящие")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return (folder, root.appendingPathComponent("library"), root.appendingPathComponent("state.json"))
    }

    @Test("Проход: ждёт стабильности, импортирует, перекладывает в «Добавлено»")
    func scanMove() async throws {
        let (folder, libraryRoot, state) = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }
        let store = LibraryStore(root: libraryRoot)
        let clock = Clock()
        let scanner = InboxFolderScanner(store: store, stabilityInterval: 5, stateURL: state, now: { clock.now })
        try Data("Первая книга. Текст первой книги.".utf8).write(to: folder.appendingPathComponent("Первая.txt"))

        let first = await scanner.scan(folder: folder, afterImport: .move)
        #expect(first.waiting == ["Первая.txt"])
        #expect(await store.books().isEmpty)

        clock.now += 6
        let second = await scanner.scan(folder: folder, afterImport: .move)
        #expect(second.imported == ["Первая.txt"])
        #expect(await store.books().count == 1)
        #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("Первая.txt").path))
        #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent(InboxFolder.doneFolderName).appendingPathComponent("Первая.txt").path))

        // Тот же файл ещё раз — на полке уже есть, тоже уезжает в «Добавлено» рядом.
        try Data("Первая книга. Текст первой книги.".utf8).write(to: folder.appendingPathComponent("Первая.txt"))
        _ = await scanner.scan(folder: folder, afterImport: .move)
        clock.now += 6
        let again = await scanner.scan(folder: folder, afterImport: .move)
        #expect(again.duplicates == ["Первая.txt"])
        #expect(await store.books().count == 1)
        #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent(InboxFolder.doneFolderName).appendingPathComponent("Первая 2.txt").path))
    }

    @Test("Проход: «оставить» не импортирует второй раз, в том числе после перезапуска")
    func scanKeep() async throws {
        let (folder, libraryRoot, state) = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }
        let store = LibraryStore(root: libraryRoot)
        let clock = Clock()
        let scanner = InboxFolderScanner(store: store, stabilityInterval: 5, stateURL: state, now: { clock.now })
        let file = folder.appendingPathComponent("Книга.txt")
        try Data("Текст книги, которую оставляют в папке.".utf8).write(to: file)
        _ = await scanner.scan(folder: folder, afterImport: .keep)
        clock.now += 6
        #expect(await scanner.scan(folder: folder, afterImport: .keep).imported == ["Книга.txt"])
        #expect(FileManager.default.fileExists(atPath: file.path))
        clock.now += 60
        #expect(await scanner.scan(folder: folder, afterImport: .keep) == InboxFolderScanner.Report())

        // Приложение перезапустили — память о разобранном в файле состояния.
        let restarted = InboxFolderScanner(store: store, stabilityInterval: 5, stateURL: state, now: { clock.now })
        #expect(await restarted.scan(folder: folder, afterImport: .keep) == InboxFolderScanner.Report())

        // Файл, который пишется: размер меняется между проверками — не берём.
        let growing = folder.appendingPathComponent("Растёт.txt")
        try Data("начало".utf8).write(to: growing)
        _ = await restarted.scan(folder: folder, afterImport: .keep)
        clock.now += 6
        try Data("начало и продолжение".utf8).write(to: growing)
        #expect(await restarted.scan(folder: folder, afterImport: .keep).waiting == ["Растёт.txt"])
        clock.now += 6
        #expect(await restarted.scan(folder: folder, afterImport: .keep).imported == ["Растёт.txt"])
        #expect(await store.books().count == 2)
    }

    @Test("Проход: битый файл не повторяется, пока его не заменят")
    func scanFailure() async throws {
        let (folder, libraryRoot, state) = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }
        let store = LibraryStore(root: libraryRoot)
        let clock = Clock()
        let scanner = InboxFolderScanner(store: store, stabilityInterval: 0, stateURL: state, now: { clock.now })
        let broken = folder.appendingPathComponent("Битая.epub")
        try Data("это не zip".utf8).write(to: broken)
        let first = await scanner.scan(folder: folder, afterImport: .move)
        #expect(first.failed.keys.sorted() == ["Битая.epub"])
        #expect(FileManager.default.fileExists(atPath: broken.path), "неудачный файл остаётся на месте")
        #expect(await scanner.scan(folder: folder, afterImport: .move).isEmpty)
    }
}

#if os(macOS)
@Suite("Папка «Входящие» на Mac")
@MainActor
struct InboxFolderMacTests {
    @Test("Слежение: файл, положенный в папку при запущенном приложении, сам уходит на полку")
    func watchesFolder() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("inbox-mac-\(UUID().uuidString)")
        let folder = root.appendingPathComponent("Входящие")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "inbox-test-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = LibraryStore(root: root.appendingPathComponent("library"))
        let inbox = InboxFolderController(store: store, defaults: defaults, stateURL: root.appendingPathComponent("state.json"))
        inbox.choose(folder)
        inbox.activate()
        try await Task.sleep(for: .seconds(1))

        // Файл пишется кусками, как при копировании из Finder.
        let file = folder.appendingPathComponent("Пятая.txt")
        try Data("Пятая книга. ".utf8).write(to: file)
        let handle = try FileHandle(forWritingTo: file)
        for _ in 0..<3 {
            try await Task.sleep(for: .seconds(1))
            try handle.seekToEnd()
            try handle.write(contentsOf: Data("Ещё текст. ".utf8))
        }
        try handle.close()
        #expect(await store.books().isEmpty, "пока файл пишется, его не берут")

        var imported = false
        for _ in 0..<30 where !imported {
            try await Task.sleep(for: .seconds(0.5))
            imported = await store.books().count == 1
        }
        #expect(imported)
        #expect(FileManager.default.fileExists(
            atPath: folder.appendingPathComponent(InboxFolder.doneFolderName).appendingPathComponent("Пятая.txt").path
        ))
        #expect(inbox.lastMessage?.isEmpty == false)
        inbox.deactivate()
    }
}
#endif
