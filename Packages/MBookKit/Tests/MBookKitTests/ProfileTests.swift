import Foundation
import MBookDomain
import Testing
@testable import MBookLibrary
@testable import MBookOPDS
@testable import MBookSync
import MBookTypeset
@testable import MBookUpdates

@Suite("Профиль: каталоги, источники, подписки, пресеты")
struct ProfileTests {
    static let t0 = Date(timeIntervalSince1970: 1_790_000_000)
    static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Moscow")!
        return calendar
    }()

    static func rule(_ id: String, title: String) throws -> RuleSource {
        let json = #"{"id":"\#(id)","title":"\#(title)","baseURL":"https://\#(id).example/","series":{"title":"h1"},"chapter":{"pages":"img@src"}}"#
        return try RuleSource.decode(Data(json.utf8))
    }

    static func catalog(_ id: UUID = UUID(), _ title: String, url: String = "https://opds.example/", user: String? = nil, at date: Date) -> OPDSCatalog {
        var catalog = OPDSCatalog(id: id, title: title, url: URL(string: url)!, username: user, addedAt: t0)
        catalog.modifiedAt = date
        return catalog
    }

    /// Три копии с пересечениями, правками и удалениями.
    static func states() throws -> [ProfileState] {
        let shared = UUID(), gone = UUID(), preset = UUID()
        var a = ProfileState(deviceID: "a", deviceName: "iPhone")
        a.catalogs = [catalog(shared, "Calibre", at: t0), catalog(gone, "Старый", url: "https://old.example/", at: t0)]
        a.ruleSources = [SyncedRuleSource(source: try rule("comx", title: "Com-X"), modifiedAt: t0)]
        a.presets = [ReaderPreset(id: preset, name: "Ночь", settings: ReaderSettings(fontSize: 22), modifiedAt: t0)]
        a.streamPlaces = [StreamPlace(source: "s", url: "https://c.example/1", page: 3, updatedAt: t0)]
        a.marks = [:]
        a.digest = QuoteDigest.History(states: [UUID(): .init(lastShown: "2026-10-01", timesShown: 1)], days: ["2026-10-01": []])

        var b = ProfileState(deviceID: "b", deviceName: "Mac")
        b.catalogs = [catalog(shared, "Calibre дома", at: t0 + 60)]
        b.catalogsDeleted = [gone: t0 + 30]
        b.ruleSources = [SyncedRuleSource(source: try rule("comx", title: "Com-X (зеркало)"), modifiedAt: t0 + 10)]
        b.presets = [ReaderPreset(id: preset, name: "Ночь", settings: ReaderSettings(fontSize: 24), modifiedAt: t0 + 5)]
        b.streamPlaces = [StreamPlace(source: "s", url: "https://c.example/1", page: 7, updatedAt: t0 + 100)]

        var c = ProfileState(deviceID: "c", deviceName: "iPad")
        c.catalogs = [catalog(UUID(), "Флибуста", url: "https://flibusta.example/opds", at: t0 + 1)]
        c.presets = [ReaderPreset(name: "Крупно", settings: ReaderSettings(fontSize: 30), modifiedAt: t0)]
        c.presetsDeleted = [preset: t0 + 1]
        c.streamPlaces = [StreamPlace(source: "s", url: "https://c.example/2", page: 2, fraction: 0.4, updatedAt: t0)]
        return [a, b, c]
    }

    static func merged(_ states: [ProfileState]) -> ProfileState {
        ProfileMerge.merged(states, deviceID: "x", deviceName: "X")
    }

    @Test("Слияние коммутативно, ассоциативно и идемпотентно")
    func mergeLaws() throws {
        let states = try Self.states()
        let (a, b, c) = (states[0], states[1], states[2])
        let all = Self.merged([a, b, c])
        #expect(Self.merged([c, a, b]) == all)
        #expect(Self.merged([b, c, a]) == all)
        #expect(Self.merged([Self.merged([a, b]), c]) == all)
        #expect(Self.merged([a, Self.merged([b, c])]) == all)
        #expect(Self.merged([all, all]) == all)
        #expect(Self.merged([all, a]) == all, "старая копия ничего не возвращает")

        #expect(all.catalogs.first { $0.title.hasPrefix("Calibre") }?.title == "Calibre дома", "свежая правка побеждает")
        #expect(all.ruleSources.map(\.source.title) == ["Com-X (зеркало)"])
        #expect(all.streamPlaces.first { $0.url == "https://c.example/1" }?.page == 7, "позднее место побеждает")
        #expect(all.streamPlaces.count == 2)
    }

    @Test("Удалённое не воскресает, правка после удаления — оставляет")
    func tombstones() throws {
        let all = Self.merged(try Self.states())
        #expect(!all.catalogs.contains { $0.title == "Старый" }, "удалённый на Mac каталог вернулся с iPhone")
        #expect(all.catalogsDeleted.count == 1)
        // Пресет «Ночь» правили на Mac в t0+5, а удалили на iPad в t0+1 — правка новее.
        #expect(all.presets.map(\.name).sorted() == ["Крупно", "Ночь"])
        #expect(all.presets.first { $0.name == "Ночь" }?.settings.fontSize == 24)

        var late = ProfileState(deviceID: "d", deviceName: "Mac 2")
        late.presetsDeleted = [all.presets.first { $0.name == "Ночь" }!.id: Self.t0 + 600]
        #expect(!Self.merged([all, late]).presets.contains { $0.name == "Ночь" })
    }

    @Test("Один каталог, добавленный на двух устройствах, — один; подписки — на оставшийся")
    func duplicates() {
        let first = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        let second = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
        var a = ProfileState(deviceID: "a", deviceName: "iPhone")
        a.catalogs = [Self.catalog(second, "Calibre", url: "https://Calibre.example:443/opds#x", user: "max", at: Self.t0)]
        let subscription = SyncedSubscription(id: UUID(), catalogID: second, url: URL(string: "https://calibre.example/opds/new")!,
                                              title: "Новинки", modifiedAt: Self.t0)
        a.subscriptions = [subscription]
        a.marks = [subscription.id.uuidString: SubscriptionMarks(seen: ["urn:1": Self.t0])]
        var b = ProfileState(deviceID: "b", deviceName: "Mac")
        b.catalogs = [Self.catalog(first, "Calibre", url: "https://calibre.example/opds", user: "max", at: Self.t0 + 5)]
        let merged = Self.merged([a, b])
        #expect(merged.catalogs.map(\.id) == [first])
        #expect(merged.subscriptions.map(\.catalogID) == [first])
        #expect(merged.marks[subscription.id.uuidString]?.seen["urn:1"] != nil)
        #expect(Self.merged([b, a]) == merged)
    }

    @Test("Канонический адрес потока: регистр хоста, порт по умолчанию, фрагмент")
    func streamKeys() {
        #expect(StreamPlace.canonical("HTTPS://Comics.Example:443/c/1#mbook-page={pageNumber}") == "https://comics.example/c/1")
        #expect(StreamPlace.canonical("http://example.org:80/") == "http://example.org/")
        #expect(StreamPlace.canonical("https://x.example/c/1/") == ChapterReadMarks.canonical("https://x.example/c/1"), "ключ — как у прочитанных глав")
        #expect(StreamPlace.canonical("https://example.org/opds/stream/{pageNumber}?w={maxWidth}")
                == "https://example.org/opds/stream/{pageNumber}?w={maxWidth}", "шаблон PSE разбирается строкой")
        // Один адрес у двух источников — два разных места.
        let a = StreamPlace(source: "catalog-1", url: "https://x.example/1", page: 1, updatedAt: Self.t0)
        let b = StreamPlace(source: "rules-x", url: "https://x.example/1", page: 9, updatedAt: Self.t0 + 1)
        var left = ProfileState(deviceID: "a", deviceName: "a")
        left.streamPlaces = [a]
        var right = ProfileState(deviceID: "b", deviceName: "b")
        right.streamPlaces = [b]
        #expect(Self.merged([left, right]).streamPlaces.count == 2)
    }

    @Test("Место в потоковом комиксе: хранилище и чтение после перезапуска")
    func streamStore() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("places-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = StreamPlaceStore(root: root)
        let url = StreamPlace.canonical("https://pse.example/stream/{pageNumber}")
        await store.setPage(4, source: "cat", url: url, at: Self.t0)
        await store.setPage(7, fraction: 0.25, source: "rules:x", url: "https://r.example/ch/2", at: Self.t0)
        let reopened = StreamPlaceStore(root: root)
        #expect(await reopened.place(source: "cat", url: url)?.page == 4)
        #expect(await reopened.place(source: "rules:x", url: "https://r.example/ch/2")?.fraction == 0.25, "доля ленты (ADR-076)")
    }

    // MARK: - Пароли

    @Test("Пароля каталога нет ни в копии профиля, ни в файле; на другом устройстве каталог ждёт пароля")
    func noPasswords() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("profile-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let keychain = KeychainStore(service: "MBook.Tests.\(UUID().uuidString)")
        let otherKeychain = KeychainStore(service: "MBook.Tests.\(UUID().uuidString)")
        let phone = ProfileStores(root: root.appendingPathComponent("phone"), library: LibraryStore(root: root.appendingPathComponent("phone")),
                                  keychain: keychain)
        let mac = ProfileStores(root: root.appendingPathComponent("mac"), library: LibraryStore(root: root.appendingPathComponent("mac")),
                                keychain: otherKeychain)
        let secret = "очень-секретный-пароль-\(UUID().uuidString)"
        let catalog = OPDSCatalog(title: "Calibre", url: URL(string: "https://calibre.example/opds")!, username: "max")
        // Связка ключей в тестовом процессе может быть недоступна — тогда пароль просто
        // не сохранится, а проверка файла всё равно в силе.
        let stored = (try? await phone.catalogs.save(catalog, password: secret)) != nil
        if !stored { try await phone.catalogs.save(catalog, password: nil) }
        defer { keychain.delete(account: catalog.id.uuidString) }

        let device = SyncDevice(id: "phone", name: "iPhone")
        let copy = try await phone.snapshot(device: device).encoded()
        #expect(!String(decoding: copy, as: UTF8.self).contains(secret))
        let file = try await ProfileArchive.export(phone, device: device)
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        #expect(!String(decoding: try Data(contentsOf: file), as: UTF8.self).contains(secret))

        let summary = try await ProfileArchive.importFile(file, into: mac, device: SyncDevice(id: "mac", name: "Mac"))
        #expect(summary.catalogs == 1)
        #expect(summary.needPassword == 1)
        let arrived = try #require(await mac.catalogs.catalogs().first)
        #expect(arrived.username == "max")
        #expect(await mac.catalogs.needsPassword(arrived))
        #expect(await mac.catalogs.credentials(for: arrived) == nil)
    }

    // MARK: - Словарик

    @Test("Повторения с двух устройств не теряются: расписание собирается из журнала")
    func spacedRepetitionMerge() {
        let cal = Self.calendar
        let day = 86_400.0
        var start = ReviewCard()
        start = start.reviewed(.remembered, at: Self.t0, calendar: cal) // интервал 1
        // iPhone: на следующий день «помню» (интервал 6). Mac, ещё не зная об этом,
        // через неделю «не помню».
        let phone = start.reviewed(.remembered, at: Self.t0 + day, calendar: cal)
        let mac = start.reviewed(.forgot, at: Self.t0 + 7 * day, calendar: cal)
        let merged = ReviewCard.merged(phone, mac, calendar: cal)
        #expect(merged == ReviewCard.merged(mac, phone, calendar: cal))
        #expect(merged.log?.count == 3, "все три повторения в журнале")
        #expect(merged.lapses == 1, "забывание с Mac учтено")
        #expect(merged.repetitions == 0)
        #expect(merged.lastReviewedAt == Self.t0 + 7 * day)
        // Ровно то, что было бы на одном устройстве.
        let serial = start.reviewed(.remembered, at: Self.t0 + day, calendar: cal).reviewed(.forgot, at: Self.t0 + 7 * day, calendar: cal)
        #expect((merged.repetitions, merged.interval, merged.ease, merged.due, merged.lapses)
                == (serial.repetitions, serial.interval, serial.ease, serial.due, serial.lapses))
        #expect(ReviewCard.merged(merged, merged, calendar: cal) == merged)
        #expect(ReviewCard.merged(ReviewCard.merged(merged, phone, calendar: cal), mac, calendar: cal) == merged)

        // Одно и то же «помню» на двух устройствах в один день — один шаг, а не два.
        let twinA = start.reviewed(.remembered, at: Self.t0 + day, calendar: cal)
        let twinB = start.reviewed(.remembered, at: Self.t0 + day + 3600, calendar: cal)
        let twins = ReviewCard.merged(twinA, twinB, calendar: cal)
        #expect(twins.repetitions == 2)
        #expect(twins.interval == 6)
    }

    @Test("Карточка старой версии без журнала — начало, от которого считаются новые повторения")
    func legacyCard() {
        let cal = Self.calendar
        let day = 86_400.0
        // Карточка до журнала: три повторения, интервал 15.
        let legacy = ReviewCard(repetitions: 3, interval: 15, ease: 2.5, due: Self.t0 + 15 * day, lapses: 0, lastReviewedAt: Self.t0)
        let updated = legacy.reviewed(.remembered, at: Self.t0 + 16 * day, calendar: cal)
        #expect(updated.base == legacy.snapshot)
        let merged = ReviewCard.merged(legacy, updated, calendar: cal)
        #expect(merged == ReviewCard.merged(updated, legacy, calendar: cal))
        #expect(merged.repetitions == 4)
        #expect(merged.interval == updated.interval)
        // Две старые копии без журнала — побеждает та, где повторяли позже, как раньше.
        let older = ReviewCard(repetitions: 1, interval: 1, due: Self.t0, lastReviewedAt: Self.t0 - 10 * day)
        #expect(ReviewCard.merged(legacy, older, calendar: cal) == legacy)
    }

    @Test("Правка перевода на Mac не стирает повторение на iPhone")
    func translationKeepsSchedule() {
        let id = UUID()
        var word = VocabularyWord(id: id, term: "serendipity", context: "…", spineIndex: 0, characterOffset: 0, createdAt: Self.t0)
        var phone = word
        phone.review(.remembered, at: Self.t0 + 100, calendar: Self.calendar)
        word.translation = "счастливая случайность"
        word.modifiedAt = Self.t0 + 200
        let merged = BookAnnotations.merged(BookAnnotations(words: [phone]), BookAnnotations(words: [word]))
        let result = merged.words[0]
        #expect(result.translation == "счастливая случайность")
        #expect(result.card.repetitions == 1, "повторение с iPhone на месте")
        #expect(BookAnnotations.merged(BookAnnotations(words: [word]), BookAnnotations(words: [phone])) == merged)
    }

    @Test("Подборка дня: показы — максимум, «никогда» — у поздней правки, день — один на всех")
    func digestMerge() {
        let quote = UUID(), other = UUID()
        var a = QuoteDigest.History()
        a.record([quote, other], day: "2026-10-01")
        a.setFrequency(.never, for: other, at: Self.t0 + 10)
        var b = QuoteDigest.History()
        b.record([other], day: "2026-10-01")
        b.record([quote], day: "2026-10-09")
        b.setFrequency(.less, for: other, at: Self.t0)
        let merged = QuoteDigest.History.merged(a, b)
        #expect(merged == QuoteDigest.History.merged(b, a))
        #expect(QuoteDigest.History.merged(merged, merged) == merged)
        #expect(merged.states[quote]?.lastShown == "2026-10-09")
        #expect(merged.states[quote]?.timesShown == 1)
        #expect(merged.frequency(of: other) == .never)
        #expect(merged.days["2026-10-01"] != nil)
    }

    // MARK: - Отметки подписок

    @Test("О чём уведомило одно устройство, другое не уведомляет; виденное снимает «новое»")
    func notificationMarks() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("marks-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID()
        let phone = SubscriptionMarksStore(root: root.appendingPathComponent("phone"))
        let mac = SubscriptionMarksStore(root: root.appendingPathComponent("mac"))
        #expect(await phone.unannounced(["urn:1", "urn:2"], subscription: id, at: Self.t0) == ["urn:1", "urn:2"])
        // Отметки iPhone приехали на Mac.
        let merged = SubscriptionMarks.merged(await mac.marks(id), await phone.marks(id))
        try await mac.replace([id.uuidString: merged])
        #expect(await mac.unannounced(["urn:1", "urn:2", "urn:3"], subscription: id, at: Self.t0 + 60) == ["urn:3"])

        var subscription = FeedSubscription(id: id, catalogID: UUID(), url: URL(string: "https://x.example/new")!, title: "Новинки", knownIDs: [])
        subscription.newEntries = [.init(id: "urn:1", title: "Один"), .init(id: "urn:2", title: "Два")]
        subscription.markSeen(["urn:1"])
        #expect(subscription.newEntries.map(\.id) == ["urn:2"])
        #expect(subscription.knownIDs == ["urn:1"])
    }

    // MARK: - Через папку и файлом

    @Test("Профиль переезжает через общую папку; повторный проход ничего не меняет")
    func folderSync() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("profile-sync-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = FolderSyncTransport(root: root.appendingPathComponent("drive"))
        func device(_ name: String) -> (LibraryStore, ProfileStores, SyncEngine) {
            let library = LibraryStore(root: root.appendingPathComponent(name))
            let stores = ProfileStores(root: root.appendingPathComponent(name), library: library,
                                       keychain: KeychainStore(service: "MBook.Tests.\(UUID().uuidString)"))
            return (library, stores, SyncEngine(store: library, transport: folder, device: SyncDevice(id: name, name: name), profile: stores))
        }
        let (_, phone, phoneEngine) = device("phone")
        let (_, mac, macEngine) = device("mac")

        try await phone.catalogs.save(OPDSCatalog(title: "Gutenberg", url: URL(string: "https://www.gutenberg.org/ebooks.opds/")!), password: nil)
        try await phone.ruleSources.save(try Self.rule("comx", title: "Com-X"))
        try await phone.presets.save(ReaderPreset(name: "Ночь", settings: ReaderSettings(fontSize: 23)))
        await phone.places.setPage(5, source: "cat", url: "https://pse.example/s", at: Self.t0)
        let catalogID = try #require(await phone.catalogs.catalogs().first?.id)
        try await phone.subscriptions.save(FeedSubscription(catalogID: catalogID, url: URL(string: "https://www.gutenberg.org/new")!,
                                                            title: "Новинки", knownIDs: ["urn:old"]))
        try await phone.articleFeeds.save(ArticleFeed(url: URL(string: "https://blog.example/feed")!, title: "Блог"))

        _ = try await phoneEngine.syncProfile()
        let summary = try await macEngine.syncProfile()
        #expect(summary.catalogs == 1)
        #expect(summary.ruleSources == 1)
        #expect(summary.presets == 1)
        #expect(summary.subscriptions == 1)
        #expect(summary.feeds == 1)
        #expect(await mac.places.place(source: "cat", url: "https://pse.example/s")?.page == 5)
        #expect(await mac.subscriptions.all().first?.knownIDs == ["urn:old"], "виденное на iPhone — не новое и на Mac")
        #expect(await mac.ruleSources.sources().map(\.title) == ["Com-X"])

        #expect(try await macEngine.syncProfile().changed == false, "второй проход — без изменений")
        #expect(try await phoneEngine.syncProfile().changed == false)

        // Удалили на Mac — пропадает на iPhone и не возвращается.
        try await mac.ruleSources.delete(id: "comx")
        _ = try await macEngine.syncProfile()
        _ = try await phoneEngine.syncProfile()
        #expect(await phone.ruleSources.sources().isEmpty)
        _ = try await macEngine.syncProfile()
        #expect(await mac.ruleSources.sources().isEmpty)
    }

    @Test("Источники комиксов (ADR-075): прочитанные главы, серии с отметками и набор правил без потери своих правок")
    func comicSourceState() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("profile-075-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = FolderSyncTransport(root: root.appendingPathComponent("drive"))
        func device(_ name: String) -> (ProfileStores, SyncEngine) {
            let library = LibraryStore(root: root.appendingPathComponent(name))
            let stores = ProfileStores(root: root.appendingPathComponent(name), library: library,
                                       keychain: KeychainStore(service: "MBook.Tests.\(UUID().uuidString)"))
            return (stores, SyncEngine(store: library, transport: folder, device: SyncDevice(id: name, name: name), profile: stores))
        }
        let (phone, phoneEngine) = device("phone")
        let (mac, macEngine) = device("mac")

        // Прочитанные главы: на iPhone дочитали первую, на Mac — позже открыли вторую.
        let source = ChapterReadMarks.ruleSource("example")
        await phone.chapterReads.record(source: source, chapter: "https://x.example/c/1", page: 9, pageCount: 10, at: Self.t0)
        await mac.chapterReads.record(source: source, chapter: "https://x.example/c/2", page: 2, pageCount: 10, at: Self.t0 + 60)

        // Серия: подписались на iPhone, о новой главе iPhone уже уведомил.
        let chapters = [RuleSourceChapter(title: "1", url: URL(string: "https://x.example/c/1")!)]
        let series = RuleSeriesSubscription(sourceID: "example", seriesURL: URL(string: "https://x.example/s")!, title: "Серия",
                                            chapters: chapters)
        try await phone.seriesSubscriptions.save(series)
        _ = await phone.marks.unannounced(["https://x.example/c/2"], subscription: series.id)

        // Набор правил: источник взят из набора, на Mac его правили.
        let v1 = RuleExchangeTests.rules(version: 1)
        var set = RuleSubscription(url: URL(string: "https://rules.example/set.json")!, title: "Набор")
        _ = set.absorb(RuleExchangeTests.package([v1]), local: [])
        try await phone.ruleSources.save(v1, at: Self.t0)
        try await phone.ruleSubscriptions.save(set)

        _ = try await phoneEngine.syncProfile()
        _ = try await macEngine.syncProfile()
        _ = try await phoneEngine.syncProfile()

        let macReads = await mac.chapterReads.marks(source: source)
        #expect(macReads[ChapterReadMarks.canonical("https://x.example/c/1")]?.finished == true)
        #expect(await phone.chapterReads.marks(source: source).count == 2)
        let macSeries = try #require(await mac.seriesSubscriptions.all().first)
        #expect(macSeries.knownChapters.contains(ChapterReadMarks.canonical("https://x.example/c/1")))
        #expect(await mac.marks.unannounced(["https://x.example/c/2"], subscription: series.id).isEmpty,
                "о главе, о которой уведомил iPhone, Mac молчит")
        let macSet = try #require(await mac.ruleSubscriptions.all().first)
        #expect(macSet.origins["example"]?.fingerprint == v1.fingerprint)

        // Mac правит источник; новая версия набора не перезаписывает правку, а ждёт решения.
        var mine = v1
        mine.requestDelay = 3
        try await mac.ruleSources.save(mine, at: Self.t0 + 600)
        var macCopy = macSet
        let v2 = RuleExchangeTests.rules(version: 2)
        let changes = macCopy.absorb(RuleExchangeTests.package([v2]), local: await mac.ruleSources.sources())
        #expect(changes.save.isEmpty)
        #expect(changes.pending == ["Пример"])
        // А правка приезжает на iPhone — и там набор её тоже не затрёт.
        _ = try await macEngine.syncProfile()
        _ = try await phoneEngine.syncProfile()
        var phoneSet = try #require(await phone.ruleSubscriptions.all().first)
        #expect(await phone.ruleSources.source(id: "example")?.requestDelay == 3)
        #expect(phoneSet.absorb(RuleExchangeTests.package([v2]), local: await phone.ruleSources.sources()).save.isEmpty)
    }

    @Test("Экспорт → импорт: всё переносится, повторный импорт ничего не добавляет, удалённое не воскресает")
    func exportImport() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("profile-file-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let book = CorpusTests.directory.appendingPathComponent("fb2-utf8.fb2")
        let phoneLibrary = LibraryStore(root: root.appendingPathComponent("phone"))
        let macLibrary = LibraryStore(root: root.appendingPathComponent("mac"))
        guard case .imported(let phoneBook) = try await phoneLibrary.importBook(from: book),
              case .imported(let macBook) = try await macLibrary.importBook(from: book) else { throw CocoaError(.fileReadUnknown) }
        let phone = ProfileStores(root: root.appendingPathComponent("phone"), library: phoneLibrary,
                                  keychain: KeychainStore(service: "MBook.Tests.\(UUID().uuidString)"))
        let mac = ProfileStores(root: root.appendingPathComponent("mac"), library: macLibrary,
                                keychain: KeychainStore(service: "MBook.Tests.\(UUID().uuidString)"))

        try await phone.catalogs.save(OPDSCatalog(title: "Gutenberg", url: URL(string: "https://www.gutenberg.org/ebooks.opds/")!), password: nil)
        try await phone.ruleSources.save(try Self.rule("comx", title: "Com-X"))
        try await phone.presets.save(ReaderPreset(name: "Ночь", settings: ReaderSettings(fontSize: 23)))
        try await phoneLibrary.saveWishlistItem(WishlistItem(title: "Мастер и Маргарита", authors: ["Михаил Булгаков"]))
        var word = VocabularyWord(term: "serendipity", context: "…", spineIndex: 0, characterOffset: 0)
        word.review(.remembered, at: Self.t0)
        try await phoneLibrary.save(BookAnnotations(words: [word]), for: phoneBook.id)
        // На Mac уже есть свой пресет — импорт его не затирает.
        try await mac.presets.save(ReaderPreset(name: "Mac", settings: ReaderSettings(fontSize: 17)))

        let file = try await ProfileArchive.export(phone, device: SyncDevice(id: "phone", name: "iPhone"))
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        #expect(file.pathExtension == "mbookprofile")
        let device = SyncDevice(id: "mac", name: "Mac")
        let summary = try await ProfileArchive.importFile(file, into: mac, device: device)
        #expect(summary.catalogs == 1)
        #expect(summary.ruleSources == 1)
        #expect(summary.presets == 1)
        #expect(summary.wishlist == 1)
        #expect(summary.words == 1)
        #expect(!summary.lines.isEmpty)
        #expect(await mac.presets.presets().map(\.name) == ["Mac", "Ночь"])
        let words = await macLibrary.annotations(for: macBook.id).words
        #expect(words.map(\.term) == ["serendipity"])
        #expect(words.first?.card.repetitions == 1, "расписание повторений приехало")

        let again = try await ProfileArchive.importFile(file, into: mac, device: device)
        #expect(again.changed == false, "повторный импорт — ничего нового")
        #expect(again.lines.isEmpty)

        // Удалили на Mac — старый файл каталог не возвращает.
        let catalog = try #require(await mac.catalogs.catalogs().first)
        try await mac.catalogs.delete(catalog)
        _ = try await ProfileArchive.importFile(file, into: mac, device: device)
        #expect(await mac.catalogs.catalogs().isEmpty)
    }

    @Test("Файл профиля из будущей версии и не профиль — понятная ошибка")
    func badFiles() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("profile-bad-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let stores = ProfileStores(root: root, library: LibraryStore(root: root))
        let device = SyncDevice(id: "x", name: "X")
        let junk = root.appendingPathComponent("junk.mbookprofile")
        try Data("не json".utf8).write(to: junk)
        await #expect(throws: ProfileError.self) { try await ProfileArchive.importFile(junk, into: stores, device: device) }
        let future = root.appendingPathComponent("future.mbookprofile")
        try Data(#"{"format": 99, "deviceID": "z", "deviceName": "Z"}"#.utf8).write(to: future)
        await #expect(throws: ProfileError.self) { try await ProfileArchive.importFile(future, into: stores, device: device) }
        // Копия старой версии без разделов читается.
        let minimal = try ProfileState.decode(Data(#"{"deviceID": "z", "deviceName": "Z"}"#.utf8))
        #expect(minimal.catalogs.isEmpty && minimal.digest == nil)
    }
}
