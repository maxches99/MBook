import Foundation
import MBookDomain
import Testing
@testable import MBookLibrary
@testable import MBookSync

@Suite("Общая полка")
struct FamilyShelfTests {
    static let t0 = Date(timeIntervalSince1970: 1_790_000_000)

    static func book(_ hash: String, at date: Date) -> FamilyShelfBook {
        FamilyShelfBook(hash: hash, title: "Книга \(hash)", authors: ["Автор"], fileName: "\(hash).fb2", fileSize: 10, addedAt: date)
    }

    // MARK: - Слияние

    @Test("Слияние полок: кто положил первым, метка удаления, положили заново")
    func mergeEntries() {
        let anna = FamilyMemberShelf(added: [Self.book("a", at: Self.t0), Self.book("b", at: Self.t0 + 10)])
        let boris = FamilyMemberShelf(added: [Self.book("a", at: Self.t0 + 5)])
        var entries = FamilyShelfMerge.entries(["anna": anna, "boris": boris])
        #expect(entries.map(\.book.hash) == ["b", "a"], "свежие — сверху")
        #expect(entries.first { $0.id == "a" }?.addedBy == "anna", "положивший — самый ранний")

        // Борис убрал «a» для всех: у Анны в shelf.json запись осталась, но она старше метки.
        let borisRemoved = FamilyMemberShelf(removed: ["a": Self.t0 + 20])
        entries = FamilyShelfMerge.entries(["anna": anna, "boris": borisRemoved])
        #expect(entries.map(\.book.hash) == ["b"], "убранная книга воскресла из чужой старой записи")

        // Анна положила заново — позже метки: книга вернулась.
        let annaAgain = FamilyMemberShelf(added: [Self.book("a", at: Self.t0 + 30), Self.book("b", at: Self.t0 + 10)])
        entries = FamilyShelfMerge.entries(["anna": annaAgain, "boris": borisRemoved])
        #expect(Set(entries.map(\.book.hash)) == ["a", "b"])
        #expect(FamilyShelfMerge.removals(["anna": annaAgain, "boris": borisRemoved]) == ["a": Self.t0 + 20])
    }

    @Test("Убрать без вопроса может только положивший")
    func removalRights() {
        let entry = FamilyShelfEntry(book: Self.book("a", at: Self.t0), addedBy: "anna")
        #expect(!FamilyShelfMerge.needsConfirmation(entry, me: "anna"))
        #expect(FamilyShelfMerge.needsConfirmation(entry, me: "boris"))
    }

    @Test("«Новое»: чужое и позже последнего просмотра")
    func newEntries() {
        let entries = [
            FamilyShelfEntry(book: Self.book("own", at: Self.t0 + 100), addedBy: "boris"),
            FamilyShelfEntry(book: Self.book("old", at: Self.t0), addedBy: "anna"),
            FamilyShelfEntry(book: Self.book("new", at: Self.t0 + 100), addedBy: "anna"),
        ]
        #expect(FamilyShelfMerge.newEntries(entries, me: "boris", seenAt: Self.t0 + 50).map(\.id) == ["new"])
        #expect(FamilyShelfMerge.newEntries(entries, me: "boris", seenAt: nil).map(\.id) == ["old", "new"])
        #expect(FamilyShelfMerge.newEntries(entries, me: "boris", seenAt: Self.t0 + 200).isEmpty)
    }

    @Test("Приватность: в папку уходит только то, чем решили делиться")
    func privacy() {
        let quote = Highlight(spineIndex: 1, startOffset: 0, endOffset: 5, text: "слово", color: .yellow)
        let state = BookSyncState(
            bookHash: "h", title: "Т", deviceID: "d", deviceName: "iPhone",
            progress: SyncedProgress(locator: ReadingLocator(spineIndex: 1, characterOffset: 3, progression: 0.5), updatedAt: Self.t0, deviceName: "iPhone"),
            annotations: BookAnnotations(highlights: [quote]),
            review: SyncedReview(finishedAt: nil, rating: 5, review: "личное", updatedAt: Self.t0)
        )
        let byDefault = FamilyShelfMerge.published(state, privacy: FamilyPrivacy())
        #expect(byDefault.progress != nil)
        #expect(byDefault.annotations.highlights.isEmpty, "цитаты по умолчанию не публикуются")
        #expect(byDefault.review == nil, "оценка и отзыв не уходят никогда")
        let all = FamilyShelfMerge.published(state, privacy: FamilyPrivacy(shareProgress: true, shareQuotes: true))
        #expect(all.annotations.highlights == [quote])
        let nothing = FamilyShelfMerge.published(state, privacy: FamilyPrivacy(shareProgress: false, shareQuotes: false))
        #expect(nothing.progress == nil)
    }

