import Foundation
import MBookDomain
import MBookTypeset
import Testing
@testable import MBookLibrary
@testable import MBookReader
@testable import MBookSharedUI

@Suite("Версии книги при импорте", .serialized)
struct VersionsTests {
    /// Глава «настоящего» текста: слова по кругу из словаря с шагом от номера,
    /// у разных глав и разных книг — разные последовательности.
    static func chapter(_ number: Int, book: Int = 0, words count: Int = 120) -> String {
        let vocabulary = ["дорога", "вечер", "письмо", "окно", "сад", "река", "мост", "город", "свет", "тень",
                          "голос", "дверь", "ветер", "снег", "поле", "лес", "дом", "стол", "книга", "лампа",
                          "утро", "ночь", "звезда", "море", "берег", "камень", "трава", "птица", "огонь", "дождь"]
        var state = UInt64(number * 7919 + book * 104_729 + 17)
        var words: [String] = ["Глава", "\(number)."]
        for _ in 0..<count {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            words.append(vocabulary[Int((state >> 33) % UInt64(vocabulary.count))])
        }
        return words.joined(separator: " ") + "."
    }

    static func chapters(_ range: ClosedRange<Int>, book: Int = 0) -> [String] {
        range.map { chapter($0, book: book) }
    }

    // MARK: - Определение продолжения

    @Test("Прибавились главы — продолжение, +N")
    func addedChapters() {
        #expect(BookVersions.compare(old: Self.chapters(1...3), new: Self.chapters(1...5)) == .continuation(addedChapters: 2))
    }

    @Test("Дописана последняя глава — продолжение без новых глав")
    func extendedLastChapter() {
        var new = Self.chapters(1...3)
        new[2] += " " + Self.chapter(99, words: 60)
        #expect(BookVersions.compare(old: Self.chapters(1...3), new: new) == .continuation(addedChapters: 0))
    }

    @Test("Опечатки поправили и дописали главы — всё равно продолжение")
    func editsAndChapters() {
        var new = Self.chapters(1...4)
        new[0] = new[0].replacingOccurrences(of: "река", with: "речка")
        new[1] = new[1].replacingOccurrences(of: "мост", with: "мостик")
        #expect(BookVersions.compare(old: Self.chapters(1...3), new: new) == .continuation(addedChapters: 1))
    }

    @Test("Только правки текста — другая редакция, а не продолжение")
    func editsOnly() {
        var new = Self.chapters(1...3)
        var words = new[1].split(separator: " ").map(String.init)
        words[10] = "иней"
        words[60] = "иней"
        new[1] = words.joined(separator: " ")
        #expect(BookVersions.compare(old: Self.chapters(1...3), new: new) == .revised)
    }

    @Test("Другая книга с тем же названием — не версия")
    func otherBook() {
        #expect(BookVersions.compare(old: Self.chapters(1...3), new: Self.chapters(1...4, book: 1)) == nil)
    }

    @Test("Добавили более короткую версию, когда полная уже есть")
    func older() {
        #expect(BookVersions.compare(old: Self.chapters(1...5), new: Self.chapters(1...3)) == .older(missingChapters: 2))
    }

    @Test("Тот же текст в другом файле; пустые (комикс) — не сравниваются")
    func sameAndEmpty() {
        let text = Self.chapters(1...3)
        #expect(BookVersions.compare(old: text, new: text.map { $0.uppercased() + "  " }) == .same)
        #expect(BookVersions.compare(old: ["", ""], new: ["", "", ""]) == nil)
    }

    @Test("Главы разбиты иначе, но текст прежней весь в новой — продолжение")
    func differentSplit() {
        let old = Self.chapters(1...4)
        let new = [old[0] + " " + old[1], old[2] + " " + old[3], Self.chapter(5)]
        #expect(BookVersions.compare(old: old, new: new) == .continuation(addedChapters: 0))
    }

    @Test("Фанфик переписали: главы не префикс, но текст общий — другая версия")
    func rewritten() {
        let old = Self.chapters(1...4)
        let new = [Self.chapter(10), old[0], Self.chapter(11), old[2]]
        #expect(BookVersions.compare(old: old, new: new) == .revised)
    }

