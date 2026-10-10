import Foundation
import MBookDomain
import Testing
@testable import MBookExport
@testable import MBookLibrary
@testable import MBookSearch

@Suite("Теги цитат")
struct HighlightTagsTests {
    static let t0 = Date(timeIntervalSince1970: 1_790_000_000)

    static func quote(_ id: UUID = UUID(), text: String = "Все счастливые семьи похожи друг на друга",
                      tags: [String] = [], at date: Date = t0) -> Highlight {
        var highlight = Highlight(id: id, spineIndex: 0, startOffset: 0, endOffset: 10, text: text, createdAt: date)
        if !tags.isEmpty { highlight.setTags(tags, at: date) }
        return highlight
    }

    static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    // MARK: - Нормализация

    @Test("Нормализация: без «#», без пробелов по краям, без повторов без учёта регистра")
    func normalization() {
        #expect(HighlightTags.clean("  #Философия ") == "Философия")
        #expect(HighlightTags.clean("##  к   перечитыванию ") == "к перечитыванию")
        #expect(HighlightTags.clean(" # ") == nil)
        #expect(HighlightTags.clean("") == nil)
        #expect(HighlightTags.key("#ЛЮБОВЬ ") == "любовь")
        #expect(HighlightTags.normalized(["любовь", "#Любовь", "  война", "", "#"]) == ["война", "любовь"])
        #expect(HighlightTags.normalized([String(repeating: "я", count: 100)]).first?.count == HighlightTags.maxLength)
        #expect(HighlightTags.parse("#война #мир, смерть; C#\nжизнь").contains("C#"))
        #expect(HighlightTags.parse("#война #мир, смерть; C#\nжизнь").count == 5)
        #expect(HighlightTags.parse(" , ;").isEmpty)
    }

    @Test("setTags: даты у изменённых тегов, цитата считается изменённой, тот же набор — без правки")
    func setTags() {
        var highlight = Self.quote()
        highlight.setTags(["#Война", "мир"], at: Self.t0 + 10)
        #expect(highlight.tags == ["Война", "мир"])
        #expect(highlight.tagDates == ["война": Self.t0 + 10, "мир": Self.t0 + 10])
        #expect(highlight.modifiedAt == Self.t0 + 10)

        highlight.setTags(["война", "МИР"].map { $0 == "война" ? "Война" : "мир" }, at: Self.t0 + 20)
        #expect(highlight.modifiedAt == Self.t0 + 10, "тот же набор — не правка")

        highlight.removeTag("МИР", at: Self.t0 + 30)
        #expect(highlight.tags == ["Война"])
        #expect(highlight.tagDates["мир"] == Self.t0 + 30, "снятый тег остаётся меткой")
        #expect(highlight.tagDates["война"] == Self.t0 + 10)
        #expect(highlight.hasTag("#война"))
    }

    // MARK: - Кодирование

    @Test("Старый файл без тегов читается с пустым списком, цитата без тегов пишется как раньше")
    func legacyDecoding() throws {
        let json = """
        {"highlights":[{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","spineIndex":2,"startOffset":5,"endOffset":9,
        "text":"цитата","color":1,"note":"мысль","createdAt":"2026-09-01T10:00:00Z"}]}
        """
        let annotations = try Self.decoder().decode(BookAnnotations.self, from: Data(json.utf8))
        let highlight = try #require(annotations.highlights.first)
        #expect(highlight.tags.isEmpty)
        #expect(highlight.tagDates.isEmpty)
        #expect(highlight.color == .green)
        #expect(highlight.note == "мысль")

        let written = String(decoding: try Self.encoder().encode(highlight), as: UTF8.self)
        #expect(!written.contains("tags"), "у цитаты без тегов полей тегов в файле нет")
    }

    @Test("Теги и их даты переживают запись и чтение")
    func roundTrip() throws {
        var highlight = Self.quote(tags: ["Война", "мир"])
        highlight.removeTag("мир", at: Self.t0 + 5)
        let data = try Self.encoder().encode(BookAnnotations(highlights: [highlight]))
        let read = try Self.decoder().decode(BookAnnotations.self, from: data)
        #expect(read.highlights == [highlight])
        #expect(read.highlights[0].tags == ["Война"])
        #expect(read.highlights[0].tagDates["мир"] == Self.t0 + 5)
    }

    @Test("Теги из файла приводятся к норме: «#», повторы, регистр")
    func decodingNormalizes() throws {
        let json = """
        {"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","spineIndex":0,"startOffset":0,"endOffset":1,"text":"т","color":0,
        "tags":["#Мир"," мир","война"],"createdAt":"2026-09-01T10:00:00Z"}
        """
        let highlight = try Self.decoder().decode(Highlight.self, from: Data(json.utf8))
        #expect(highlight.tags == ["война", "Мир"])
    }