    @Test("Участник: инициалы и постоянный цвет")
    func member() {
        #expect(FamilyMember(id: "x", name: "Анна Петрова").initials == "АП")
        #expect(FamilyMember(id: "x", name: " мама ").initials == "М")
        #expect(FamilyMember(id: "x", name: "").name == "Без имени")
        #expect(FamilyMember(id: "abc", name: "А").color == FamilyMember(id: "abc", name: "Б").color)
        #expect((0..<FamilyMember.paletteSize).contains(FamilyMember.defaultColor(for: UUID().uuidString)))
        #expect(FamilyShelfMerge.stableUUID("x") == FamilyShelfMerge.stableUUID("x"))
        #expect(FamilyShelfMerge.stableUUID("x") != FamilyShelfMerge.stableUUID("y"))
    }

    // MARK: - Папка

    /// Семья: Анна (iPhone и Mac — один участник) и Борис, у каждого устройства своя библиотека.
    struct Family {
        let root: URL
        let folder: URL
        let transport: FolderFamilyShelfTransport
        let anna = FamilyMember(id: "anna", name: "Анна")
        let boris = FamilyMember(id: "boris", name: "Борис")
        let annaPhone: LibraryStore
        let annaMac: LibraryStore
        let borisPhone: LibraryStore
        let annaBook: BookRecord

        static func make() async throws -> Family {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("family-\(UUID().uuidString)")
            let folder = root.appendingPathComponent("iCloud Drive/Семейная полка")
            let file = CorpusTests.directory.appendingPathComponent("fb2-utf8.fb2")
            let annaPhone = LibraryStore(root: root.appendingPathComponent("anna-phone"))
            guard case .imported(let annaBook) = try await annaPhone.importBook(from: file, announce: false) else { throw CocoaError(.fileReadUnknown) }
            return Family(
                root: root, folder: folder, transport: FolderFamilyShelfTransport(root: folder),
                annaPhone: annaPhone, annaMac: LibraryStore(root: root.appendingPathComponent("anna-mac")),
                borisPhone: LibraryStore(root: root.appendingPathComponent("boris-phone")), annaBook: annaBook
            )
        }

        func engine(_ store: LibraryStore, _ member: FamilyMember, device: String, privacy: FamilyPrivacy = FamilyPrivacy()) -> FamilyShelfEngine {
            FamilyShelfEngine(store: store, transport: transport, me: member, device: SyncDevice(id: device, name: device), privacy: privacy)
        }
    }

    @Test("Раскладка: книга в books/, участник и его полка в members/<id>/")
    func layout() async throws {
        let family = try await Family.make()
        defer { try? FileManager.default.removeItem(at: family.root) }
        let anna = family.engine(family.annaPhone, family.anna, device: "anna-iphone")
        _ = await anna.syncAll()
        let book = try await anna.put(family.annaBook)
        #expect(book.fileName == "\(family.annaBook.contentHash).fb2")

        let manager = FileManager.default
        #expect(manager.fileExists(atPath: family.folder.appendingPathComponent("books/\(book.fileName)").path))
        #expect(manager.fileExists(atPath: family.folder.appendingPathComponent("members/anna/member.json").path))
        #expect(manager.fileExists(atPath: family.folder.appendingPathComponent("members/anna/shelf.json").path))
        let copied = try Data(contentsOf: family.folder.appendingPathComponent("books/\(book.fileName)"))
        #expect(LibraryStore.contentHash(of: copied) == family.annaBook.contentHash)

        // Положить второй раз — ни второй записи, ни второго файла.
        _ = try await anna.put(family.annaBook)
        #expect(await family.transport.shelves()["anna"]?.added.count == 1)
        #expect(try manager.contentsOfDirectory(atPath: family.folder.appendingPathComponent("books").path).filter { $0.hasSuffix(".fb2") }.count == 1)

        let snapshot = await anna.snapshot()
        #expect(snapshot.entries.map(\.addedBy) == ["anna"])
        #expect(snapshot.local[book.hash] == family.annaBook.id)
        #expect(snapshot.member("anna")?.name == "Анна")
    }

