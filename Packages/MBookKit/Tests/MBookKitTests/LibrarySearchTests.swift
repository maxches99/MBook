import Foundation
import MBookDomain
import MBookLibrary
import Testing
@testable import MBookFormatFB2
@testable import MBookSearch
@testable import MBookTypeset

@Suite("Поиск по библиотеке: нормализация и запрос")
struct LibraryQueryTests {
    @Test("Свёртка: регистр, «ё», латинская диакритика; «й» — своя буква")
    func folding() {
        #expect(SearchFolding.fold("Ёлка") == "елка")
        #expect(SearchFolding.fold("ЕЩЁ") == "еще")
        #expect(SearchFolding.fold("Café") == "cafe")
        #expect(SearchFolding.fold("Йод") == "йод")
        // Текст для индекса: только «ё», длина в UTF-16 та же — смещения не плывут.
        let text = "Ёжик и ёлка"
        #expect(SearchFolding.indexText(text) == "Ежик и елка")
        #expect((SearchFolding.indexText(text) as NSString).length == (text as NSString).length)
    }

    @Test("Слова режутся как в unicode61: дефис и апостроф — разделители")
    func tokens() {
        let tokens = SearchFolding.tokens(in: "Из-за don’t, 1812 г.")
        #expect(tokens.map(\.folded) == ["из", "за", "don", "t", "1812", "г"])
        #expect(tokens[1].range == NSRange(location: 3, length: 2))
    }

    @Test("Слова — по основе, фраза в кавычках — как есть, однобуквенные не ищутся")
    func parsing() {
        let query = LibraryQuery("Наташу «Войну и мир» и окна")
        #expect(query.terms == [.phrase(["войну", "и", "мир"]), .prefix("наташ"), .prefix("окн")])
        #expect(query.matchExpression == "\"войну и мир\" \"наташ\"* \"окн\"*")
        #expect(LibraryQuery("и в а").isEmpty)
        #expect(LibraryQuery("  ").isEmpty)
        // Незакрытая кавычка — фраза до конца строки.
        #expect(LibraryQuery("\"ёлка в лесу").terms == [.phrase(["елка", "в", "лесу"])])
        // Имена склоняются: основа «Магнусом» — «магнус».
        #expect(LibraryQuery("Магнусом").terms == [.prefix("магнус")])
        // Короткому слову — только однобуквенное окончание: «страх» не превращается в «стр».
        #expect(LibraryQuery("страх домом").terms == [.prefix("страх"), .prefix("домом")])
    }

    @Test("Совпадения: все слова в тексте, основа с начала слова, фраза подряд")
    func matches() {
        let text = "Наташей любовались все. Ёлка горела, а Наташа смеялась."
        let query = LibraryQuery("наташу ёлка")
        let found = query.matches(in: text).map { (text as NSString).substring(with: $0) }
        #expect(found == ["Наташей", "Ёлка", "Наташа"])
        // Нет одного из слов — нет совпадения вовсе.
        #expect(LibraryQuery("наташа снег").matches(in: text).isEmpty)
        // Основа ищется с начала слова: «ташей» внутри «Наташей» — не совпадение.
        #expect(LibraryQuery("ташей").matches(in: text).isEmpty)
        // Фраза: слова подряд и целиком.
        #expect(LibraryQuery("\"ёлка горела\"").matches(in: text).count == 1)
        #expect(LibraryQuery("\"ёлка горит\"").matches(in: text).isEmpty)
        #expect(LibraryQuery("\"наташ\"").matches(in: text).isEmpty)
    }

    @Test("Куски главы: смещения точные, короткие абзацы склеиваются, длинные режутся")
    func chunks() {
        let dialog = (1...30).map { "— Реплика номер \($0)." }.joined(separator: "\n")
        let long = Array(repeating: "слово", count: 1200).joined(separator: " ")
        let text = "Заголовок\n\(dialog)\n\u{FFFC}\n\(long)\nКонец."
        let chunks = TextChunker.chunks(of: text)
        let string = text as NSString
        for chunk in chunks {
            #expect(string.substring(with: NSRange(location: chunk.start, length: (chunk.text as NSString).length)) == chunk.text)
            #expect((chunk.text as NSString).length <= TextChunker.limit)
        }
        // Диалог из 30 строк — несколько кусков, а не тридцать.
        #expect(chunks.count < 15)
        // Ни одно слово не потерялось.
        let words = chunks.flatMap { SearchFolding.tokens(in: $0.text).map(\.folded) }
        #expect(words == SearchFolding.tokens(in: text).map(\.folded))
    }