    // MARK: - Слияние (ADR-027, ADR-072)

    @Test("Слияние: теги, добавленные на двух устройствах, складываются")
    func mergeConcurrentAdds() {
        let id = UUID()
        let base = Self.quote(id, tags: ["война"])
        var phone = base
        phone.addTag("смерть", at: Self.t0 + 60)
        var mac = base
        mac.addTag("философия", at: Self.t0 + 90)
        mac.color = .pink

        let merged = BookAnnotations.merged(BookAnnotations(highlights: [phone]), BookAnnotations(highlights: [mac]))
        let result = try? #require(merged.highlights.first)
        #expect(result?.tags == ["война", "смерть", "философия"])
        #expect(result?.color == .pink, "цвет — у свежей правки цитаты")
        #expect(BookAnnotations.merged(BookAnnotations(highlights: [mac]), BookAnnotations(highlights: [phone])) == merged)
        #expect(BookAnnotations.merged(merged, merged) == merged)
    }

    @Test("Слияние: снятый тег не возвращается со старой копии, а добавленный позже снятия — остаётся")
    func mergeRemoval() throws {
        let id = UUID()
        let base = Self.quote(id, tags: ["война", "мир"])
        var phone = base
        phone.removeTag("мир", at: Self.t0 + 60)
        // Mac о снятии не знает и правит другое — заметку.
        var mac = base
        mac.note = "к разговору"
        mac.modifiedAt = Self.t0 + 120

        let merged = BookAnnotations.merged(BookAnnotations(highlights: [phone]), BookAnnotations(highlights: [mac]))
        #expect(merged.highlights.first?.tags == ["война"], "снятый тег вернулся со старой копии")
        #expect(merged.highlights.first?.note == "к разговору")

        // Mac получил снятие, а потом тег добавили снова: свежее намерение побеждает
        // и старую метку снятия с iPhone.
        var again = try #require(merged.highlights.first)
        again.addTag("Мир", at: Self.t0 + 200)
        let readded = BookAnnotations.merged(BookAnnotations(highlights: [phone]), BookAnnotations(highlights: [again]))
        #expect(readded.highlights.first?.tags == ["война", "Мир"])
        #expect(BookAnnotations.merged(BookAnnotations(highlights: [again]), BookAnnotations(highlights: [phone])) == readded)
    }

    @Test("Слияние: копия старой версии без дат тегов, три устройства в любом порядке")
    func mergeLegacyAndAssociativity() throws {
        let id = UUID()
        // Старая версия: теги без дат (так их запишет только чужой или ручной файл) — датируются правкой цитаты.
        let json = """
        {"id":"\(id.uuidString)","spineIndex":0,"startOffset":0,"endOffset":10,"text":"т","color":0,
        "tags":["мир"],"createdAt":"2026-09-01T10:00:00Z","modifiedAt":"2026-09-02T10:00:00Z"}
        """
        let legacy = try Self.decoder().decode(Highlight.self, from: Data(json.utf8))
        var newer = legacy
        newer.removeTag("мир", at: legacy.updatedAt + 60)
        var third = legacy
        third.addTag("война", at: legacy.updatedAt + 30)

        let copies = [legacy, newer, third].map { BookAnnotations(highlights: [$0]) }
        let orders = [[0, 1, 2], [2, 1, 0], [1, 0, 2], [2, 0, 1]]
        let results = orders.map { order in
            BookAnnotations.merged(BookAnnotations.merged(copies[order[0]], copies[order[1]]), copies[order[2]])
        }
        #expect(Set(results).count == 1, "порядок слияния повлиял на результат")
        #expect(results[0].highlights.first?.tags == ["война"])
    }

    @Test("Слияние: удалённая цитата не воскресает от старых тегов")
    func mergeDeletedHighlight() {
        let id = UUID()
        let tagged = Self.quote(id, tags: ["мир"])
        var deleted = BookAnnotations(highlights: [tagged])
        deleted.removeHighlights([id], at: Self.t0 + 60)
        let merged = BookAnnotations.merged(deleted, BookAnnotations(highlights: [tagged]))
        #expect(merged.highlights.isEmpty)
    }

    @Test("Перенос цитаты на другое место сохраняет теги и даты")
    func relocation() {
        let highlight = Self.quote(tags: ["мир"])
        let moved = highlight.relocated(spineIndex: 3, startOffset: 40, endOffset: 50)
        #expect(moved.id == highlight.id)
        #expect(moved.tags == ["мир"])
        #expect(moved.tagDates == highlight.tagDates)
        #expect(moved.spineIndex == 3)
        let copy = highlight.relocated(id: UUID(), spineIndex: 0, startOffset: 0, endOffset: 10)
        #expect(copy.id != highlight.id)
        #expect(copy.tags == ["мир"])
    }