    @Test("Книга Анны у Бориса: открывается из папки, кто на каком проценте — у обоих")
    func openAndReaders() async throws {
        let family = try await Family.make()
        defer { try? FileManager.default.removeItem(at: family.root) }
        let anna = family.engine(family.annaPhone, family.anna, device: "anna-iphone")
        let boris = family.engine(family.borisPhone, family.boris, device: "boris-iphone")
        _ = await anna.syncAll()
        _ = await boris.syncAll()
        try await anna.put(family.annaBook)
        await family.annaPhone.updateProgress(bookID: family.annaBook.id, locator: ReadingLocator(spineIndex: 1, characterOffset: 10, progression: 0.25))
        _ = await anna.syncAll()

        let seen = await boris.snapshot()
        let entry = try #require(seen.entries.first)
        #expect(entry.addedBy == "anna")
        #expect(seen.local.isEmpty, "у Бориса книги ещё нет")
        #expect(seen.readers[entry.id]?.map(\.memberID) == ["anna"])
        #expect(seen.readers[entry.id]?.first?.percent == 25)
        #expect(FamilyShelfMerge.newEntries(seen.entries, me: "boris", seenAt: nil).count == 1)

        let record = try await boris.open(entry, timeout: .seconds(1))
        #expect(record.contentHash == entry.book.hash)
        #expect(await family.borisPhone.books().count == 1)
        #expect(record.locator == nil, "место Анны Борису не переносится — у каждого своё")
        // Открыть второй раз — та же запись, без второй копии.
        #expect(try await boris.open(entry, timeout: .seconds(1)).id == record.id)

        await family.borisPhone.updateProgress(bookID: record.id, locator: ReadingLocator(spineIndex: 2, characterOffset: 5, progression: 0.6))
        let report = await boris.syncAll()
        #expect(report.failures.isEmpty)
        #expect(FileManager.default.fileExists(atPath: family.folder.appendingPathComponent("members/boris/\(entry.id)/boris-iphone.json").path))
        let readers = try #require(await anna.snapshot().readers[entry.id])
        #expect(Set(readers.map(\.memberID)) == ["anna", "boris"])
        #expect(readers.first { $0.memberID == "boris" }?.percent == 60)
        let annaBook = try #require(await family.annaPhone.book(id: family.annaBook.id))
        #expect(annaBook.locator?.progression == 0.25, "место Бориса не перебило место Анны")
    }

    @Test("Один человек, два устройства: общий members/<id>/, копии по устройствам")
    func samePersonTwoDevices() async throws {
        let family = try await Family.make()
        defer { try? FileManager.default.removeItem(at: family.root) }
        let phone = family.engine(family.annaPhone, family.anna, device: "anna-iphone", privacy: FamilyPrivacy(shareQuotes: true))
        let mac = family.engine(family.annaMac, family.anna, device: "anna-mac", privacy: FamilyPrivacy(shareQuotes: true))
        try await phone.put(family.annaBook)
        await family.annaPhone.updateProgress(bookID: family.annaBook.id, locator: ReadingLocator(spineIndex: 1, characterOffset: 300, progression: 0.4))
        let quote = Highlight(spineIndex: 1, startOffset: 10, endOffset: 20, text: "цитата", color: .green)
        try await family.annaPhone.save(BookAnnotations(highlights: [quote]), for: family.annaBook.id)
        _ = await phone.syncAll()

        let entry = try #require(await mac.snapshot().entries.first)
        let onMac = try await mac.open(entry, timeout: .seconds(1))
        let fresh = try #require(await family.annaMac.book(id: onMac.id))
        #expect(fresh.locator?.characterOffset == 300, "место с iPhone приехало на Mac того же человека")
        #expect(await family.annaMac.annotations(for: onMac.id).highlights.map(\.id) == [quote.id])
        let dir = family.folder.appendingPathComponent("members/anna/\(entry.id)")
        #expect(Set(try FileManager.default.contentsOfDirectory(atPath: dir.path)) == ["anna-iphone.json", "anna-mac.json"])
        #expect(try FileManager.default.contentsOfDirectory(atPath: family.folder.appendingPathComponent("members").path) == ["anna"])
    }