    @Test("Фрагмент: подсветка всех слов, обрезка по словам")
    func snippet() {
        let text = String(repeating: "слово ", count: 30) + "Наташа и Пьер" + String(repeating: " слово", count: 30)
        let query = LibraryQuery("наташа пьер")
        let matches = query.matches(in: text)
        let snippet = SearchSnippet.make(text: text, around: matches[0], highlights: matches)
        #expect(snippet.text.hasPrefix("…слово"))
        #expect(snippet.text.hasSuffix("слово…"))
        #expect(snippet.highlights.map { (snippet.text as NSString).substring(with: $0) } == ["Наташа", "Пьер"])
    }

    @Test("Цитаты и заметки: слова и в тексте, и в заметке")
    func notes() {
        let quote = Highlight(spineIndex: 2, startOffset: 10, endOffset: 40, text: "Все счастливые семьи похожи друг на друга",
                              note: "Перечитать про Облонских")
        let plain = Highlight(spineIndex: 3, startOffset: 0, endOffset: 5, text: "Ничего общего")
        let mark = Bookmark(spineIndex: 1, characterOffset: 0, preview: "Начало главы", note: "Здесь про семью Облонских")
        let bare = Bookmark(spineIndex: 1, characterOffset: 50, preview: "Семья без заметки")
        let annotations = BookAnnotations(bookmarks: [mark, bare], highlights: [quote, plain])
        let book = UUID()

        let found = NoteSearch.matches(LibraryQuery("семьи облонских"), in: annotations, bookID: book)
        #expect(found.map(\.id) == [quote.id, mark.id])
        let first = found[0]
        #expect(first.textHighlights.map { (first.text as NSString).substring(with: $0) } == ["семьи"])
        #expect(first.noteHighlights.map { (first.note! as NSString).substring(with: $0) } == ["Облонских"])
        // Закладка без заметки в выдачу не попадает, даже если совпала по началу страницы.
        #expect(NoteSearch.matches(LibraryQuery("семья"), in: annotations, bookID: book).map(\.id) == [quote.id, mark.id])
    }
}

@Suite("Поиск по библиотеке: индекс FTS5")
struct LibraryTextIndexTests {
    static let fb2 = """
    <?xml version="1.0" encoding="utf-8"?>
    <FictionBook xmlns:l="http://www.w3.org/1999/xlink">
    <description><title-info><book-title>Проба</book-title><lang>ru</lang></title-info></description>
    <body>
    <section id="s1"><title><p>Первая</p></title>
    <p>Наташа Ростова впервые приехала на бал. Длинное предложение, которое верстальщик обязательно перенёс бы.</p>
    <p>Ёлка стояла в углу залы.</p>
    </section>
    <section id="s2"><title><p>Вторая</p></title>
    <p>Пьер долго смотрел на Наташу, а потом сказал: «Война и мир».</p>
    <p>Про войну и мир говорили все.</p>
    </section>
    <section id="s3"><title><p>Третья</p></title>
    <p>Снова бал, и снова Наташей любовались.</p>
    </section>
    </body>
    </FictionBook>
    """

    static func makeIndex() -> LibraryTextIndex {
        LibraryTextIndex(url: FileManager.default.temporaryDirectory
            .appendingPathComponent("mbook-fulltext-test-\(UUID().uuidString)/fulltext.sqlite"))
    }

    static func record(hash: String = "hash-1", format: BookFormat = .fb2) -> BookRecord {
        BookRecord(title: "Проба", authors: [], format: format, fileName: "original.fb2", fileSize: 1,
                   contentHash: hash, hasCover: false)
    }

