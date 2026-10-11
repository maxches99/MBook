import Foundation
import MBookDomain
import Testing
@testable import MBookLibrary
@testable import MBookOPDS
@testable import MBookSync
import MBookTypeset

@Suite("Резервная копия одним архивом")
struct BackupTests {
    static let t0 = Date(timeIntervalSince1970: 1_790_000_000)
    static let device = SyncDevice(id: "iphone", name: "iPhone")

    final class Sandbox {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("backup-\(UUID().uuidString)", isDirectory: true)
        /// Пароли, положенные тестом в Связку ключей, — убрать.
        var secrets: [(KeychainStore, String)] = []
        func root(_ name: String) -> URL { base.appendingPathComponent(name, isDirectory: true).appendingPathComponent("MBook", isDirectory: true) }
        deinit {
            for (keychain, account) in secrets { keychain.delete(account: account) }
            try? FileManager.default.removeItem(at: base)
        }
    }

    static func book(_ name: String) -> URL { CorpusTests.directory.appendingPathComponent(name) }

    /// Библиотека со всем, что бывает: книги, заметки всех видов, место, оценка,
    /// коллекция, умная полка, «Хочу прочитать», сессия, своя обложка, слой, шрифт,
    /// каталог и пресет профиля.
    static func filledLibrary(at root: URL, sandbox: Sandbox) async throws -> (LibraryStore, ProfileStores, BookRecord) {
        let store = LibraryStore(root: root)
        let keychain = KeychainStore(service: "MBook.Tests.\(UUID().uuidString)")
        let profile = ProfileStores(root: root, library: store, keychain: keychain)
        guard case .imported(let book) = try await store.importBook(from: Self.book("fb2-utf8.fb2")),
              case .imported(let second) = try await store.importBook(from: Self.book("epub-basic.epub")) else {
            throw BackupError.failed("не импортировалась")
        }
        var notes = BookAnnotations()
        notes.highlights = [Highlight(spineIndex: 0, startOffset: 3, endOffset: 20, text: "цитата", tags: ["важное"], createdAt: t0)]
        notes.bookmarks = [Bookmark(spineIndex: 0, characterOffset: 10, preview: "Начало", createdAt: t0)]
        notes.words = [VocabularyWord(term: "слово", context: "контекст", spineIndex: 0, characterOffset: 5, createdAt: t0)]
        try await store.save(notes, for: book.id)
        await store.updateProgress(bookID: book.id, locator: ReadingLocator(spineIndex: 0, characterOffset: 42, elementID: nil, progression: 0.3))
        await store.setFinished(bookID: second.id, rating: 5, review: "Хорошо")
        _ = try await store.createCollection(named: "Любимое", with: [book.id, second.id])
        _ = try await store.saveSmartCollection(SmartCollection(name: "Читаю", rules: []), at: t0)
        _ = try await store.addToWishlist([WishlistItem(title: "Анна Каренина", authors: ["Толстой"], addedAt: t0)])
        await store.record(ReadingSession(bookID: book.id, startedAt: t0, endedAt: t0 + 600, activeSeconds: 600, pagesForward: 5,
                                          charactersRead: 9000, startProgression: 0, endProgression: 0.3))
        try await store.setCover(bookID: second.id, data: Data([0xFF, 0xD8, 0xFF, 1, 2, 3]))
        try await store.saveLayers([NotesLayer(author: "Аня", importedAt: t0,
            highlights: [Highlight(spineIndex: 0, startOffset: 1, endOffset: 5, text: "чужая", createdAt: t0)])], for: book.id)
        let fonts = root.appendingPathComponent("Fonts", isDirectory: true)
        try FileManager.default.createDirectory(at: fonts, withIntermediateDirectories: true)
        try Data("не совсем шрифт".utf8).write(to: fonts.appendingPathComponent("Literata.ttf"))
        let catalog = OPDSCatalog(title: "Calibre", url: URL(string: "https://calibre.example/opds")!, username: "max")
        try await profile.catalogs.save(catalog, password: "секрет-пароль")
        sandbox.secrets.append((keychain, catalog.id.uuidString))
        try await profile.presets.save(ReaderPreset(name: "Ночь", settings: ReaderSettings(fontSize: 22)), at: t0)
        // Кэш и служебное этого устройства — в копию не идут.
        try Data("{}".utf8).write(to: root.appendingPathComponent("inbox-folder.json"))
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Incoming"), withIntermediateDirectories: true)
        try Data("недокачано".utf8).write(to: root.appendingPathComponent("Incoming/x.epub"))
        return (store, profile, book)
    }