    @Test("Подписи: склонение глав")
    func summaries() {
        #expect(VersionRelation.continuation(addedChapters: 5).summary(russian: true) == "+5 глав")
        #expect(VersionRelation.continuation(addedChapters: 2).summary(russian: true) == "+2 главы")
        #expect(VersionRelation.continuation(addedChapters: 1).summary(russian: false) == "+1 chapter")
        #expect(VersionRelation.older(missingChapters: 1).summary(russian: true) == "на 1 главу меньше")
        #expect(VersionChoice.options(for: .continuation(addedChapters: 2)).first == .update)
        #expect(VersionChoice.options(for: .older(missingChapters: 2)).first == .keepExisting)
        #expect(VersionChoice.options(for: .revised).first == .keepBoth)
    }

    // MARK: - Полка

    static func fb2(_ chapters: [String], title: String = "Фанфик в процессе") -> Data {
        let sections = chapters.map { "<section><p>\($0)</p></section>" }.joined()
        return Data("""
        <?xml version="1.0" encoding="utf-8"?>
        <FictionBook xmlns="http://www.gribuser.ru/xml/fictionbook/2.0"><description><title-info>
        <book-title>\(title)</book-title><author><first-name>Анна</first-name><last-name>Автор</last-name></author><lang>ru</lang>
        </title-info></description><body>\(sections)</body></FictionBook>
        """.utf8)
    }

    struct Shelf {
        let root: URL
        let store: LibraryStore

        init() throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("ver-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            store = LibraryStore(root: root.appendingPathComponent("lib"))
        }

        /// `announce: false` — без уведомления об импорте: `BookVersionCenter` другого теста
        /// его не ждёт (центры слушают общий `NotificationCenter`).
        func add(_ chapters: [String], name: String, title: String = "Фанфик в процессе", announce: Bool = true) async throws -> BookRecord {
            let url = root.appendingPathComponent(name)
            try VersionsTests.fb2(chapters, title: title).write(to: url)
            guard case .imported(let record) = try await store.importBook(from: url, announce: announce) else { throw BookError.corrupted(name) }
            return record
        }

        func text(_ record: BookRecord, _ spine: Int) async throws -> String {
            await BookSearchService(document: try await store.open(record), settings: ReaderSettings()).chapterText(at: spine)
        }
    }

    @Test("Новая версия файлом: находится прежняя, обновление сохраняет всё, вторая книга уходит")
    func updateOnShelf() async throws {
        let shelf = try Shelf()
        defer { try? FileManager.default.removeItem(at: shelf.root) }
        let store = shelf.store
        let old = try await shelf.add(Self.chapters(1...3), name: "v1.fb2")
        // Другая книга с тем же названием — не мешает.
        _ = try await shelf.add(Self.chapters(1...2, book: 1), name: "other.fb2")

        // В старой: место, цитата, закладка, оценка, отзыв, коллекция, источник, статистика.
        let chapterText = try await shelf.text(old, 1) as NSString
        let quoteText = chapterText.substring(with: NSRange(location: 20, length: 30))
        try await store.save(BookAnnotations(
            bookmarks: [Bookmark(spineIndex: 2, characterOffset: 10, preview: "…")],
            highlights: [Highlight(spineIndex: 1, startOffset: 20, endOffset: 50, text: quoteText, color: .green, note: "заметка")]
        ), for: old.id)
        await store.updateProgress(bookID: old.id, locator: ReadingLocator(spineIndex: 1, characterOffset: 40, progression: 0.5))
        await store.setFinished(bookID: old.id, rating: 5, review: "Жду продолжения")
        let shelfCollection = try await store.createCollection(named: "Фанфики", with: [old.id])
        await store.setSource(bookID: old.id, url: URL(string: "https://fic.example/1"))
        await store.record(ReadingSession(bookID: old.id, startedAt: Date(), endedAt: Date().addingTimeInterval(600),
                                          activeSeconds: 600, pagesForward: 5, startProgression: 0.4, endProgression: 0.5))

        let new = try await shelf.add(Self.chapters(1...5), name: "v2.fb2")
        let offer = try #require(await BookVersions.offer(for: new.id, in: store))
        #expect(offer.existing.id == old.id)
        #expect(offer.relation == .continuation(addedChapters: 2))
        // «Дубликаты и версии» помечают ту же пару.
        let pairs = await BookVersions.relations(in: [old, new], store: store)
        #expect(pairs.count == 1)
        #expect(pairs[new.id]?.existing.id == old.id)

        try await BookVersionUpdater(store: store).update(old.id, with: new.id)
        #expect(await store.book(id: new.id) == nil, "добавленная копия ушла с полки")
        let updated = try #require(await store.book(id: old.id))
        #expect(updated.contentHash == new.contentHash)
        #expect(try await store.open(updated).spine.count == 5)
        #expect(updated.locator?.spineIndex == 1)
        #expect(updated.locator?.characterOffset == 40)
        #expect(updated.rating == 5)
        #expect(updated.review == "Жду продолжения")
        #expect(!updated.isFinished, "новые главы ждут")
        #expect(updated.sourceURL == URL(string: "https://fic.example/1"))
        #expect(await store.collections().first { $0.id == shelfCollection.id }?.bookIDs == [old.id])
        #expect(await store.readingSessions().contains { $0.bookID == old.id })
        let annotations = await store.annotations(for: old.id)
        #expect(annotations.highlights.first?.startOffset == 20)
        #expect(annotations.highlights.first?.note == "заметка")
        #expect(annotations.bookmarks.count == 1)
    }