    // MARK: - Счётчики и подсказки

    @Test("Теги полки: число цитат, самое частое написание, подсказки")
    func countsAndSuggestions() {
        let highlights = [
            Self.quote(tags: ["Война", "мир"]),
            Self.quote(tags: ["война"]),
            Self.quote(tags: ["война", "смерть"]),
            Self.quote(tags: ["мир"]),
        ]
        let counts = HighlightTags.counts(highlights)
        #expect(counts.map(\.name) == ["война", "мир", "смерть"])
        #expect(counts.map(\.count) == [3, 2, 1])
        #expect(HighlightTags.suggestions(for: "", known: counts, excluding: ["МИР"]) == ["война", "смерть"])
        #expect(HighlightTags.suggestions(for: "#с", known: counts, excluding: []) == ["смерть"])
        #expect(HighlightTags.suggestions(for: "ир", known: counts, excluding: []) == ["мир"])
    }

    @Test("Теги полки и цитаты по тегу из хранилища")
    func store() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("tags-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LibraryStore(root: root)
        let source = root.appendingPathComponent("book.txt")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try "Текст".write(to: source, atomically: true, encoding: .utf8)
        guard case .imported(let record) = try await store.importBook(from: source, announce: false) else {
            Issue.record("не импортировалась")
            return
        }
        try await store.save(BookAnnotations(highlights: [Self.quote(tags: ["мир"]), Self.quote(tags: ["Мир", "война"]), Self.quote()]),
                             for: record.id, notify: false)
        let counts = await store.highlightTagCounts()
        #expect(counts.map(\.key) == ["мир", "война"])
        #expect(await store.highlights(taggedWith: "#МИР").count == 2)
    }

    // MARK: - Поиск, подборка, Spotlight

    @Test("Поиск по заметкам находит цитату по тегу")
    func noteSearch() {
        let tagged = Self.quote(text: "Все смешалось в доме", tags: ["Облонские", "семья"])
        let plain = Self.quote(text: "Другая цитата")
        let annotations = BookAnnotations(highlights: [tagged, plain])
        let found = NoteSearch.matches(LibraryQuery("облонские"), in: annotations, bookID: UUID())
        #expect(found.map(\.id) == [tagged.id])
        #expect(found.first?.matchedTags == ["Облонские"])
        #expect(found.first?.textHighlights.isEmpty == true)
        #expect(found.first?.noteHighlights.isEmpty == true)
        // Слова запроса — в тексте и в теге одновременно.
        #expect(NoteSearch.matches(LibraryQuery("доме семья"), in: annotations, bookID: UUID()).map(\.id) == [tagged.id])
    }

    @Test("«Подборка дня» по тегам: только с выбранными, без выбора и при пропавших тегах — все")
    func digestFilter() {
        let book = UUID()
        let war = QuoteDigest.Candidate(Self.quote(tags: ["Война"]), bookID: book)
        let peace = QuoteDigest.Candidate(Self.quote(tags: ["мир"]), bookID: book)
        let plain = QuoteDigest.Candidate(Self.quote(), bookID: book)
        let all = [war, peace, plain]
        #expect(QuoteDigest.filtered(all, tags: []) == all)
        #expect(QuoteDigest.filtered(all, tags: ["#война"]) == [war])
        #expect(QuoteDigest.filtered(all, tags: ["война", "МИР"]) == [war, peace])
        #expect(QuoteDigest.filtered(all, tags: ["нет такого"]) == all)
        #expect(war.isMarked, "цитата с тегом — отмеченная")
        #expect(!plain.isMarked)
    }

    @Test("Spotlight: теги — в ключевых словах, подпись меняется только у цитат с тегами")
    func spotlight() {
        let record = BookRecord(title: "Анна Каренина", authors: ["Лев Толстой"], format: .fb2, fileName: "a.fb2",
                                fileSize: 1, contentHash: "h", hasCover: false)
        let highlight = Self.quote(tags: ["семья"])
        #expect(SpotlightPlan.quoteKeywords(highlight, record: record) == ["цитата", "Анна Каренина", "семья", "#семья"])
        #expect(SpotlightPlan.quoteKeywords(Self.quote(), record: record) == ["цитата", "Анна Каренина"])
    }

    // MARK: - .mbookshare

    @Test(".mbookshare переносит теги цитат")
    func sharePackage() throws {
        let highlight = Self.quote(tags: ["мир", "война"])
        let manifest = SharePackage.Manifest(title: "Книга", authors: [], contentHash: "h", bookFileName: "b.fb2", hasBook: false)
        let data = try SharePackage(manifest: manifest, notes: SharePackage.Notes(highlights: [highlight]), book: nil).data()
        let read = try SharePackage(data: data)
        #expect(read.notes.highlights.first?.tags == ["война", "мир"])
    }

