import Foundation
import MBookDomain
import Testing
@testable import MBookLibrary
@testable import MBookSync

@Suite("Умные полки (ADR-082)")
struct SmartShelfTests {
    static let now = Date(timeIntervalSince1970: 1_790_000_000)
    static let day = 86400.0

    static func record(
        _ title: String, format: BookFormat = .epub, size: Int = 1_000_000, progress: Double = 0,
        addedDaysAgo: Double = 100, openedDaysAgo: Double? = nil, source: String? = nil
    ) -> BookRecord {
        var book = BookRecord(
            title: title, authors: ["Автор"], format: format, fileName: "x", fileSize: size, contentHash: title,
            hasCover: false, addedAt: now.addingTimeInterval(-addedDaysAgo * day),
            openedAt: openedDaysAgo.map { now.addingTimeInterval(-$0 * day) }, progression: progress
        )
        book.sourceURL = source.flatMap(URL.init(string:))
        return book
    }

    static func titles(_ shelf: SmartCollection, _ books: [BookRecord], context: SmartShelfContext = SmartShelfContext()) -> Set<String> {
        Set(books.filter { shelf.matches($0, now: now, context: context) }.map(\.title))
    }

    static func preset(_ name: String) -> SmartCollection {
        SmartCollection.presets.first { $0.name == name }!
    }

    @Test("Тип и источник: книга, комикс, аудио, статья, фанфик; файл, каталог, AO3, правила, статьи")
    func kindAndSource() {
        var article = Self.record("Статья", format: .html, source: "https://example.com/a")
        article.isArticle = true
        var catalog = Self.record("Из каталога")
        catalog.origin = .catalog
        var chapter = Self.record("Глава", format: .cbz)
        chapter.origin = .rules
        let books = [
            Self.record("Роман"), Self.record("Манга", format: .cbz), Self.record("Аудио", format: .audio),
            article, Self.record("Фик", source: "https://archiveofourown.org/works/1"),
            Self.record("Фикбук", source: "https://ficbook.net/readfic/2"), catalog, chapter,
            Self.record("Самиздат", source: "https://samlib.ru/x.shtml"),
        ]
        func kind(_ kind: SmartCollection.Kind) -> Set<String> { Self.titles(SmartCollection(name: "", rules: [.kind(kind)]), books) }
        func source(_ source: BookSource) -> Set<String> { Self.titles(SmartCollection(name: "", rules: [.source(source)]), books) }
        #expect(kind(.comic) == ["Манга", "Глава"])
        #expect(kind(.audio) == ["Аудио"])
        #expect(kind(.article) == ["Статья"])
        #expect(kind(.fanfic) == ["Фик", "Фикбук"])
        #expect(kind(.book) == ["Роман", "Из каталога", "Самиздат"])
        #expect(source(.file) == ["Роман", "Манга", "Аудио"])
        #expect(source(.catalog) == ["Из каталога"])
        #expect(source(.rules) == ["Глава"])
        #expect(source(.ao3) == ["Фик"])
        #expect(source(.ficbook) == ["Фикбук"])
        #expect(source(.article) == ["Статья"])
        #expect(source(.link) == ["Самиздат"])
    }