    @Test("Цитаты семьи: не публикуются без разрешения, показываются слоем с подписью, выключаются")
    func familyQuotes() async throws {
        let family = try await Family.make()
        defer { try? FileManager.default.removeItem(at: family.root) }
        var anna = family.engine(family.annaPhone, family.anna, device: "anna-iphone")
        let borisShows = family.engine(family.borisPhone, family.boris, device: "boris-iphone", privacy: FamilyPrivacy(showFamilyQuotes: true))
        _ = await anna.syncAll()
        try await anna.put(family.annaBook)
        let quote = Highlight(spineIndex: 1, startOffset: 10, endOffset: 20, text: "цитата", color: .yellow)
        try await family.annaPhone.save(BookAnnotations(highlights: [quote]), for: family.annaBook.id)
        _ = await anna.syncAll()

        let entry = try #require(await borisShows.snapshot().entries.first)
        let record = try await borisShows.open(entry, timeout: .seconds(1))
        _ = await borisShows.syncAll()
        #expect(await family.borisPhone.layers(for: record.id).isEmpty, "Анна цитатами не делится — их нет и в папке")
        let published = try await family.transport.states(member: "anna", bookHash: entry.id)
        #expect(published.allSatisfy { $0.annotations.highlights.isEmpty })

        anna = family.engine(family.annaPhone, family.anna, device: "anna-iphone", privacy: FamilyPrivacy(shareQuotes: true))
        _ = await anna.syncAll()
        _ = await borisShows.syncAll()
        let layers = await family.borisPhone.layers(for: record.id)
        #expect(layers.count == 1)
        #expect(layers.first?.familyMemberID == "anna")
        #expect(layers.first?.title == "Цитаты: Анна")
        #expect(layers.first?.highlights.map(\.id) == [quote.id])
        #expect(await family.borisPhone.annotations(for: record.id).highlights.isEmpty, "чужие цитаты не смешиваются со своими")

        // Борис скрыл слой — новый проход решение не сбрасывает и слой не удваивает.
        try await family.borisPhone.setLayer(layers[0].id, hidden: true, for: record.id)
        _ = await borisShows.syncAll()
        #expect(await family.borisPhone.layers(for: record.id).map(\.isHidden) == [true])

        // Показ выключили — слоя нет.
        let borisHides = family.engine(family.borisPhone, family.boris, device: "boris-iphone")
        _ = await borisHides.syncAll()
        #expect(await family.borisPhone.layers(for: record.id).isEmpty)
    }

    @Test("Место чтения можно не публиковать")
    func progressPrivacy() async throws {
        let family = try await Family.make()
        defer { try? FileManager.default.removeItem(at: family.root) }
        let anna = family.engine(family.annaPhone, family.anna, device: "anna-iphone", privacy: FamilyPrivacy(shareProgress: false))
        let boris = family.engine(family.borisPhone, family.boris, device: "boris-iphone")
        try await anna.put(family.annaBook)
        await family.annaPhone.updateProgress(bookID: family.annaBook.id, locator: ReadingLocator(spineIndex: 1, characterOffset: 10, progression: 0.3))
        _ = await anna.syncAll()
        let entry = try #require(await boris.snapshot().entries.first)
        #expect(await boris.snapshot().readers[entry.id] == nil)
        #expect(await anna.snapshot().readers[entry.id]?.map(\.memberID) == ["anna"], "себя видно и без публикации")
    }