    @Test("Находит по основе, без «ё» и регистра; смещение — место в тексте главы")
    func searchFindsPlaces() async throws {
        let index = Self.makeIndex()
        let document = try FB2Document(data: Data(Self.fb2.utf8))
        let record = Self.record()
        let outcome = try await LibraryIndexer(index: index).index(record, document: document)
        guard case .indexed(let characters) = outcome else { Issue.record("\(outcome)"); return }
        #expect(characters > 100)

        let results = await index.search(LibraryQuery("наташу"))
        #expect(results.map(\.bookID) == [record.id])
        #expect(results[0].count == 3)
        #expect(results[0].hits.map(\.matchedText) == ["Наташа", "Наташу", "Наташей"])

        // Смещение совпадения — ровно то, что понимает читалка: текст главы у
        // поиска внутри книги в этом месте начинается с найденного слова.
        let search = BookSearchService(document: document, settings: ReaderSettings())
        for hit in results[0].hits {
            let chapter: String = await search.chapterText(at: hit.spineIndex)
            #expect((chapter as NSString).substring(with: NSRange(location: hit.characterOffset, length: hit.length)) == hit.matchedText)
        }

        let yo = await index.search(LibraryQuery("елка"))
        #expect(yo.first?.hits.first?.matchedText == "Ёлка")
        #expect(yo.first?.hits.first?.snippet.contains("Ёлка") == true)

        // Фраза — только подряд и в этой форме; без кавычек — слова в любом порядке и форме.
        #expect(await index.search(LibraryQuery("\"война и мир\"")).first?.count == 1)
        #expect(await index.search(LibraryQuery("\"мир война\"")).isEmpty)
        #expect(await index.search(LibraryQuery("мир войной")).first?.count == 1)
        #expect(await index.search(LibraryQuery("балерина")).isEmpty)
    }

    @Test("Удаление, смена файла, повторная индексация не нужна")
    func incremental() async throws {
        let index = Self.makeIndex()
        let indexer = LibraryIndexer(index: index)
        let document = try FB2Document(data: Data(Self.fb2.utf8))
        var record = Self.record()
        _ = try await indexer.index(record, document: document)
        #expect(try await indexer.index(record, document: document) == .upToDate)
        #expect(LibraryIndexer.needsWork(record, state: await index.state(of: record.id)) == false)

        // Файл заменили (обновление книги): другой хеш — книга индексируется заново, без дублей.
        record.contentHash = "hash-2"
        #expect(LibraryIndexer.needsWork(record, state: await index.state(of: record.id)))
        _ = try await indexer.index(record, document: document)
        #expect(await index.search(LibraryQuery("наташа")).first?.count == 3)
        #expect(await index.state(of: record.id)?.contentHash == "hash-2")

        try await index.remove(bookID: record.id)
        #expect(await index.search(LibraryQuery("наташа")).isEmpty)
        #expect(await index.state(of: record.id) == nil)
        #expect(await index.statistics().chunks == 0)
    }

    @Test("Прерванная индексация продолжается с той же главы")
    func resumes() async throws {
        let index = Self.makeIndex()
        let document = try FB2Document(data: Data(Self.fb2.utf8))
        let record = Self.record()
        // Как будто прервали после первой главы.
        let source = BookTextSource(document: document)
        try await index.begin(bookID: record.id, contentHash: record.contentHash, spineCount: source.count)
        try await index.add(bookID: record.id, spineIndex: 0, chunks: TextChunker.chunks(of: await source.text(at: 0)))
        #expect(await index.state(of: record.id)?.status == .partial)
        #expect(await index.state(of: record.id)?.nextSpine == 1)
        // Поиск уже видит то, что успели.
        #expect(await index.search(LibraryQuery("наташа")).first?.count == 1)

        // Отменённая задача не пишет ничего.
        let cancelled = Task { try await LibraryIndexer(index: index).index(record, document: document) }
        cancelled.cancel()
        _ = try? await cancelled.value

        let outcome = try await LibraryIndexer(index: index).index(record, document: document)
        #expect(outcome != .interrupted)
        #expect(await index.state(of: record.id)?.status == .done)
        #expect(await index.search(LibraryQuery("наташа")).first?.count == 3)
    }

    @Test("Комиксы и аудиокниги пропускаются, не открывая файл")
    func skipsComics() async throws {
        let index = Self.makeIndex()
        let comic = Self.record(format: .cbz)
        let outcome = try await LibraryIndexer(index: index)
            .index(comic, fileURL: URL(fileURLWithPath: "/nonexistent/original.cbz"))
        #expect(outcome == .skipped)
        #expect(await index.state(of: comic.id)?.status == .skipped)
        #expect(LibraryIndexer.needsWork(comic, state: await index.state(of: comic.id)) == false)
    }

    @Test("Битый файл индекса — пересоздаётся, а не ломает поиск")
    func recoversFromGarbage() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mbook-fulltext-test-\(UUID().uuidString).sqlite")
        try Data(repeating: 0x42, count: 4096).write(to: url)
        let index = LibraryTextIndex(url: url)
        let document = try FB2Document(data: Data(Self.fb2.utf8))
        _ = try await LibraryIndexer(index: index).index(Self.record(), document: document)
        #expect(await index.search(LibraryQuery("пьер")).count == 1)
        await index.reset()
    }
}