    // MARK: - Экспорт

    static func document() -> NotesDocument {
        let record = BookRecord(title: "Анна Каренина", authors: ["Лев Толстой"], format: .fb2, fileName: "a.fb2",
                                fileSize: 1, contentHash: "h", hasCover: false)
        let highlights = [
            Self.quote(text: "Все счастливые семьи", tags: ["семья", "к перечитыванию", "1877"]),
            Self.quote(text: "Без тегов"),
        ]
        return NotesDocument(record: record, annotations: BookAnnotations(highlights: highlights), chapterTitles: [0: "Часть первая"])
    }

    @Test("Obsidian: теги цитат — #тегами под цитатой и в свойстве tags")
    func obsidian() {
        let text = ObsidianExporter.markdown(Self.document(), exportedAt: Self.t0)
        #expect(text.contains("tags: [книги, mbook, _1877, к-перечитыванию, семья]"))
        #expect(text.contains("> Все счастливые семьи\n>\n> #_1877 #к-перечитыванию #семья\n^mbook-"))
        #expect(!text.contains("> Без тегов\n>\n> #"))
        #expect(ObsidianExporter.obsidianTag("C++ и Swift") == "C-и-Swift")
        #expect(ObsidianExporter.obsidianTag("+++") == nil)
    }

    @Test("Notion: строка тегов под цитатой; в базе — multi-select «Теги»")
    func notion() {
        let document = Self.document()
        let blocks = NotionExporter.blocks(document)
        let tagLine = blocks.first { block in
            ((block["paragraph"] as? [String: Any])?["rich_text"] as? [[String: Any]])?
                .contains { (($0["text"] as? [String: Any])?["content"] as? String)?.hasPrefix("#") == true } == true
        }
        #expect(((tagLine?["paragraph"] as? [String: Any])?["rich_text"] as? [[String: Any]])?
            .first.flatMap { ($0["text"] as? [String: Any])?["content"] as? String } == "#1877 #к перечитыванию #семья")

        let page = NotionExporter.pageBody(document, parent: .page("p"), children: [])
        #expect((page["parent"] as? [String: String]) == ["page_id": "p"])
        #expect((page["properties"] as? [String: Any])?["Теги"] == nil)

        let row = NotionExporter.pageBody(document, parent: .database("db", title: "Name", tags: "Теги"), children: [])
        #expect((row["parent"] as? [String: String]) == ["database_id": "db"])
        let properties = row["properties"] as? [String: Any]
        #expect(properties?["Name"] != nil)
        let options = ((properties?["Теги"] as? [String: Any])?["multi_select"] as? [[String: String]])?.compactMap { $0["name"] }
        #expect(options == ["1877", "к перечитыванию", "семья"])
        #expect(NotionExporter.multiSelectName("война, мир") == "война  мир")
        #expect(NotionExporter.tagsPropertyName(in: ["Tags": ["type": "multi_select"], "Name": ["type": "title"]]) == "Tags")
        #expect(NotionExporter.tagsPropertyName(in: ["Теги": ["type": "rich_text"]]) == nil)
    }

    @Test("Anki: цитаты с тегами в колонке тегов")
    func anki() {
        let document = Self.document()
        let quotes = document.annotations.highlights.map {
            AnkiExporter.Quote(highlight: $0, bookTitle: document.record.title, author: document.record.authorLine)
        }
        let text = AnkiExporter.quotes(quotes)
        let lines = text.split(separator: "\n").map(String.init)
        #expect(lines[0...2] == ["#separator:tab", "#html:true", "#tags column:4"])
        #expect(lines[3] == "Все счастливые семьи\t\tАнна Каренина — Лев Толстой\t1877 к_перечитыванию семья")
        #expect(lines[4] == "Без тегов\t\tАнна Каренина — Лев Толстой\t")
    }

    @Test("Markdown и отпечаток экспорта учитывают теги")
    func markdownAndFingerprint() {
        let document = Self.document()
        let markdown = AnnotationExporter.markdown(title: "Анна Каренина", authors: [], annotations: document.annotations) { _ in "Глава" }
        #expect(markdown.contains("Теги: #1877 #к перечитыванию #семья"))

        var annotations = document.annotations
        annotations.highlights[1].addTag("новое", at: Self.t0 + 1)
        let changed = NotesDocument(record: document.record, annotations: annotations, chapterTitles: document.chapterTitles)
        #expect(changed.fingerprint != document.fingerprint)
        #expect(document.tags == ["1877", "к перечитыванию", "семья"])
    }
}