    @Test("Переписанная версия: цитата и место ищутся по тексту, а не по смещению")
    func revisedRelocates() async throws {
        let shelf = try Shelf()
        defer { try? FileManager.default.removeItem(at: shelf.root) }
        let store = shelf.store
        let oldChapters = Self.chapters(1...3)
        let old = try await shelf.add(oldChapters, name: "v1.fb2")
        let text = try await shelf.text(old, 1) as NSString
        let quote = text.substring(with: NSRange(location: 30, length: 40))
        try await store.save(BookAnnotations(highlights: [Highlight(spineIndex: 1, startOffset: 30, endOffset: 70, text: quote)]), for: old.id)
        await store.updateProgress(bookID: old.id, locator: ReadingLocator(spineIndex: 1, characterOffset: 100, progression: 0.4))
        let place = text.substring(with: NSRange(location: 100, length: 40))

        // Вставили пролог в начало — главы сдвинулись на одну.
        let new = try await shelf.add([Self.chapter(0)] + oldChapters, name: "v2.fb2")
        let offer = try #require(await BookVersions.offer(for: new.id, in: store))
        #expect(offer.relation == .continuation(addedChapters: 1) || offer.relation == .revised)

        let result = try await BookVersionUpdater(store: store).update(old.id, with: new.id)
        #expect(result.movedHighlights == 1)
        #expect(result.lostHighlights == 0)
        #expect(result.placeKept)
        let updated = try #require(await store.book(id: old.id))
        let highlight = try #require(await store.annotations(for: old.id).highlights.first)
        #expect(highlight.spineIndex == 2)
        let moved = try await shelf.text(updated, 2) as NSString
        #expect(moved.substring(with: NSRange(location: highlight.startOffset, length: 40)) == quote)
        let locator = try #require(updated.locator)
        #expect(locator.spineIndex == 2)
        #expect(moved.substring(with: NSRange(location: locator.characterOffset, length: 40)) == place)
    }

    @MainActor
    @Test("Импорт любым путём → одно окно: решения по умолчанию применяются пачкой")
    func centerBatch() async throws {
        let shelf = try Shelf()
        defer { try? FileManager.default.removeItem(at: shelf.root) }
        let center = BookVersionCenter(store: shelf.store, settle: .milliseconds(100))
        let first = try await shelf.add(Self.chapters(1...2), name: "a1.fb2", title: "Первая")
        let second = try await shelf.add(Self.chapters(1...4, book: 2), name: "b1.fb2", title: "Вторая")
        // Уведомления об этих двух — не версии: ждём, пока разберутся.
        // Центр слушает общий `NotificationCenter` — ждём, пока разберёт всё, а не время.
        try await Task.sleep(for: .milliseconds(150))
        try await Self.wait { center.isIdle }
        #expect(center.offers.isEmpty)

        _ = try await shelf.add(Self.chapters(1...3), name: "a2.fb2", title: "Первая")
        _ = try await shelf.add(Self.chapters(1...2, book: 2), name: "b0.fb2", title: "Вторая")
        try await Self.wait { center.offers.count == 2 }
        #expect(Set(center.offers.map(\.existing.id)) == [first.id, second.id])

        await center.apply([:])
        #expect(center.offers.isEmpty)
        #expect(center.revision == 1)
        #expect(center.report != nil, "пачка — с отчётом")
        let books = await shelf.store.books()
        #expect(books.count == 2, "новая версия первой — обновление, короткая второй — убрана")
        #expect(try await shelf.store.open(try #require(books.first { $0.id == first.id })).spine.count == 3)
    }

    @MainActor
    static func wait(timeout: Duration = .seconds(10), until condition: @MainActor () -> Bool) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while !condition() {
            guard clock.now < deadline else { Issue.record("не дождались"); return }
            try await Task.sleep(for: .milliseconds(50))
        }
    }
}
