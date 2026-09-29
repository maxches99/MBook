import Foundation
import MBookDomain
import MBookTypeset
import Testing
@testable import MBookLibrary
@testable import MBookReader

@Suite("Книга с заметками: файл, слои, привязка к тексту", .serialized)
struct SharedNotesTests {
    typealias Shelf = VersionsTests.Shelf

    /// Отправитель: книга из трёх глав, цитата с заметкой, закладка и рукописная заметка.
    struct Sender {
        let shelf: Shelf
        let book: BookRecord
        let quote: String
        let tail: String

        init(chapters: [String] = VersionsTests.chapters(1...3), title: String = "Фанфик в процессе") async throws {
            shelf = try Shelf()
            book = try await shelf.add(chapters, name: "sender.fb2", title: title)
            let text = try await shelf.text(book, 1) as NSString
            quote = text.substring(with: NSRange(location: 30, length: 40))
            tail = text.substring(with: NSRange(location: 200, length: 30))
            try await shelf.store.save(BookAnnotations(
                bookmarks: [Bookmark(spineIndex: 2, characterOffset: 10, preview: "Глава 3. начало")],
                highlights: [Highlight(spineIndex: 1, startOffset: 30, endOffset: 70, text: quote, color: .green, note: "вот это")],
                inks: [InkNote(spineIndex: 1, startOffset: 200, endOffset: 230, text: tail,
                               placement: InkPlacement(side: .right, x: 0.1, dy: 0, lineHeight: 20, width: 100, height: 60),
                               drawing: Data("рисунок".utf8))]
            ), for: book.id)
        }

        func export(name: String? = "Анна", includeBook: Bool = true) async throws -> URL {
            try await SharedNotesExporter(store: shelf.store).write(bookID: book.id, includeBook: includeBook, senderName: name, senderID: nil)
        }
    }

    // MARK: - Файл

