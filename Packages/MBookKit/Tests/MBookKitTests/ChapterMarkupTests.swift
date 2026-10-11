import Foundation
import MBookDomain
import MBookFormats
import MBookTypeset
import Testing
@testable import MBookLibrary
@testable import MBookSync

@Suite("Разметка глав и склейка файлов")
struct ChapterMarkupTests {
    /// Самиздат без «Глав»: заголовки — строки заглавными, сцены — звёздочки.
    static let text = """
    Предисловие автора, которое никто не читает, но оно есть.

    ДОРОГА НА СЕВЕР

    Утро началось с дождя. Он вышел из дома и долго смотрел на реку.

    Потом пошёл на станцию, где его уже ждали.

    * * *

    Поезд опоздал на час, и никто не удивился.

    ГОРОД У МОРЯ

    Город встретил его ветром. На набережной пахло рыбой и смолой.

    Здесь начиналась другая жизнь.

    ПОСЛЕДНИЙ ДЕНЬ

    Он проснулся рано и понял, что пора возвращаться.

    """

    static func root() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("chapters-\(UUID().uuidString)")
    }

    static func importText(_ store: LibraryStore, in root: URL, name: String = "роман.txt", text: String = text) async throws -> BookRecord {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent(name)
        try Data(text.utf8).write(to: file)
        guard case .imported(let record) = try await store.importBook(from: file) else { throw CocoaError(.fileReadUnknown) }
        return record
    }

    static func chapterTexts(_ document: any BookDocument) async -> [String] {
        let search = BookSearchService(document: document, settings: ReaderSettings())
        var texts: [String] = []
        for index in document.spine.indices { texts.append(await search.chapterText(at: index)) }
        return texts
    }

    /// Место в тексте главы по фразе.
    static func place(of phrase: String, in texts: [String]) -> (spine: Int, offset: Int)? {
        for (index, text) in texts.enumerated() {
            let range = (text as NSString).range(of: phrase)
            if range.location != NSNotFound { return (index, range.location) }
        }
        return nil
    }

    // MARK: - Подсказки

    @Test("Подсказки: «Глава», «Часть», римские, номер, звёздочки, заглавные, по центру")
    func suggestions() async throws {
        let source = """
        ГЛАВА ПЕРВАЯ

        Текст первой главы.

        Глава 2

        Ещё текст, довольно длинный, чтобы не быть заголовком.

        Часть II

        XIV

        12.

        * * *

        Пролог

                    Посвящается маме

        Глава семьи сказал, что ужин готов, и все пошли к столу, потому что голод не тётка, а дождь не перестанет.
        """
        let document = try TextDocument.open(data: Data(source.utf8), name: "x.txt")
        let units = await ChapterUnits.make(document)
        let found = Dictionary(uniqueKeysWithValues: ChapterDetector.suggestions(units).map { ($0.pattern, $0.units.map { units.units[$0].text }) })
        #expect(found[.chapter] == ["ГЛАВА ПЕРВАЯ", "Глава 2"], "длинная строка «Глава семьи…» — не заголовок")
        #expect(found[.part] == ["Часть II"])
        #expect(found[.roman] == ["XIV"])
        #expect(found[.number] == ["12."])
        #expect(found[.stars]?.count == 1)
        #expect(found[.frontBack] == ["Пролог"])
        #expect(found[.capitals]?.contains("ГЛАВА ПЕРВАЯ") == true)
        #expect(found[.capitals]?.contains("XIV") == true)
        #expect(found[.centered] == ["Посвящается маме"], "строка с большим отступом слева — по центру")

        let regex = try ChapterDetector.compile(#"^глава \d+$"#)
        #expect(ChapterDetector.matches(regex, in: units).map { units.units[$0].text } == ["Глава 2"])
        #expect(throws: (any Error).self) { try ChapterDetector.compile("((") }
    }

    @Test("Разметка читается терпимо: незнакомая подсказка пропускается")
    func tolerantDecoding() throws {
        let json = """
        {"patterns":["capitals","future-kind"],"keepFileChapters":false,"added":[{"unit":3,"text":"А"}],"removed":[],
         "revision":"\(UUID().uuidString)","updatedAt":"2026-10-11T10:00:00Z","somethingNew":1}
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let markup = try decoder.decode(ChapterMarkup.self, from: Data(json.utf8))
        #expect(markup.patterns == [.capitals])
        #expect(markup.added.first?.unit == 3)
        #expect(!markup.isOriginal)
        let back = try decoder.decode(ChapterMarkup.self, from: markup.data())
        #expect(back == markup)
        #expect(ChapterMarkup().isOriginal)
        #expect(ChapterMarkup().effectiveRevision == nil)
    }

    // MARK: - Нарезка

    @Test("Нарезка по заглавным: главы, оглавление, тот же текст")
    func layout() async throws {
        let base = try TextDocument.open(data: Data(Self.text.utf8), name: "роман.txt")
        #expect(base.spine.count == 1, "в файле глав нет")
        let markup = ChapterMarkup(patterns: [.capitals], keepFileChapters: false)
        let document = await ChapterMarkupDocument.open(base: base, markup: markup)
        #expect(document.spine.count == 4, "вступление и три главы")
        #expect(document.toc.map(\.title) == ["ДОРОГА НА СЕВЕР", "ГОРОД У МОРЯ", "ПОСЛЕДНИЙ ДЕНЬ"])
        #expect(document.toc.map(\.spineIndex) == [1, 2, 3])
        // Заголовок стал заголовком, текст книги не изменился.
        guard case let .block(_, _, children) = try await document.content(of: document.spine[1]),
              case .block(.heading, _, _) = children.first else {
            Issue.record("первая строка главы — не заголовок")
            return
        }
        let plain = { (doc: any BookDocument) async throws -> String in
            var result = ""
            for item in doc.spine { result += try await doc.content(of: item).plainText }
            return result
        }
        #expect(try await plain(document) == (try await plain(base)))

        // Звёздочки — начало главы с названием по следующему абзацу.
        let stars = await ChapterMarkupDocument.open(base: base, markup: ChapterMarkup(patterns: [.stars], keepFileChapters: false))
        #expect(stars.toc.map(\.title) == ["Поезд опоздал на час, и никто не удивилс…"])

        // Предпросмотр совпадает с документом.
        let units = await ChapterUnits.make(base)
        let preview = ChapterMarkupDocument.preview(units: units, markup: markup)
        #expect(preview.compactMap(\.title) == document.toc.map(\.title))
    }

    @Test("Длинная глава режется на части, оглавление ведёт к первой")
    func longChapter() async throws {
        let paragraph = String(repeating: "Слово за словом идёт длинный текст без заголовков. ", count: 40)
        let body = (0..<80).map { _ in paragraph }.joined(separator: "\n\n")
        let source = "ВСТУПЛЕНИЕ\n\n" + body + "\n\nКОНЕЦ\n\nПоследний абзац.\n"
        let base = try TextDocument.open(data: Data(source.utf8), name: "long.txt")
        let document = await ChapterMarkupDocument.open(base: base, markup: ChapterMarkup(patterns: [.capitals], keepFileChapters: false))
        #expect(document.spine.count > 3)
        #expect(document.spine.allSatisfy { $0.characterCount < 70_000 })
        #expect(document.toc.map(\.title) == ["ВСТУПЛЕНИЕ", "КОНЕЦ"])
    }

    // MARK: - Перенос мест

    @Test("Цитата, закладка и место чтения переезжают в новые главы и обратно")
    func relocation() async throws {
        let root = Self.root()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LibraryStore(root: root.appendingPathComponent("library"))
        let record = try await Self.importText(store, in: root)

        let before = await Self.chapterTexts(try await store.open(record))
        let quote = "На набережной пахло рыбой"
        let at = try #require(Self.place(of: quote, in: before))
        let mark = try #require(Self.place(of: "Здесь начиналась", in: before))
        try await store.save(BookAnnotations(
            bookmarks: [Bookmark(spineIndex: mark.spine, characterOffset: mark.offset, preview: "Здесь")],
            highlights: [Highlight(spineIndex: at.spine, startOffset: at.offset, endOffset: at.offset + (quote as NSString).length,
                                   text: quote, color: .yellow)]
        ), for: record.id)
        await store.updateProgress(bookID: record.id, locator: ReadingLocator(spineIndex: at.spine, characterOffset: at.offset + 3))

        try await store.applyChapterMarkup(ChapterMarkup(patterns: [.capitals], keepFileChapters: false), bookID: record.id)
        let marked = try #require(await store.book(id: record.id))
        #expect(marked.chaptersRevision != nil)
        #expect(marked.layoutKey != marked.contentHash, "кэш вёрстки — свой у разметки")
        let document = try await store.open(marked)
        #expect(document.spine.count == 4)
        let after = await Self.chapterTexts(document)
        let notes = await store.annotations(for: record.id)
        let highlight = try #require(notes.highlights.first)
        let moved = (after[highlight.spineIndex] as NSString)
            .substring(with: NSRange(location: highlight.startOffset, length: highlight.endOffset - highlight.startOffset))
        #expect(moved == quote)
        #expect(highlight.spineIndex == 2)
        let bookmark = try #require(notes.bookmarks.first)
        #expect((after[bookmark.spineIndex] as NSString).substring(from: bookmark.characterOffset).hasPrefix("Здесь начиналась"))
        let locator = try #require(marked.locator)
        #expect((after[locator.spineIndex] as NSString).substring(from: locator.characterOffset).hasPrefix("набережной"))
        #expect(locator.progression > 0.5 && locator.progression < 0.95)

        // Читалка, открытая до разметки, место в старых главах не запишет.
        await store.updateProgress(bookID: record.id, locator: ReadingLocator(spineIndex: 0, characterOffset: 5), chaptersRevision: nil)
        #expect(await store.book(id: record.id)?.locator == locator)

        // Как в файле — места возвращаются туда же.
        try await store.applyChapterMarkup(ChapterMarkup(keepFileChapters: true), bookID: record.id)
        let restored = try #require(await store.book(id: record.id))
        #expect(restored.chaptersRevision == nil)
        #expect(try await store.open(restored).spine.count == 1)
        let back = await store.annotations(for: record.id)
        #expect(back.highlights.first?.startOffset == at.offset)
        #expect(back.highlights.first?.spineIndex == at.spine)
        #expect(back.bookmarks.first?.characterOffset == mark.offset)
        #expect(restored.locator?.characterOffset == at.offset + 3)
    }

    @Test("Строка из читалки становится началом главы и перестаёт им быть")
    func manualHeading() async throws {
        let root = Self.root()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LibraryStore(root: root.appendingPathComponent("library"))
        let record = try await Self.importText(store, in: root)
        let texts = await Self.chapterTexts(try await store.open(record))
        let line = try #require(Self.place(of: "Поезд опоздал", in: texts))

        try await store.setChapterHeading(bookID: record.id, spine: line.spine, offset: line.offset + 4, isHeading: true)
        var current = try #require(await store.book(id: record.id))
        var document = try await store.open(current)
        #expect(document.spine.count == 2)
        // Предисловие TXT сам счёл главой — она остаётся главой файла.
        #expect(document.toc.map(\.title) == ["Предисловие автора, которое никто не читает, но оно есть.",
                                               "Поезд опоздал на час, и никто не удивился."])
        #expect(await store.chapterMarkup(for: record.id)?.added.count == 1)

        // Снять — в новой нарезке это начало второй главы.
        try await store.setChapterHeading(bookID: record.id, spine: 1, offset: 0, isHeading: false)
        current = try #require(await store.book(id: record.id))
        document = try await store.open(current)
        #expect(document.spine.count == 1)
        #expect(current.chaptersRevision == nil, "отметка снята — главы снова как в файле")
    }

    @Test("Своя разметка поверх глав файла: «Глава» из TXT остаётся, снятая — уходит")
    func fileChapters() async throws {
        let source = """
        Глава 1

        Первый абзац.

        ОСОБАЯ СЦЕНА

        Второй абзац.

        Глава 2

        Третий абзац.
        """
        let base = try TextDocument.open(data: Data(source.utf8), name: "x.txt")
        #expect(base.spine.count == 2)
        let units = await ChapterUnits.make(base)
        #expect(units.fileChapterStarts.map(\.title) == ["Глава 1", "Глава 2"])
        var markup = ChapterMarkup(keepFileChapters: true)
        let scene = try #require(units.units.firstIndex { $0.text == "ОСОБАЯ СЦЕНА" })
        markup.added = [units.mark(scene)]
        let document = ChapterMarkupDocument(base: base, units: units, markup: markup)
        #expect(document.toc.map(\.title) == ["Глава 1", "ОСОБАЯ СЦЕНА", "Глава 2"])
        let second = try #require(units.units.firstIndex { $0.text == "Глава 2" })
        markup.removed = [units.mark(second)]
        #expect(ChapterMarkupDocument(base: base, units: units, markup: markup).toc.map(\.title) == ["Глава 1", "ОСОБАЯ СЦЕНА"])
        // Отметка держится за текст: номер сдвинулся — строка всё равно находится.
        #expect(units.resolve(ChapterMarkup.Mark(unit: scene + 2, text: "ОСОБАЯ СЦЕНА")) == scene)
        #expect(units.resolve(ChapterMarkup.Mark(unit: scene, text: "Такой строки нет")) == nil)
    }

    // MARK: - Синхронизация

    @Test("Разметка переезжает на другое устройство, места — в той же нарезке")
    func sync() async throws {
        let root = Self.root()
        defer { try? FileManager.default.removeItem(at: root) }
        let phone = LibraryStore(root: root.appendingPathComponent("phone"))
        let mac = LibraryStore(root: root.appendingPathComponent("mac"))
        let phoneBook = try await Self.importText(phone, in: root.appendingPathComponent("a"))
        let macBook = try await Self.importText(mac, in: root.appendingPathComponent("b"))
        let folder = FolderSyncTransport(root: root.appendingPathComponent("drive"))
        let phoneEngine = SyncEngine(store: phone, transport: folder, device: SyncDevice(id: "phone", name: "iPhone"))
        let macEngine = SyncEngine(store: mac, transport: folder, device: SyncDevice(id: "mac", name: "Mac"))

        // На Mac цитата в главах файла — до разметки.
        let texts = await Self.chapterTexts(try await mac.open(macBook))
        let quote = "Город встретил его ветром"
        let at = try #require(Self.place(of: quote, in: texts))
        let highlight = Highlight(spineIndex: at.spine, startOffset: at.offset, endOffset: at.offset + (quote as NSString).length,
                                  text: quote, color: .green)
        try await mac.save(BookAnnotations(highlights: [highlight]), for: macBook.id)
        _ = await macEngine.syncAll()

        // На iPhone книгу разметили и синхронизировали.
        try await phone.applyChapterMarkup(ChapterMarkup(patterns: [.capitals], keepFileChapters: false).edited(), bookID: phoneBook.id)
        _ = await phoneEngine.syncAll()
        let phoneNotes = await phone.annotations(for: phoneBook.id)
        #expect(phoneNotes.highlights.isEmpty, "цитата Mac в старых главах на iPhone не пришла")

        // Mac получает разметку, переносит свою цитату и отдаёт её уже в новых главах.
        let report = await macEngine.syncAll()
        #expect(report.failures.isEmpty)
        let onMac = try #require(await mac.book(id: macBook.id))
        let onPhone = try #require(await phone.book(id: phoneBook.id))
        #expect(onMac.chaptersRevision == onPhone.chaptersRevision)
        #expect(await mac.chapterMarkup(for: macBook.id)?.patterns == [.capitals])
        let moved = try #require(await mac.annotations(for: macBook.id).highlights.first)
        #expect(moved.spineIndex == 2)
        _ = await phoneEngine.syncAll()
        let arrived = try #require(await phone.annotations(for: phoneBook.id).highlights.first)
        #expect(arrived.spineIndex == moved.spineIndex && arrived.startOffset == moved.startOffset)
        let phoneTexts = await Self.chapterTexts(try await phone.open(onPhone))
        #expect((phoneTexts[arrived.spineIndex] as NSString).substring(from: arrived.startOffset).hasPrefix(quote))

        // Второй проход ничего не меняет.
        #expect(await macEngine.syncAll().updated == 0)
    }

    // MARK: - Склейка

    @Test("Склейка: порядок имён, название, файл — глава")
    func merge() async throws {
        let root = Self.root()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let files = [
            ("Роман — 10.txt", "Десятая часть.\n\nКонец."),
            ("Роман — 2.md", "# Вторая\n\nТекст *второй* части."),
            ("Роман — 1.txt", "Первая часть романа.\n\nЕщё абзац."),
        ].map { name, text -> URL in
            let url = root.appendingPathComponent(name)
            try? Data(text.utf8).write(to: url)
            return url
        }
        let ordered = BookConcatenation.naturalOrder(files)
        #expect(ordered.map(\.lastPathComponent) == ["Роман — 1.txt", "Роман — 2.md", "Роман — 10.txt"])
        #expect(BookConcatenation.suggestedTitle(ordered) == "Роман")

        let store = LibraryStore(root: root.appendingPathComponent("library"))
        guard case .imported(let record) = try await store.importMerged(ordered, title: "", author: "Автор") else {
            Issue.record("книга не добавилась")
            return
        }
        #expect(record.format == .epub)
        #expect(record.title == "Роман")
        #expect(record.authors == ["Автор"])
        let document = try await store.open(record)
        #expect(document.spine.count == 3)
        #expect(document.toc.map(\.title) == ["Роман — 1", "Роман — 2", "Роман — 10"])
        let texts = await Self.chapterTexts(document)
        #expect(texts[0].contains("Первая часть романа"))
        #expect(texts[1].contains("Вторая") && texts[1].contains("второй"))
        #expect(texts[2].contains("Десятая часть"))

        // PDF не склеивается — понятная ошибка.
        let pdf = root.appendingPathComponent("скан.pdf")
        try Data("%PDF-1.4\n".utf8).write(to: pdf)
        await #expect(throws: (any Error).self) { try await store.importMerged([ordered[0], pdf], title: "x") }
    }
}