    @Test("Прогресс, давность, размер, iCloud, тег, коллекция")
    func plainConditions() {
        var finished = Self.record("Дочитана", size: 80_000_000, progress: 0.3, openedDaysAgo: 1)
        finished.finishedAt = Self.now
        finished.tags = ["Фантастика", "Космос"]
        var offloaded = Self.record("В облаке", size: 3_000_000, progress: 0.7, addedDaysAgo: 2, openedDaysAgo: 40)
        offloaded.offloadedAt = Self.now
        let fresh = Self.record("Новая", size: 500_000, addedDaysAgo: 3)
        let books = [finished, offloaded, fresh]

        #expect(Self.titles(SmartCollection(name: "", rules: [.progressBelow(50)]), books) == ["Новая"])
        #expect(Self.titles(SmartCollection(name: "", rules: [.progressAbove(50)]), books) == ["Дочитана", "В облаке"])
        #expect(Self.titles(SmartCollection(name: "", rules: [.notOpenedFor(days: 30)]), books) == ["В облаке", "Новая"])
        #expect(Self.titles(SmartCollection(name: "", rules: [.addedWithin(days: 7)]), books) == ["В облаке", "Новая"])
        #expect(Self.titles(SmartCollection(name: "", rules: [.fileSizeAbove(megabytes: 50)]), books) == ["Дочитана"])
        #expect(Self.titles(SmartCollection(name: "", rules: [.fileSizeBelow(megabytes: 1)]), books) == ["Новая"])
        #expect(Self.titles(SmartCollection(name: "", rules: [.offloaded]), books) == ["В облаке"])
        #expect(Self.titles(SmartCollection(name: "", rules: [.tag("косм")]), books) == ["Дочитана"])
        #expect(Self.titles(SmartCollection(name: "", rules: [.tag(" ")]), books).isEmpty)

        let shelf = BookCollection(name: "Отпуск 2026", bookIDs: [fresh.id])
        let context = SmartShelfContext(collections: [shelf])
        #expect(Self.titles(SmartCollection(name: "", rules: [.collection("отпуск")]), books, context: context) == ["Новая"])
        #expect(Self.titles(SmartCollection(name: "", rules: [.collection("отпуск")]), books).isEmpty)
    }

    @Test("Цитаты, обновления и слова в тексте — из сведений; пока их нет, книга не подходит")
    func contextConditions() {
        let a = Self.record("А"), b = Self.record("Б")
        let quotes = SmartCollection(name: "", rules: [.hasQuotes])
        let updates = SmartCollection(name: "", rules: [.hasUpdate])
        let text = SmartCollection(name: "", rules: [.fullText(" кит ")])
        #expect(Self.titles(quotes, [a, b]).isEmpty)
        #expect(Self.titles(text, [a, b]).isEmpty)
        let context = SmartShelfContext(quoted: [a.id], updated: [b.id], fullText: ["кит": [b.id]])
        #expect(Self.titles(quotes, [a, b], context: context) == ["А"])
        #expect(Self.titles(updates, [a, b], context: context) == ["Б"])
        #expect(Self.titles(text, [a, b], context: context) == ["Б"])
        #expect(text.fullTextQueries == ["кит"])
        #expect(quotes.needsQuotes && !text.needsQuotes)
    }

    @Test("Сколько осталось читать: аудио по длительности, начатая — по своим сессиям, иначе по размеру и темпу")
    func readingTime() {
        var audio = Self.record("Аудио", format: .audio, progress: 0.5)
        audio.audioDuration = 3 * 3600
        let started = Self.record("Начатая", size: 50_000_000, progress: 0.5)
        let short = Self.record("Рассказ", format: .fb2, size: 200_000)
        let long = Self.record("Толстая", format: .fb2, size: 5_000_000)
        let scan = Self.record("Скан", format: .pdf, size: 100_000)
        // Половина «Начатой» за час: осталась ещё половина — час.
        let session = ReadingSession(
            bookID: started.id, startedAt: Self.now, endedAt: Self.now, activeSeconds: 3600, pagesForward: 100,
            charactersRead: 60_000, startProgression: 0, endProgression: 0.5
        )
        let profile = ReadingProfile(sessions: [session])
        #expect(profile.hoursLeft(audio) == 1.5)
        #expect(abs((profile.hoursLeft(started) ?? 0) - 1) < 0.001)
        #expect(profile.hoursLeft(scan) == nil)
        // Темп из сессии: 60 000 знаков в час. Рассказ ~90 000 знаков — полтора часа.
        #expect(abs((profile.hoursLeft(short) ?? 0) - 1.5) < 0.01)

        let shelf = Self.preset("Короткие")
        let context = SmartShelfContext(reading: profile)
        #expect(Self.titles(shelf, [audio, started, short, long, scan], context: context) == ["Аудио", "Начатая", "Рассказ"])
        // Без своего темпа — тысяча знаков в минуту.
        #expect(Self.titles(shelf, [short, long]) == ["Рассказ"])
    }