    @Test("Файл .mbookshare: манифест, заметки и книга читаются обратно; не-файл и новый формат — ошибки")
    func packageRoundTrip() throws {
        // Даты в файле — с точностью до секунды (ISO 8601), как везде в хранилище.
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let manifest = SharePackage.Manifest(senderName: "Анна", createdAt: date, title: "Дюна", authors: ["Ф. Герберт"], contentHash: "abc",
                                             bookFileName: "Дюна.epub", hasBook: true, chapterSizes: [10, 20])
        let note = Highlight(spineIndex: 1, startOffset: 3, endOffset: 9, text: "цитата", color: .blue, note: "заметка", createdAt: date)
        let notes = SharePackage.Notes(highlights: [note], contexts: [note.id: SharePackage.Context(before: "до ", after: " после")])
        let data = try SharePackage(manifest: manifest, notes: notes, book: Data("книга".utf8)).data()
        let read = try SharePackage(data: data)
        #expect(read.manifest == manifest)
        #expect(read.notes.highlights == [note])
        #expect(read.notes.contexts[note.id]?.after == " после")
        #expect(read.book == Data("книга".utf8))

        let bare = try SharePackage(data: SharePackage(manifest: manifest, notes: notes, book: nil).data())
        #expect(bare.book == nil)

        #expect(throws: SharePackage.PackageError.self) { try SharePackage(data: Data("не архив".utf8)) }
        var newer = manifest
        newer.format = SharePackage.formatVersion + 1
        #expect(throws: SharePackage.PackageError.self) {
            try SharePackage(data: SharePackage(manifest: newer, notes: notes, book: nil).data())
        }
        #expect(SharePackage.isPackage(URL(fileURLWithPath: "/tmp/Дюна.MBookShare")))
        #expect(!SharePackage.isPackage(URL(fileURLWithPath: "/tmp/Дюна.epub")))
        #expect(SharePackage.fileName(for: "Война/и мир: том 1") == "Война и мир том 1.mbookshare")
    }

    @Test("Экспорт: уходят только свои заметки, чужие слои — нет; без имени имя не пишется")
    func exportOwnOnly() async throws {
        let sender = try await Sender()
        try await sender.shelf.store.addLayer(
            NotesLayer(author: "Борис", highlights: [Highlight(spineIndex: 0, startOffset: 0, endOffset: 5, text: "чужая")]),
            to: sender.book.id)
        let url = try await sender.export(name: nil)
        let package = try SharePackage(contentsOf: url)
        #expect(package.notes.highlights.count == 1)
        #expect(package.notes.highlights.first?.text == sender.quote)
        #expect(package.notes.bookmarks.count == 1)
        #expect(package.notes.inks.count == 1)
        #expect(package.manifest.senderName == nil)
        #expect(package.manifest.contentHash == sender.book.contentHash)
        #expect(package.manifest.chapterSizes.count == 3)
        #expect(package.book != nil)
        // Окружение якоря: то, что стоит до цитаты в тексте.
        let first = try #require(package.notes.highlights.first)
        let context = try #require(package.notes.contexts[first.id])
        let chapter = try await sender.shelf.text(sender.book, 1) as NSString
        #expect(context.before == chapter.substring(with: NSRange(location: 0, length: 30)))
        #expect(context.after == chapter.substring(with: NSRange(location: 70, length: SharedNotesExporter.contextLength)))

        let notesOnly = try SharePackage(contentsOf: try await sender.export(includeBook: false))
        #expect(notesOnly.book == nil)
        #expect(notesOnly.manifest.hasBook == false)
    }

    // MARK: - Импорт: книги на полке нет

    @Test("Книги нет на полке: добавляется книга и слой «от Анны», ваши заметки не тронуты")
    func importNewBook() async throws {
        let sender = try await Sender()
        let file = try await sender.export()
        let receiver = try Shelf()
        defer { for root in [sender.shelf.root, receiver.root] { try? FileManager.default.removeItem(at: root) } }

        let importer = SharedNotesImporter(store: receiver.store)
        let offer = try await importer.inspect(file)
        #expect(offer.existing == nil)
        #expect(offer.senderName == "Анна")
        #expect(offer.highlights == 1 && offer.bookmarks == 1 && offer.inks == 1)
        #expect(offer.choices == [.bookWithNotes, .bookOnly])

        let result = try await importer.apply(offer, choice: .bookWithNotes)
        #expect(result.addedBook)
        #expect(result.added == 3)
        #expect(result.lost == 0)
        let books = await receiver.store.books()
        #expect(books.count == 1)
        #expect(books[0].contentHash == sender.book.contentHash)

        let own = await receiver.store.annotations(for: books[0].id)
        #expect(own.isEmpty, "чужое не смешивается с вашим")
        let layers = await receiver.store.layers(for: books[0].id)
        #expect(layers.count == 1)
        #expect(layers[0].author == "Анна")
        #expect(layers[0].title.contains("Анна"))
        // Тот же файл — места как есть.
        #expect(layers[0].highlights.first?.text == sender.quote)
        #expect(layers[0].highlights.first?.startOffset == 30)
        #expect(layers[0].highlights.first?.note == "вот это")
        #expect(layers[0].bookmarks.first?.characterOffset == 10)
        #expect(layers[0].inks.first?.drawing == Data("рисунок".utf8))
        #expect(!FileManager.default.fileExists(atPath: offer.fileURL.path), "временная копия убрана")
    }

    @Test("Только книга: без слоя; без имени слой называется «Чужие заметки»")
    func bookOnlyAndAnonymous() async throws {
        let sender = try await Sender()
        let receiver = try Shelf()
        defer { for root in [sender.shelf.root, receiver.root] { try? FileManager.default.removeItem(at: root) } }
        let importer = SharedNotesImporter(store: receiver.store)

        let offer = try await importer.inspect(try await sender.export(name: nil))
        let only = try await importer.apply(offer, choice: .bookOnly)
        #expect(only.addedBook && only.layerID == nil)
        #expect(await receiver.store.layers(for: only.book.id).isEmpty)

        // Тот же файл ещё раз — теперь книга уже есть, слой ложится без имени.
        let again = try await importer.inspect(try await sender.export(name: nil))
        #expect(again.existing?.id == only.book.id)
        _ = try await importer.apply(again, choice: .notesOnExisting)
        let layer = try #require(await receiver.store.layers(for: only.book.id).first)
        #expect(layer.author == nil)
        #expect(!layer.title.contains("Анна"))
    }

    // MARK: - Импорт: книга уже есть

    @Test("Тот же файл уже на полке: копия не плодится, предлагаются только заметки")
    func sameFileOnShelf() async throws {
        let sender = try await Sender()
        let receiver = try Shelf()
        defer { for root in [sender.shelf.root, receiver.root] { try? FileManager.default.removeItem(at: root) } }
        let mine = try await receiver.add(VersionsTests.chapters(1...3), name: "mine.fb2")
        try await receiver.store.save(BookAnnotations(highlights: [Highlight(spineIndex: 0, startOffset: 0, endOffset: 10, text: "своя")]), for: mine.id)

        let importer = SharedNotesImporter(store: receiver.store)
        let offer = try await importer.inspect(try await sender.export())
        #expect(offer.existing?.id == mine.id)
        #expect(offer.isSameFile)
        #expect(offer.choices == [.notesOnExisting], "копия того же файла не предлагается")

        let result = try await importer.apply(offer, choice: .notesOnExisting)
        #expect(!result.addedBook)
        #expect(await receiver.store.books().count == 1)
        #expect(await receiver.store.annotations(for: mine.id).highlights.count == 1, "своя цитата на месте, одна")
        #expect(await receiver.store.layers(for: mine.id).first?.highlights.count == 1)
    }

    @Test("Другая версия книги (прологом сдвинуты главы): заметки находят место по тексту, копии нет")
    func otherVersionOnShelf() async throws {
        let sender = try await Sender()
        let receiver = try Shelf()
        defer { for root in [sender.shelf.root, receiver.root] { try? FileManager.default.removeItem(at: root) } }
        let mine = try await receiver.add([VersionsTests.chapter(0)] + VersionsTests.chapters(1...3), name: "v2.fb2")

        let importer = SharedNotesImporter(store: receiver.store)
        let offer = try await importer.inspect(try await sender.export())
        #expect(offer.existing?.id == mine.id)
        #expect(offer.relation != nil && offer.relation != .same)
        #expect(offer.choices == [.notesOnExisting, .bookWithNotes], "по умолчанию — только заметки")

        let result = try await importer.apply(offer, choice: .notesOnExisting)
        #expect(!result.addedBook)
        #expect(result.lost == 0)
        #expect(await receiver.store.books().count == 1)
        let layer = try #require(await receiver.store.layers(for: mine.id).first)
        let highlight = try #require(layer.highlights.first)
        #expect(highlight.spineIndex == 2, "глава сдвинулась на одну")
        let text = try await receiver.text(mine, 2) as NSString
        #expect(text.substring(with: NSRange(location: highlight.startOffset, length: 40)) == sender.quote)
        let ink = try #require(layer.inks.first)
        #expect(ink.spineIndex == 2)
        #expect(text.substring(with: NSRange(location: ink.startOffset, length: 30)) == sender.tail)
        // Закладка: по «превью» не нашлась, но не пропала — встала по доле книги.
        #expect(layer.bookmarks.count == 1)
    }

    @Test("Отдельной копией: «и как отдельную книгу» кладёт вторую книгу со слоем, версия не спрашивается")
    func bookWithNotesBesideExisting() async throws {
        let sender = try await Sender()
        let receiver = try Shelf()
        defer { for root in [sender.shelf.root, receiver.root] { try? FileManager.default.removeItem(at: root) } }
        let mine = try await receiver.add([VersionsTests.chapter(0)] + VersionsTests.chapters(1...3), name: "v2.fb2")
        let importer = SharedNotesImporter(store: receiver.store)
        let offer = try await importer.inspect(try await sender.export())
        let result = try await importer.apply(offer, choice: .bookWithNotes)
        #expect(result.addedBook)
        #expect(result.book.id != mine.id)
        #expect(await receiver.store.books().count == 2)
        #expect(await receiver.store.layers(for: result.book.id).count == 1)
        #expect(await receiver.store.layers(for: mine.id).isEmpty)
    }

    @Test("Файл только с заметками: книга есть — слой ложится; книги нет — предложить нечего")
    func notesOnlyFile() async throws {
        let sender = try await Sender()
        let empty = try Shelf()
        let receiver = try Shelf()
        defer { for root in [sender.shelf.root, receiver.root, empty.root] { try? FileManager.default.removeItem(at: root) } }
        let file = try await sender.export(includeBook: false)

        let lonely = try await SharedNotesImporter(store: empty.store).inspect(file, staged: false)
        #expect(lonely.existing == nil)
        #expect(lonely.choices.isEmpty)
        SharedNotesImporter(store: empty.store).discard(lonely)

        let mine = try await receiver.add(VersionsTests.chapters(1...3), name: "mine.fb2")
        let importer = SharedNotesImporter(store: receiver.store)
        let offer = try await importer.inspect(file)
        #expect(offer.existing?.id == mine.id)
        #expect(offer.choices == [.notesOnExisting])
        _ = try await importer.apply(offer, choice: .notesOnExisting)
        #expect(await receiver.store.layers(for: mine.id).count == 1)
    }

    // MARK: - Привязка к тексту

    @Test("Одинаковая фраза дважды в главе: место выбирается по окружению, а не по первому совпадению")
    func contextPicksTheRightOccurrence() async throws {
        let phrase = "долгая дорога домой"
        let chapter = "Утро было тихим, и долгая дорога домой начиналась у реки. Днём поднялся ветер, но долгая дорога домой закончилась только у старого моста, где ждал свет лампы."
        let others = VersionsTests.chapters(2...3)
        let sender = try await Sender(chapters: [chapter] + others)
        let text = try await sender.shelf.text(sender.book, 0) as NSString
        let second = text.range(of: phrase, options: [], range: NSRange(location: 60, length: text.length - 60))
        #expect(second.location != NSNotFound)
        try await sender.shelf.store.save(BookAnnotations(
            highlights: [Highlight(spineIndex: 0, startOffset: second.location, endOffset: NSMaxRange(second), text: phrase)]), for: sender.book.id)

        let receiver = try Shelf()
        defer { for root in [sender.shelf.root, receiver.root] { try? FileManager.default.removeItem(at: root) } }
        // У получателя перед главой вставлено вступление: смещения другие.
        let mine = try await receiver.add(["Вступление. Пролог перед началом истории, несколько слов."]
                                          + [chapter] + others, name: "v2.fb2", title: "Фанфик в процессе")
        let importer = SharedNotesImporter(store: receiver.store)
        let offer = try await importer.inspect(try await sender.export())
        #expect(offer.existing?.id == mine.id)
        _ = try await importer.apply(offer, choice: .notesOnExisting)
        let placed = try #require(await receiver.store.layers(for: mine.id).first?.highlights.first)
        let mineText = try await receiver.text(mine, 1) as NSString
        let expected = mineText.range(of: phrase, options: [], range: NSRange(location: 60, length: mineText.length - 60))
        #expect(placed.spineIndex == 1)
        #expect(placed.startOffset == expected.location, "вторая фраза, а не первая")
    }

    @Test("Цитаты, которой нет в тексте, не находит место — считается потерянной, слой всё равно кладётся")
    func lostQuote() async throws {
        let sender = try await Sender()
        let receiver = try Shelf()
        defer { for root in [sender.shelf.root, receiver.root] { try? FileManager.default.removeItem(at: root) } }
        try await sender.shelf.store.save(BookAnnotations(
            bookmarks: [Bookmark(spineIndex: 1, characterOffset: 5, preview: "Закладка")],
            highlights: [Highlight(spineIndex: 1, startOffset: 30, endOffset: 60, text: "этих слов в книге получателя нет нигде")]
        ), for: sender.book.id)
        let mine = try await receiver.add([VersionsTests.chapter(0)] + VersionsTests.chapters(1...3), name: "v2.fb2")
        let importer = SharedNotesImporter(store: receiver.store)
        let offer = try await importer.inspect(try await sender.export())
        let result = try await importer.apply(offer, choice: .notesOnExisting)
        #expect(result.lost == 1)
        #expect(result.added == 1, "закладка встала по доле книги")
        #expect(await receiver.store.layers(for: mine.id).first?.highlights.isEmpty == true)
    }

    // MARK: - Слои

    @Test("Слой: скрыть, показать, перенести в свои (с новыми id, без дублей), удалить")
    func layerOperations() async throws {
        let sender = try await Sender()
        let receiver = try Shelf()
        defer { for root in [sender.shelf.root, receiver.root] { try? FileManager.default.removeItem(at: root) } }
        let mine = try await receiver.add(VersionsTests.chapters(1...3), name: "mine.fb2")
        let store = receiver.store
        let importer = SharedNotesImporter(store: store)
        _ = try await importer.apply(try await importer.inspect(try await sender.export()), choice: .notesOnExisting)
        let layer = try #require(await store.layers(for: mine.id).first)
        #expect(!layer.isHidden)

        try await store.setLayer(layer.id, hidden: true, for: mine.id)
        #expect(await store.layers(for: mine.id).first?.isHidden == true)
        try await store.setLayer(layer.id, hidden: false, for: mine.id)
        #expect(await store.layers(for: mine.id).first?.isHidden == false)

        // В свои: новые id, чтобы своё и чужое не путались; вторая попытка ничего не добавляет.
        #expect(try await store.adoptLayer(layer.id, for: mine.id) == 3)
        let own = await store.annotations(for: mine.id)
        #expect(own.highlights.count == 1 && own.bookmarks.count == 1 && own.inks.count == 1)
        #expect(own.highlights[0].id != layer.highlights[0].id)
        #expect(own.highlights[0].text == layer.highlights[0].text)
        #expect(try await store.adoptLayer(layer.id, for: mine.id) == 0, "всё это уже у вас")
        #expect(await store.annotations(for: mine.id).highlights.count == 1)
        #expect(await store.layers(for: mine.id).count == 1, "слой остаётся, пока его не удалят")

        try await store.removeLayer(layer.id, for: mine.id)
        #expect(await store.layers(for: mine.id).isEmpty)
        #expect(await store.annotations(for: mine.id).highlights.count == 1, "свои заметки удаление слоя не трогает")
    }

    @Test("Тот же файл дважды слой не удваивает; новая присылка того же человека заменяет прежний слой и хранит «скрыто»")
    func layersReplaceNotPile() async throws {
        let receiver = try Shelf()
        defer { try? FileManager.default.removeItem(at: receiver.root) }
        let mine = try await receiver.add(VersionsTests.chapters(1...3), name: "mine.fb2")
        let store = receiver.store
        let person = UUID()
        let first = NotesLayer(senderID: person, author: "Анна", highlights: [Highlight(spineIndex: 0, startOffset: 0, endOffset: 4, text: "раз")])
        try await store.addLayer(first, to: mine.id)
        try await store.addLayer(first, to: mine.id)
        #expect(await store.layers(for: mine.id).count == 1)

        try await store.setLayer(first.id, hidden: true, for: mine.id)
        let second = NotesLayer(senderID: person, author: "Анна", highlights: first.highlights + [Highlight(spineIndex: 0, startOffset: 5, endOffset: 9, text: "два")])
        try await store.addLayer(second, to: mine.id)
        let layers = await store.layers(for: mine.id)
        #expect(layers.count == 1)
        #expect(layers[0].id == second.id && layers[0].highlights.count == 2)
        #expect(layers[0].isHidden, "решение читателя пережило обновление")

        try await store.addLayer(NotesLayer(senderID: UUID(), author: "Борис"), to: mine.id)
        #expect(await store.layers(for: mine.id).count == 2, "другой человек — другой слой")
    }

    @Test("Обновление версии книги переносит и слои чужих заметок (ADR-048)")
    func versionUpdateMovesLayers() async throws {
        let receiver = try Shelf()
        defer { try? FileManager.default.removeItem(at: receiver.root) }
        let old = try await receiver.add(VersionsTests.chapters(1...3), name: "v1.fb2")
        let text = try await receiver.text(old, 1) as NSString
        let quote = text.substring(with: NSRange(location: 30, length: 40))
        try await receiver.store.addLayer(
            NotesLayer(author: "Анна", highlights: [Highlight(spineIndex: 1, startOffset: 30, endOffset: 70, text: quote)]), to: old.id)

        let new = try await receiver.add([VersionsTests.chapter(0)] + VersionsTests.chapters(1...3), name: "v2.fb2")
        try await BookVersionUpdater(store: receiver.store).update(old.id, with: new.id)
        let moved = try #require(await receiver.store.layers(for: old.id).first?.highlights.first)
        #expect(moved.spineIndex == 2)
        let updated = try #require(await receiver.store.book(id: old.id))
        let chapter = try await receiver.text(updated, 2) as NSString
        #expect(chapter.substring(with: NSRange(location: moved.startOffset, length: 40)) == quote)
        #expect(await receiver.store.annotations(for: old.id).isEmpty)
    }

    @Test("Имя отправителя — из настроек и необязательное; идентификатор постоянный")
    func senderProfile() throws {
        let defaults = try #require(UserDefaults(suiteName: "mbook-share-\(UUID().uuidString)"))
        #expect(SharingProfile.senderName(defaults: defaults) == nil)
        SharingProfile.setSenderName("  Анна  ", defaults: defaults)
        #expect(SharingProfile.senderName(defaults: defaults) == "Анна")
        SharingProfile.setSenderName("   ", defaults: defaults)
        #expect(SharingProfile.senderName(defaults: defaults) == nil)
        let id = SharingProfile.senderID(defaults: defaults)
        #expect(SharingProfile.senderID(defaults: defaults) == id)
        #expect(NotesLayer(author: "  ").author == nil)
    }
}