    @Test("Удаление для всех: файл уходит, книга не воскресает, своя копия остаётся")
    func removal() async throws {
        let family = try await Family.make()
        defer { try? FileManager.default.removeItem(at: family.root) }
        let anna = family.engine(family.annaPhone, family.anna, device: "anna-iphone")
        let boris = family.engine(family.borisPhone, family.boris, device: "boris-iphone", privacy: FamilyPrivacy(showFamilyQuotes: true))
        let book = try await anna.put(family.annaBook)
        let entry = try #require(await boris.snapshot().entries.first)
        let record = try await boris.open(entry, timeout: .seconds(1))
        #expect(FamilyShelfMerge.needsConfirmation(entry, me: "boris"))

        try await boris.remove(hash: entry.id)
        #expect(await anna.snapshot().entries.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: family.folder.appendingPathComponent("books/\(book.fileName)").path))
        #expect(await family.transport.shelves()["anna"]?.added.count == 1, "в чужой shelf.json никто не пишет")
        #expect(await family.borisPhone.book(id: record.id) != nil, "своя копия в библиотеке остаётся")
        #expect(await family.annaPhone.book(id: family.annaBook.id) != nil)

        // Анна положила заново (в ту же секунду — даты с долями секунды) — книга вернулась и файл тоже.
        try await Task.sleep(for: .milliseconds(20))
        try await anna.put(family.annaBook)
        #expect(await boris.snapshot().entries.map(\.id) == [entry.id])
        #expect(FileManager.default.fileExists(atPath: family.folder.appendingPathComponent("books/\(book.fileName)").path))
    }

    @Test("Заглушка iCloud: загрузка заказана, открыть — «ещё загружается»")
    func icloudStub() async throws {
        let family = try await Family.make()
        defer { try? FileManager.default.removeItem(at: family.root) }
        let anna = family.engine(family.annaPhone, family.anna, device: "anna-iphone")
        let boris = family.engine(family.borisPhone, family.boris, device: "boris-iphone")
        let book = try await anna.put(family.annaBook)
        let books = family.folder.appendingPathComponent("books")
        try FileManager.default.moveItem(at: books.appendingPathComponent(book.fileName),
                                         to: books.appendingPathComponent(".\(book.fileName).icloud"))
        let entry = try #require(await boris.snapshot().entries.first)
        await #expect(throws: FamilyShelfError.self) { try await boris.open(entry, timeout: .milliseconds(100)) }
        #expect(await family.borisPhone.books().isEmpty)
        // Заглушка считается файлом: положить ту же книгу ещё раз — не копия поверх.
        try await family.transport.putBookFile(family.annaPhone.fileURL(for: family.annaBook), named: book.fileName)
        #expect(!FileManager.default.fileExists(atPath: books.appendingPathComponent(book.fileName).path))
    }

    @Test("Книга, убранная с устройства, возвращается из books/")
    func restore() async throws {
        let family = try await Family.make()
        defer { try? FileManager.default.removeItem(at: family.root) }
        let anna = family.engine(family.annaPhone, family.anna, device: "anna-iphone")
        try await anna.put(family.annaBook)
        let target = family.root.appendingPathComponent("restored.fb2")
        try await anna.restore(hash: family.annaBook.contentHash, to: target, timeout: .seconds(1))
        #expect(LibraryStore.contentHash(of: try Data(contentsOf: target)) == family.annaBook.contentHash)
        await #expect(throws: FamilyShelfError.self) { try await anna.restore(hash: "нет", to: target, timeout: .seconds(1)) }
    }

    @Test("Аудиокнига на полку не кладётся")
    func audiobook() async throws {
        let family = try await Family.make()
        defer { try? FileManager.default.removeItem(at: family.root) }
        var record = family.annaBook
        record.format = .audio
        await #expect(throws: FamilyShelfError.self) {
            try await family.engine(family.annaPhone, family.anna, device: "x").put(record)
        }
    }
}