    @Test("Шаблоны ADR-082")
    func presets() {
        let abandoned = Self.record("Брошенная", progress: 0.4, openedDaysAgo: 45)
        let recent = Self.record("Читаю", progress: 0.4, openedDaysAgo: 2)
        let fic = Self.record("Фанфик", progress: 0.2, openedDaysAgo: 1, source: "https://archiveofourown.org/works/7")
        let doneFic = Self.record("Дочитанный фанфик", progress: 1, source: "https://ficbook.net/readfic/1")
        let comic = Self.record("Комикс", format: .cbz, addedDaysAgo: 3)
        let comicNew = Self.record("Комикс с главами", format: .cbr)
        let books = [abandoned, recent, fic, doneFic, comic, comicNew]
        let context = SmartShelfContext(updated: [comicNew.id, fic.id])

        #expect(Self.titles(Self.preset("Брошенные"), books, context: context) == ["Брошенная"])
        #expect(Self.titles(Self.preset("Фанфики в процессе"), books, context: context) == ["Фанфик"])
        #expect(Self.titles(Self.preset("Комиксы с новыми главами"), books, context: context) == ["Комикс с главами"])
        #expect(Self.titles(Self.preset("Добавлено за неделю"), books, context: context) == ["Комикс"])
        #expect(Self.preset("Добавлено за неделю").sort == .added)
    }

    @Test("Свой порядок полки сильнее порядка на полке")
    func ownSort() {
        let books = [Self.record("Б", addedDaysAgo: 1), Self.record("А", addedDaysAgo: 5), Self.record("В", addedDaysAgo: 3)]
        var shelf = SmartCollection(name: "Все", rules: [.addedWithin(days: 30)])
        #expect(Shelf.arrange(books, sort: .title, filter: .smart(shelf.id), smart: [shelf], now: Self.now).map(\.title) == ["А", "Б", "В"])
        shelf.sort = .added
        #expect(Shelf.arrange(books, sort: .title, filter: .smart(shelf.id), smart: [shelf], now: Self.now).map(\.title) == ["Б", "В", "А"])
        #expect(shelf.books(books, sort: .title, now: Self.now, context: SmartShelfContext()).map(\.title) == ["Б", "В", "А"])
    }

    @Test("Старый файл читается, незнакомое условие и порядок из будущей версии пропускаются")
    func lenientDecoding() throws {
        let old = #"[{"id":"0B1D7C4E-8E2A-4F7B-9A0D-3C1B2A4D5E6F","name":"Забытые","rules":[{"status":{"_0":"reading"}},{"notOpenedFor":{"days":180}}],"matchAll":true}]"#
        let decoded = try JSONDecoder().decode([SmartCollection].self, from: Data(old.utf8))
        #expect(decoded.first?.rules == [.status(.reading), .notOpenedFor(days: 180)])
        #expect(decoded.first?.icon == nil && decoded.first?.updatedAt == nil)

        let future = #"[{"id":"0B1D7C4E-8E2A-4F7B-9A0D-3C1B2A4D5E6F","name":"Будущее","rules":[{"moonPhase":{"_0":"full"}},{"hasQuotes":{}}],"matchAll":false,"sort":"byMood"}]"#
        let lenient = try JSONDecoder().decode([SmartCollection].self, from: Data(future.utf8))
        #expect(lenient.first?.rules == [.hasQuotes])
        #expect(lenient.first?.sort == nil)

        let shelf = SmartCollection(name: "Всё сразу", icon: "bolt", rules: [.kind(.comic), .readingTimeBelow(hours: 2), .fullText("кит")],
                                    matchAll: false, sort: .progress, createdAt: Self.now, updatedAt: Self.now)
        #expect(try JSONDecoder().decode(SmartCollection.self, from: JSONEncoder().encode(shelf)) == shelf)
    }

    @Test("Хранилище: отметки правки при сохранении, метка при удалении")
    func store() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("smart-shelf-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LibraryStore(root: root)
        let first = try await store.saveSmartCollection(SmartCollection(name: "Один", rules: [.hasQuotes]), at: Self.now)
        #expect(first.createdAt == Self.now && first.updatedAt == Self.now)
        var edited = first
        edited.name = "Один+"
        let later = Self.now.addingTimeInterval(60)
        try await store.saveSmartCollection(edited, at: later)
        try await store.saveSmartCollection(SmartCollection(name: "Два", rules: [.offloaded]), at: later)
        let list = await store.smartCollections()
        #expect(list.map(\.name) == ["Один+", "Два"])
        #expect(list[0].createdAt == Self.now && list[0].updatedAt == later)

        try await store.deleteSmartCollection(first.id, at: later)
        #expect(await store.smartCollections().map(\.name) == ["Два"])
        #expect(await store.deletedSmartCollections()[first.id] != nil)
    }