    /// Все файлы папки, кроме служебных, — путь → содержимое.
    static func contents(of root: URL) -> [String: Data] {
        var result: [String: Data] = [:]
        let rootPath = root.resolvingSymlinksInPath().path
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey]) else { return [:] }
        for case let url as URL in enumerator where (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true {
            let relative = String(url.resolvingSymlinksInPath().path.dropFirst(rootPath.count + 1))
            if relative.hasPrefix("Incoming") || relative == "inbox-folder.json" { continue }
            result[relative] = try? Data(contentsOf: url)
        }
        return result
    }

    static func settingsSuite() -> (UserDefaults, String) {
        let name = "mbook-backup-tests-\(UUID().uuidString)"
        return (UserDefaults(suiteName: name)!, name)
    }

    @Test("Копия → «Заменить всё» в пустую папку: всё совпадает до байта, настройки — тоже")
    func roundTrip() async throws {
        let sandbox = Sandbox()
        let source = sandbox.root("a")
        let (store, profile, book) = try await Self.filledLibrary(at: source, sandbox: sandbox)
        let (defaults, domain) = Self.settingsSuite()
        defer { defaults.removePersistentDomain(forName: domain) }
        defaults.set(25, forKey: "goal.minutes")
        defaults.set(Data([1, 2, 3]), forKey: "reader.settings")
        defaults.set(Data([9]), forKey: "sync.folderBookmark")
        defaults.set("dev-1", forKey: "sync.deviceID")
        defaults.set(Data([7]), forKey: "inboxFolder.bookmark")

        let url = sandbox.base.appendingPathComponent(BackupWriter.fileName(at: Self.t0))
        let manifest = try await BackupWriter.create(
            at: url, library: store, profile: profile,
            options: BackupOptions(includesBooks: true, appVersion: "1.0", device: Self.device,
                                   settings: BackupSettings.archive(defaults, domain: domain)),
            now: Self.t0
        )
        #expect(manifest.counts.books == 2)
        #expect(manifest.counts.bookFiles == 2)
        #expect(manifest.counts.highlights == 1)
        #expect(manifest.counts.words == 1)
        #expect(manifest.counts.catalogs == 1)
        #expect(manifest.counts.fonts == 1)
        #expect(manifest.counts.settings == 2)
        #expect(!manifest.entries.contains { $0.path.contains("Incoming") || $0.path.contains("inbox-folder") })
        // Пароль каталога — в Связке ключей, не в копии.
        let raw = try Data(contentsOf: url)
        #expect(raw.range(of: Data("секрет-пароль".utf8)) == nil)

        let file = try BackupFile.open(url)
        #expect(file.manifest == manifest)
        let target = LibraryStore(root: sandbox.root("b"))
        let targetProfile = ProfileStores(root: sandbox.root("b"), library: target, keychain: KeychainStore(service: "MBook.Tests.\(UUID().uuidString)"))
        let report = try await BackupRestore.replaceAll(from: file, library: target, profile: targetProfile)
        #expect(Self.contents(of: sandbox.root("b")) == Self.contents(of: source))
        #expect(await target.books().map(\.id).sorted { $0.uuidString < $1.uuidString }
            == (await store.books()).map(\.id).sorted { $0.uuidString < $1.uuidString })
        #expect(await target.annotations(for: book.id) == (await store.annotations(for: book.id)))
        #expect(await target.book(id: book.id)?.locator?.characterOffset == 42)
        #expect(await targetProfile.catalogs.catalogs().map(\.title) == ["Calibre"])
        #expect(await targetProfile.catalogs.needsPassword(await targetProfile.catalogs.catalogs()[0]))

        let (restored, restoredDomain) = Self.settingsSuite()
        defer { restored.removePersistentDomain(forName: restoredDomain) }
        restored.set("своё", forKey: "library.sort")
        restored.set("dev-2", forKey: "sync.deviceID")
        BackupSettings.replace(in: restored, domain: restoredDomain, with: try BackupSettings.decode(try #require(report.settings)))
        #expect(restored.integer(forKey: "goal.minutes") == 25)
        #expect(restored.data(forKey: "reader.settings") == Data([1, 2, 3]))
        #expect(restored.string(forKey: "library.sort") == nil)
        #expect(restored.string(forKey: "sync.deviceID") == "dev-2")
        #expect(restored.data(forKey: "sync.folderBookmark") == nil)
        #expect(restored.data(forKey: "inboxFolder.bookmark") == nil)
    }

    @Test("«Только данные»: книги без файлов ложатся выгруженными, тот же файл возвращает книгу")
    func dataOnly() async throws {
        let sandbox = Sandbox()
        let (store, profile, book) = try await Self.filledLibrary(at: sandbox.root("a"), sandbox: sandbox)
        let url = sandbox.base.appendingPathComponent("data.mbookbackup")
        let manifest = try await BackupWriter.create(
            at: url, library: store, profile: profile,
            options: BackupOptions(includesBooks: false, appVersion: "1.0", device: Self.device, settings: nil)
        )
        #expect(manifest.counts.bookFiles == 0)
        #expect(!manifest.entries.contains { $0.path.hasSuffix("/" + book.fileName) })
        #expect(manifest.entries.contains { $0.path.hasSuffix("\(book.id.uuidString)/annotations.json") })

        let target = LibraryStore(root: sandbox.root("b"))
        _ = try await BackupRestore.replaceAll(from: try BackupFile.open(url), library: target, profile: nil)
        let restored = try #require(await target.book(id: book.id))
        #expect(restored.isOffloaded)
        guard case .imported(let back) = try await target.importBook(from: Self.book("fb2-utf8.fb2")) else {
            Issue.record("файл не вернулся к книге")
            return
        }
        #expect(back.id == book.id)
        #expect(!back.isOffloaded)
        #expect(await target.books().count == 2)
        #expect(await target.annotations(for: book.id).highlights.count == 1)
    }

    @Test("Выгруженная в iCloud книга — в копии только запись и заметки")
    func offloadedBook() async throws {
        let sandbox = Sandbox()
        let (store, profile, book) = try await Self.filledLibrary(at: sandbox.root("a"), sandbox: sandbox)
        try await store.markOffloaded(bookID: book.id)
        let url = sandbox.base.appendingPathComponent("off.mbookbackup")
        let manifest = try await BackupWriter.create(
            at: url, library: store, profile: profile,
            options: BackupOptions(includesBooks: true, appVersion: "1.0", device: Self.device, settings: nil)
        )
        #expect(manifest.counts.offloaded == 1)
        #expect(manifest.counts.bookFiles == 1)
        #expect(manifest.offloadedTitles == [book.title])
    }

    @Test("Обрезанный, испорченный и не тот файл не принимаются, прежняя библиотека цела")
    func corruptArchives() async throws {
        let sandbox = Sandbox()
        let (store, profile, _) = try await Self.filledLibrary(at: sandbox.root("a"), sandbox: sandbox)
        let url = sandbox.base.appendingPathComponent("full.mbookbackup")
        try await BackupWriter.create(at: url, library: store, profile: profile,
                                      options: BackupOptions(includesBooks: true, appVersion: "1.0", device: Self.device, settings: nil))
        let full = try Data(contentsOf: url)

        // Обрезан: конца центрального каталога нет.
        let cut = sandbox.base.appendingPathComponent("cut.mbookbackup")
        try full.prefix(full.count / 2).write(to: cut)
        #expect(throws: BackupError.self) { try BackupFile.open(cut) }

        // Не ZIP вовсе.
        let junk = sandbox.base.appendingPathComponent("junk.mbookbackup")
        try Data("просто текст".utf8).write(to: junk)
        #expect(throws: BackupError.notBackup) { try BackupFile.open(junk) }

        // Испорчен байт книги: оглавление цело, но сумма не сходится — и ничего не тронуто.
        let file = try BackupFile.open(url)
        let entry = try #require(file.manifest.entries.first { $0.path.hasSuffix(".fb2") })
        let local = try #require(file.reader.entries[entry.path])
        var damaged = full
        let header = Int(local.localOffset)
        let nameLength = Int(damaged[header + 26]) | Int(damaged[header + 27]) << 8
        let extraLength = Int(damaged[header + 28]) | Int(damaged[header + 29]) << 8
        damaged[header + 30 + nameLength + extraLength + 10] ^= 0xFF
        let bad = sandbox.base.appendingPathComponent("bad.mbookbackup")
        try damaged.write(to: bad)
        let target = LibraryStore(root: sandbox.root("b"))
        guard case .imported = try await target.importBook(from: Self.book("fb2-bom.fb2")) else {
            Issue.record("не импортировалась")
            return
        }
        let before = Self.contents(of: sandbox.root("b"))
        await #expect(throws: BackupError.self) {
            _ = try await BackupRestore.replaceAll(from: try BackupFile.open(bad), library: target, profile: nil)
        }
        #expect(Self.contents(of: sandbox.root("b")) == before)
        await #expect(throws: BackupError.self) {
            _ = try await BackupRestore.merge(from: try BackupFile.open(bad), library: target, profile: nil, device: Self.device)
        }
        #expect(Self.contents(of: sandbox.root("b")) == before)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: sandbox.root("b").deletingLastPathComponent().path)
        #expect(leftovers == ["MBook"])
    }

    @Test("Без манифеста и с лишним файлом — не копия; копия новее приложения — «обновите»")
    func manifestChecks() throws {
        let sandbox = Sandbox()
        try FileManager.default.createDirectory(at: sandbox.base, withIntermediateDirectories: true)

        let bare = sandbox.base.appendingPathComponent("bare.mbookbackup")
        let writer = try BackupZipWriter(url: bare)
        _ = try writer.add(data: Data("[]".utf8), name: "library/library.json")
        try writer.finish()
        #expect(throws: BackupError.notBackup) { try BackupFile.open(bare) }

        func archive(_ manifest: BackupManifest, extra: Bool = false, to name: String) throws -> URL {
            let url = sandbox.base.appendingPathComponent(name)
            let writer = try BackupZipWriter(url: url)
            var manifest = manifest
            let written = try writer.add(data: Data("[]".utf8), name: "library/library.json")
            manifest.entries = [.init(path: "library/library.json", size: written.size, sha256: written.sha256)]
            if extra { _ = try writer.add(data: Data("x".utf8), name: "library/подложено.json") }
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            _ = try writer.add(data: try encoder.encode(manifest), name: "manifest.json")
            try writer.finish()
            return url
        }
        let base = BackupManifest(kind: BackupManifest.kindValue, format: BackupManifest.currentFormat, appVersion: "1", createdAt: Self.t0,
                                  deviceName: "Mac", deviceID: "mac", includesBooks: false, counts: .init(), offloadedTitles: [], entries: [])
        #expect(try BackupFile.open(try archive(base, to: "ok.mbookbackup")).manifest.deviceName == "Mac")
        var future = base
        future.format = BackupManifest.currentFormat + 1
        #expect(throws: BackupError.newerFormat) { try BackupFile.open(try archive(future, to: "future.mbookbackup")) }
        var other = base
        other.kind = "something-else"
        #expect(throws: BackupError.notBackup) { try BackupFile.open(try archive(other, to: "other.mbookbackup")) }
        #expect(throws: BackupError.self) { try BackupFile.open(try archive(base, extra: true, to: "extra.mbookbackup")) }
    }

    @Test("ZIP64: размеры и смещения в 64-битных полях читаются обратно")
    func zip64RoundTrip() throws {
        let sandbox = Sandbox()
        try FileManager.default.createDirectory(at: sandbox.base, withIntermediateDirectories: true)
        let url = sandbox.base.appendingPathComponent("z.zip")
        let writer = try BackupZipWriter(url: url)
        let payload = Data((0..<3_000_000).map { UInt8($0 % 251) })
        let source = sandbox.base.appendingPathComponent("payload.bin")
        try payload.write(to: source)
        let first = try writer.add(file: source, name: "library/Books/x/original.pdf")
        let second = try writer.add(data: Data("ё".utf8), name: "library/имя.json")
        try writer.finish()
        let reader = try BackupZipReader(url: url)
        #expect(reader.entries.count == 2)
        #expect(reader.entries["library/Books/x/original.pdf"]?.size == UInt64(payload.count))
        let out = sandbox.base.appendingPathComponent("out.bin")
        try reader.extract("library/Books/x/original.pdf", to: out, sha256: first.sha256)
        #expect(try Data(contentsOf: out) == payload)
        #expect(try reader.data("library/имя.json") == Data("ё".utf8))
        #expect(throws: BackupError.self) { try reader.extract("library/имя.json", to: out, sha256: first.sha256) }
        #expect(second.size == 2)
    }

    @Test("«Объединить»: книги по SHA-256, заметки и сессии сливаются, удалённое здесь не воскресает")
    func merge() async throws {
        let sandbox = Sandbox()
        let (store, profile, book) = try await Self.filledLibrary(at: sandbox.root("a"), sandbox: sandbox)
        let url = sandbox.base.appendingPathComponent("merge.mbookbackup")
        try await BackupWriter.create(at: url, library: store, profile: profile,
                                      options: BackupOptions(includesBooks: true, appVersion: "1.0", device: Self.device, settings: nil))
        let theirs = await store.annotations(for: book.id)

        // Здесь — та же книга (свой id), своя цитата, и цитата из копии уже удалена.
        let target = LibraryStore(root: sandbox.root("b"))
        let targetProfile = ProfileStores(root: sandbox.root("b"), library: target, keychain: KeychainStore(service: "MBook.Tests.\(UUID().uuidString)"))
        guard case .imported(let mine) = try await target.importBook(from: Self.book("fb2-utf8.fb2")) else {
            Issue.record("не импортировалась")
            return
        }
        var local = BookAnnotations()
        local.highlights = [Highlight(spineIndex: 0, startOffset: 50, endOffset: 60, text: "своя", createdAt: Self.t0)]
        local.bookmarks = theirs.bookmarks
        local.removeBookmarks(Set(theirs.bookmarks.map(\.id)), at: Date())
        try await target.save(local, for: mine.id)
        try await targetProfile.presets.save(ReaderPreset(name: "Свой", settings: ReaderSettings(fontSize: 18)), at: Self.t0)

        let file = try BackupFile.open(url)
        let preview = await BackupRestore.preview(file, library: target, profile: targetProfile)
        #expect(preview.booksMatched == 1)
        #expect(preview.booksNew == 1)
        #expect(preview.highlights == 1)
        #expect(preview.collections == 1)
        #expect(preview.catalogs == 1)
        #expect(preview.sessions == 1)

        let report = try await BackupRestore.merge(from: file, library: target, profile: targetProfile, device: SyncDevice(id: "mac", name: "Mac"))
        #expect(!report.lines.isEmpty)
        let books = await target.books()
        #expect(books.count == 2)
        #expect(Set(books.map(\.contentHash)).count == 2)
        let merged = await target.annotations(for: mine.id)
        #expect(Set(merged.highlights.map(\.text)) == ["своя", "цитата"])
        #expect(merged.bookmarks.isEmpty)
        #expect(merged.words.count == 1)
        #expect(await target.layers(for: mine.id).count == 1)
        #expect(await target.book(id: mine.id)?.locator?.characterOffset == 42)
        #expect(await target.readingSessions().map(\.bookID) == [mine.id])
        #expect(await target.collections().first?.bookIDs.count == 2)
        #expect(await target.wishlist().count == 1)
        #expect(Set(await targetProfile.presets.presets().map(\.name)) == ["Свой", "Ночь"])
        #expect(await targetProfile.catalogs.catalogs().count == 1)
        let second = try #require(books.first { $0.id != mine.id })
        #expect(second.rating == 5)
        #expect(second.hasCover)
        #expect(FileManager.default.fileExists(atPath: sandbox.root("b").appendingPathComponent("Fonts/Literata.ttf").path))

        // Повторное слияние ничего не добавляет.
        let again = try await BackupRestore.merge(from: file, library: target, profile: targetProfile, device: SyncDevice(id: "mac", name: "Mac"))
        #expect(await target.books().count == 2)
        #expect(await target.readingSessions().count == 1)
        #expect(!again.lines.contains { $0.hasPrefix("Новые книги") })
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: sandbox.root("b").deletingLastPathComponent().path)
        #expect(leftovers == ["MBook"])
    }

    @Test("Автокопии: остаются последние N, чужие файлы в папке не трогаются")
    func prune() throws {
        let sandbox = Sandbox()
        try FileManager.default.createDirectory(at: sandbox.base, withIntermediateDirectories: true)
        let dates = (0..<5).map { Self.t0 + Double($0) * 7 * 86_400 }
        for date in dates { try Data().write(to: sandbox.base.appendingPathComponent(BackupWriter.fileName(at: date))) }
        try Data().write(to: sandbox.base.appendingPathComponent("моя копия.mbookbackup"))
        try Data().write(to: sandbox.base.appendingPathComponent("заметки.txt"))
        let removed = BackupWriter.prune(in: sandbox.base, keep: 3)
        #expect(removed.count == 2)
        let left = try FileManager.default.contentsOfDirectory(atPath: sandbox.base.path).sorted()
        #expect(left.count == 5)
        #expect(left.contains(BackupWriter.fileName(at: dates[4])))
        #expect(!left.contains(BackupWriter.fileName(at: dates[0])))
        #expect(left.contains("моя копия.mbookbackup"))
    }

    @Test("Переносимые настройки: без закладок папок, id устройства и системных ключей")
    func portableKeys() {
        #expect(BackupSettings.isPortable("reader.settings"))
        #expect(BackupSettings.isPortable("goal.minutes"))
        #expect(BackupSettings.isPortable("kosync.username"))
        #expect(!BackupSettings.isPortable("sync.deviceID"))
        #expect(!BackupSettings.isPortable("familyShelf.folderBookmark"))
        #expect(!BackupSettings.isPortable("export.obsidianFolder"))
        #expect(!BackupSettings.isPortable("backup.folderBookmark"))
        #expect(!BackupSettings.isPortable("AppleLanguages"))
        #expect(!BackupSettings.isPortable("NSWindow Frame main"))
    }
}
