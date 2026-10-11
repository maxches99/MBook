import Foundation
import MBookDomain
import MBookTypeset
import Testing
@testable import MBookLibrary
@testable import MBookReader
@testable import MBookSync

@Suite("Дубликаты и старые версии")
struct DuplicateFinderTests {
    static func book(_ title: String, _ author: String = "Фрэнк Герберт", format: BookFormat = .fb2,
                     hash: String? = nil, isbn: String? = nil, source: String? = nil, identifier: String? = nil,
                     index: Double? = nil) -> BookRecord {
        var record = BookRecord(title: title, authors: [author], seriesIndex: index, format: format,
                                fileName: "x", fileSize: 1, contentHash: hash ?? UUID().uuidString, hasCover: false)
        record.isbn = isbn
        record.sourceURL = source.flatMap(URL.init(string:))
        record.bookIdentifier = identifier
        return record
    }

    /// Глава из ста разных слов: у каждой главы свой текст.
    static func chapter(_ n: Int, words: Int = 100, salt: String = "") -> String {
        "Глава \(n). " + (1...words).map { "слово\(n)м\($0)\(salt)" }.joined(separator: " ") + "."
    }

    static func fingerprint(_ chapters: [String], titles: [String]? = nil) -> BookFingerprint {
        BookFingerprint(chapters: chapters.enumerated().map { index, text in
            BookFingerprint.Chapter(title: titles?[index] ?? "Глава \(index + 1)", text: text)
        })
    }

    // MARK: - Нормализация