    @Test("Слияние как у коллекций: по id, свежая правка, метки удаления, порядок по созданию")
    func merge() {
        let t0 = Self.now, t1 = Self.now.addingTimeInterval(10), t2 = Self.now.addingTimeInterval(20)
        let a = SmartCollection(name: "А", rules: [.hasQuotes], createdAt: t1, updatedAt: t1)
        var aEdited = a
        aEdited.name = "А на Mac"
        aEdited.updatedAt = t2
        let b = SmartCollection(name: "Б", rules: [.offloaded], createdAt: t0, updatedAt: t0)
        let c = SmartCollection(name: "В", rules: [.hasUpdate], createdAt: t0, updatedAt: t0)
        let phone = LibrarySyncState(deviceID: "phone", deviceName: "iPhone", collections: [], deleted: [:],
                                     smartShelves: [a, b, c], smartShelvesDeleted: [:])
        let mac = LibrarySyncState(deviceID: "mac", deviceName: "Mac", collections: [], deleted: [:],
                                   smartShelves: [aEdited], smartShelvesDeleted: [c.id: t1])
        let old = LibrarySyncState(deviceID: "ipad", deviceName: "iPad", collections: [], deleted: [:])
        let merged = SyncMerge.smartShelves([phone, mac, old])
        #expect(merged.shelves.map(\.name) == ["Б", "А на Mac"])
        #expect(merged.deleted == [c.id: t1])
        #expect(SyncMerge.smartShelves([mac, phone]).shelves == merged.shelves, "порядок копий не важен")

        // Правка позже удаления — полка возвращается.
        var revived = c
        revived.updatedAt = t2
        let back = SyncMerge.smartShelves([mac, LibrarySyncState(deviceID: "x", deviceName: "x", collections: [], deleted: [:],
                                                                 smartShelves: [revived])])
        #expect(back.shelves.map(\.name).contains("В"))
    }

    @Test("Синхронизация: полка переезжает на другое устройство, удаление — тоже")
    func sync() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("smart-sync-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let transport = FolderSyncTransport(root: base.appendingPathComponent("shared"))
        let phone = LibraryStore(root: base.appendingPathComponent("phone"))
        let mac = LibraryStore(root: base.appendingPathComponent("mac"))
        let phoneEngine = SyncEngine(store: phone, transport: transport, device: SyncDevice(id: "phone", name: "iPhone"))
        let macEngine = SyncEngine(store: mac, transport: transport, device: SyncDevice(id: "mac", name: "Mac"))

        // Отметки в общей папке — с точностью до секунды: правка заметно раньше удаления.
        let shelf = try await phone.saveSmartCollection(Self.preset("Брошенные"), at: Date().addingTimeInterval(-10))
        try await phoneEngine.syncCollections()
        #expect(try await macEngine.syncCollections())
        #expect(await mac.smartCollections().map(\.rules) == [shelf.rules])
        #expect(try await macEngine.syncCollections() == false, "второй проход — без изменений")

        try await mac.deleteSmartCollection(shelf.id)
        try await macEngine.syncCollections()
        try await phoneEngine.syncCollections()
        #expect(await phone.smartCollections().isEmpty)
        #expect(try await phoneEngine.syncCollections() == false)
    }

    @Test("«Статьи» с постоянным id: созданная на двух устройствах — одна")
    func articlesID() {
        let phone = LibrarySyncState(deviceID: "phone", deviceName: "iPhone", collections: [], deleted: [:],
                                     smartShelves: [SmartCollection.articles])
        let mac = LibrarySyncState(deviceID: "mac", deviceName: "Mac", collections: [], deleted: [:],
                                   smartShelves: [SmartCollection.articles])
        #expect(SyncMerge.smartShelves([phone, mac]).shelves.count == 1)
    }
}