    @Test("Название: регистр, «ё», кавычки, приписки в скобках; том — отдельно и одним видом")
    func titles() {
        #expect(Duplicates.title("«Ёлка» (fb2)").base == "елка")
        #expect(Duplicates.title("Ёлка!").base == Duplicates.title("елка").base)
        #expect(Duplicates.title("The Hobbit").base == "hobbit")
        let first = Duplicates.title("Война и мир. Том 1")
        #expect(first.base == Duplicates.title("Война и мир").base)
        #expect(first.base == Duplicates.title("ВОЙНА И МИР (fb2)").base)
        #expect(first.volume == "1")
        #expect(Duplicates.title("Война и мир (т. I)").volume == "1")
        #expect(Duplicates.title("Война и мир. Книга первая").volume == "1")
        #expect(Duplicates.title("War and Peace, Vol. 2").volume == "2")
        #expect(Duplicates.title("Война и мир, том II").volume == "2")
        #expect(Duplicates.title("Книга джунглей").volume == nil)
        #expect(Duplicates.normalizedSource(URL(string: "https://www.archiveofourown.org/works/123/chapters/456?view_adult=true")!)
            == Duplicates.normalizedSource(URL(string: "http://archiveofourown.org/works/123")!))
        #expect(Duplicates.normalizedSource(URL(string: "https://ficbook.net/readfic/77/123#part")!) == "ficbook.net/readfic/77")
    }

    @Test("Кандидаты: тот же файл, название и автор в разных форматах, ISBN, источник, идентификатор; тома и аудио — нет")
    func candidates() {
        let epub = Self.book("Дюна", format: .epub)
        let fb2 = Self.book("«Дюна» (fb2)", "Ф. Герберт")
        let audio = Self.book("Дюна", format: .audio)
        let other = Self.book("Дюна", "Другой Автор")
        let volume1 = Self.book("Война и мир. Том 1", "Лев Толстой")
        let volume2 = Self.book("Война и мир. Том 2", "Лев Толстой")
        let isbnA = Self.book("Sapiens", "Yuval Harari", isbn: "9780062316097")
        let isbnB = Self.book("Sapiens: A Brief History of Humankind", "Юваль Харари", isbn: "9780062316097")
        let ao3A = Self.book("Long Way Home", "Anon", source: "https://archiveofourown.org/works/9/chapters/1")
        let ao3B = Self.book("Long Way Home (WIP)", "Someone", source: "https://archiveofourown.org/works/9")
        let copyA = Self.book("Одно", "Автор А", hash: "same")
        let copyB = Self.book("Совсем другое", "Автор Б", hash: "same")
        let idA = Self.book("Мастер и Маргарита", "Михаил Булгаков", identifier: "urn:uuid:1234-5678-90ab")
        let idB = Self.book("Мастер и Маргарита (роман)", "Булгаков М. А.", identifier: "1234-5678-90AB")
        let books = [epub, fb2, audio, other, volume1, volume2, isbnA, isbnB, ao3A, ao3B, copyA, copyB, idA, idB]

        let groups = Duplicates.candidates(books).map { Set($0.map(\.id)) }
        #expect(groups.contains([epub.id, fb2.id]))
        #expect(groups.contains([isbnA.id, isbnB.id]))
        #expect(groups.contains([ao3A.id, ao3B.id]))
        #expect(groups.contains([copyA.id, copyB.id]))
        #expect(groups.contains([idA.id, idB.id]))
        #expect(!groups.contains { $0.contains(volume1.id) }, "разные тома — разные книги")
        #expect(!groups.contains { $0.contains(audio.id) || $0.contains(other.id) })
        #expect(groups.count == 5)

        // Разные номера в серии — не дубликаты, даже при одном названии.
        let n1 = Self.book("Ведьмак", "Анджей Сапковский", index: 1)
        let n2 = Self.book("Ведьмак", "Анджей Сапковский", index: 2)
        #expect(Duplicates.candidates([n1, n2]).isEmpty)
    }

    @Test("«Не дубликат»: помеченная пара не связывается, а новая копия показывается снова")
    func dismissed() {
        let a = Self.book("Дюна", format: .epub)
        let b = Self.book("Дюна")
        #expect(Duplicates.candidates([a, b], dismissed: [DuplicatePair(b.id, a.id)]).isEmpty)
        let c = Self.book("Дюна", format: .mobi)
        let groups = Duplicates.candidates([a, b, c], dismissed: [DuplicatePair(a.id, b.id)])
        #expect(groups.count == 1)
        #expect(groups.first?.count == 3)
    }

    // MARK: - Отпечатки

    @Test("Отпечатки: +главы, дописанная последняя, опечатка в середине — продолжение; иное разбиение — не понять")
    func fingerprints() {
        let three = (1...3).map { Self.chapter($0) }
        let five = (1...5).map { Self.chapter($0) }
        #expect(BookFingerprint.compare(old: Self.fingerprint(three), new: Self.fingerprint(five)) == .continuation(addedChapters: 2))
        #expect(BookFingerprint.compare(old: Self.fingerprint(five), new: Self.fingerprint(three)) == .older(missingChapters: 2))
        #expect(BookFingerprint.compare(old: Self.fingerprint(three), new: Self.fingerprint(three)) == .same)

        // Последнюю главу дописали.
        var longer = three
        longer[2] = Self.chapter(3) + " " + (1...40).map { "дописано\($0)" }.joined(separator: " ")
        #expect(BookFingerprint.compare(old: Self.fingerprint(three), new: Self.fingerprint(longer)) == .continuation(addedChapters: 0))

        // Опечатка в конце второй главы и две новые главы.
        var typo = five
        typo[1] = typo[1].replacingOccurrences(of: "слово2м90", with: "слово2м90а")
        #expect(BookFingerprint.compare(old: Self.fingerprint(three), new: Self.fingerprint(typo)) == .continuation(addedChapters: 2))

        // Главы склеены иначе — по отпечаткам не понять, это просто та же книга.
        let glued = [three[0] + " " + three[1], three[2], Self.chapter(4)]
        #expect(BookFingerprint.compare(old: Self.fingerprint(three), new: Self.fingerprint(glued)) == nil)
        // Другая книга — тоже nil.
        #expect(BookFingerprint.compare(old: Self.fingerprint(three), new: Self.fingerprint((1...4).map { Self.chapter($0, salt: "x") })) == nil)
    }

    @Test("Группа: полная версия первой и рекомендована; копии одного файла; та же книга в другом формате")
    func classify() {
        let short = Self.book("Фанфик", hash: "a")
        let full = Self.book("Фанфик", format: .epub, hash: "b")
        let prints = [
            "a": Self.fingerprint((1...3).map { Self.chapter($0) }),
            "b": Self.fingerprint((1...5).map { Self.chapter($0) }),
        ]
        let group = DuplicateFinder.classify([short, full], prints: prints)
        #expect(group.kind == .newerVersion)
        #expect(group.entries.first?.id == full.id)
        #expect(group.entries.first?.note == .fullest(addedChapters: 2))
        #expect(group.entries.last?.note == .earlier(missingChapters: 2))
        #expect(group.entries.last?.chapters == 3)
        #expect(group.suggested == full.id)
        #expect(group.versions == [full.id: short.id])

        let copies = DuplicateFinder.classify([Self.book("X", hash: "h"), Self.book("X", hash: "h")], prints: [:])
        #expect(copies.kind == .exact)
        #expect(copies.entries.allSatisfy { $0.note == .copy })

        let formats = DuplicateFinder.classify([Self.book("Y", format: .epub), Self.book("Y")], prints: [:])
        #expect(formats.kind == .sameBook)
        #expect(formats.entries.allSatisfy { $0.note == .otherFile })
        #expect(formats.entries.first { $0.id == formats.suggested }?.record.format == .epub)
    }

    // MARK: - На полке

    @Test("Поиск по полке: в фоне с прогрессом, отпечатки в кэше; «Не дубликат» запоминается")
    func scanShelf() async throws {
        let shelf = try VersionsTests.Shelf()
        defer { try? FileManager.default.removeItem(at: shelf.root) }
        let short = try await shelf.add((1...2).map { Self.chapter($0) }, name: "v1.fb2", announce: false)
        let full = try await shelf.add((1...4).map { Self.chapter($0) }, name: "v2.fb2", announce: false)
        _ = try await shelf.add([Self.chapter(1, salt: "q")], name: "other.fb2", title: "Совсем другая книга", announce: false)
        let cacheURL = shelf.root.appendingPathComponent("prints.json")
        let finder = DuplicateFinder(store: shelf.store, cache: BookFingerprintCache(url: cacheURL))

        let steps = Steps()
        let groups = await finder.scan { steps.add($0) }
        #expect(groups.count == 1)
        let group = try #require(groups.first)
        #expect(group.kind == .newerVersion)
        #expect(group.suggested == full.id)
        #expect(group.entries.first { $0.id == short.id }?.chapters == 2)
        #expect(group.freedBytes(keeping: full.id) > 0)
        #expect(steps.last == 1)
        #expect(FileManager.default.fileExists(atPath: cacheURL.path))
        // Второй поиск — отпечатки уже есть: книги не открываются, ответ тот же.
        let again = await DuplicateFinder(store: shelf.store, cache: BookFingerprintCache(url: cacheURL)).scan()
        #expect(again.first?.kind == .newerVersion)

        try await shelf.store.dismissDuplicates(group.ids)
        #expect(await finder.scan().isEmpty)
    }

    @Test("Оставить полную: прежняя обновляется её файлом, заметки, место, статистика, словарик и рукописные — на месте")
    func keepFull() async throws {
        let shelf = try VersionsTests.Shelf()
        defer { try? FileManager.default.removeItem(at: shelf.root) }
        let store = shelf.store
        let short = try await shelf.add((1...2).map { Self.chapter($0) }, name: "v1.fb2", announce: false)
        let full = try await shelf.add((1...4).map { Self.chapter($0) }, name: "v2.fb2", announce: false)

        // В ранней версии: цитата, рукописная заметка, слово, закладка, место, час чтения, тег книги.
        let text = try await shelf.text(short, 1)
        let start = (text as NSString).range(of: "слово2м10").location
        try #require(start != NSNotFound)
        let ink = InkNote(spineIndex: 1, startOffset: start, endOffset: start + 9, text: "слово2м10",
                          placement: InkPlacement(side: .text, x: 0, dy: 0, lineHeight: 20, width: 10, height: 10), drawing: Data([1]))
        let word = VocabularyWord(term: "слово2м10", context: "слово2м10 слово2м11", spineIndex: 1, characterOffset: start)
        try await store.save(BookAnnotations(
            bookmarks: [Bookmark(spineIndex: 1, characterOffset: start, preview: "закладка")],
            highlights: [Highlight(spineIndex: 1, startOffset: start, endOffset: start + 9, text: "слово2м10", tags: ["любимое"])],
            words: [word], inks: [ink]
        ), for: short.id)
        await store.updateProgress(bookID: short.id, locator: ReadingLocator(spineIndex: 1, characterOffset: start, progression: 0.7))
        await store.record(ReadingSession(bookID: short.id, startedAt: Date(timeIntervalSince1970: 100), activeSeconds: 3600, pagesForward: 5))
        var tagged = try #require(await store.book(id: short.id))
        tagged.tags = ["фанфики"]
        try await store.update(tagged)
        let shelfCollection = try await store.createCollection(named: "Читаю", with: [short.id])

        let groups = await DuplicateFinder(store: store, cache: BookFingerprintCache(url: shelf.root.appendingPathComponent("p.json"))).scan()
        let group = try #require(groups.first)
        let resolver = DuplicateResolver(store: store)
        let preview = await resolver.preview(keep: full.id, in: group)
        #expect(preview.removed == 1)
        #expect(preview.lostHighlights == 0)
        #expect(!preview.placeApproximate)
        #expect(preview.freedBytes > 0)

        let report = await resolver.resolve(keep: full.id, in: group)
        #expect(report.failures.isEmpty)
        #expect(report.lostHighlights == 0)
        let books = await store.books()
        #expect(books.count == 1)
        let kept = try #require(books.first)
        #expect(kept.id == short.id, "id прежней — вместе с ним статистика и связи")
        #expect(kept.contentHash == full.contentHash, "файл — полной версии")
        #expect(kept.tags == ["фанфики"])
        let notes = await store.annotations(for: kept.id)
        let quote = try #require(notes.highlights.first)
        #expect(quote.tags == ["любимое"])
        let keptText = try await shelf.text(kept, quote.spineIndex)
        #expect((keptText as NSString).substring(with: NSRange(location: quote.startOffset, length: 9)) == "слово2м10")
        #expect(notes.inks.count == 1)
        #expect(notes.words.count == 1)
        #expect(notes.bookmarks.count == 1)
        #expect(kept.locator?.spineIndex == 1)
        #expect(kept.locator?.characterOffset == start)
        #expect(await store.readingSessions().allSatisfy { $0.bookID == kept.id })
        #expect(await store.collections().first { $0.id == shelfCollection.id }?.bookIDs == [kept.id])
        // Файл ранней версии синхронизация из общей папки не вернёт.
        #expect(await store.removedBookHashes()[short.contentHash] != nil)
        #expect(await store.removedBookHashes()[full.contentHash] == nil)
    }

    @Test("Та же книга в другом файле: заметки по тексту, место — если читали дальше; другой текст — предупреждение")
    func mergeOtherFile() async throws {
        let shelf = try VersionsTests.Shelf()
        defer { try? FileManager.default.removeItem(at: shelf.root) }
        let store = shelf.store
        // Та же книга, но первая глава в другом файле переписана, а вторая — та же.
        let keep = try await shelf.add([Self.chapter(7, salt: "н"), Self.chapter(2), Self.chapter(3)], name: "keep.fb2", announce: false)
        let remove = try await shelf.add([Self.chapter(1), Self.chapter(2), Self.chapter(3)], name: "remove.fb2", announce: false)
        let text = try await shelf.text(remove, 0)
        let start = (text as NSString).range(of: "слово1м50").location
        let second = (try await shelf.text(remove, 1) as NSString).range(of: "слово2м5 ").location
        try await store.save(BookAnnotations(highlights: [
            Highlight(spineIndex: 0, startOffset: start, endOffset: start + 9, text: "слово1м50"),
            Highlight(spineIndex: 1, startOffset: second, endOffset: second + 8, text: "слово2м5"),
        ]), for: remove.id)
        await store.updateProgress(bookID: remove.id, locator: ReadingLocator(spineIndex: 0, characterOffset: start, progression: 0.2))
        await store.record(ReadingSession(bookID: remove.id, startedAt: Date(timeIntervalSince1970: 5), activeSeconds: 60, pagesForward: 1))

        let dry = try await BookMerger(store: store).merge(keep: keep.id, remove: remove.id, dryRun: true)
        #expect(dry.placeMoved)
        #expect(!dry.placeExact, "фразы с места чтения в оставленной нет — предупредить")
        #expect(dry.lostHighlights == 1)
        #expect(await store.book(id: remove.id) != nil, "пробный проход ничего не удаляет")

        let result = try await BookMerger(store: store).merge(keep: keep.id, remove: remove.id)
        #expect(result.movedHighlights == 2)
        #expect(result.lostHighlights == 1)
        #expect(await store.book(id: remove.id) == nil)
        let notes = await store.annotations(for: keep.id)
        #expect(notes.highlights.count == 2, "ненайденная цитата не теряется — стоит по доле книги")
        let found = try #require(notes.highlights.first { $0.text == "слово2м5" })
        let keptText = try await shelf.text(keep, found.spineIndex)
        #expect((keptText as NSString).substring(with: NSRange(location: found.startOffset, length: 8)) == "слово2м5")
        #expect(await store.book(id: keep.id)?.locator?.spineIndex == 0)
        #expect(await store.readingSessions().map(\.bookID) == [keep.id])
    }

    @Test("Синхронизация файлов: убранный дубликат не возвращается из общей папки, метка доходит до других устройств")
    func removedStaysRemoved() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("dupsync-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let phone = LibraryStore(root: root.appendingPathComponent("phone"))
        let mac = LibraryStore(root: root.appendingPathComponent("mac"))
        let file = root.appendingPathComponent("a.fb2")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try VersionsTests.fb2([Self.chapter(1)]).write(to: file)
        guard case .imported(let book) = try await phone.importBook(from: file, announce: false) else {
            Issue.record("не импортировалась")
            return
        }
        let drive = FolderSyncTransport(root: root.appendingPathComponent("drive"))
        let phoneEngine = SyncEngine(store: phone, transport: drive, device: SyncDevice(id: "phone", name: "iPhone"), syncFiles: true)
        let macEngine = SyncEngine(store: mac, transport: drive, device: SyncDevice(id: "mac", name: "Mac"), syncFiles: true)
        _ = await phoneEngine.syncAll()

        await phone.delete(book)
        try await phone.markRemoved(hashes: [book.contentHash])
        _ = await phoneEngine.syncAll()
        #expect(await phone.books().isEmpty, "файл в общей папке остался, но на полку не вернулся")
        _ = await macEngine.syncAll()
        #expect(await mac.books().isEmpty, "метка пришла и на Mac")
        #expect(await mac.removedBookHashes()[book.contentHash] != nil)

        // Сами добавили тот же файл снова — метка снимается.
        _ = try await phone.importBook(from: file)
        #expect(await phone.removedBookHashes()[book.contentHash] == nil)
    }
}

/// Шаги прогресса из фона.
private final class Steps: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Double] = []

    func add(_ value: Double) {
        lock.lock()
        values.append(value)
        lock.unlock()
    }

    var last: Double? {
        lock.lock()
        defer { lock.unlock() }
        return values.last
    }
}
