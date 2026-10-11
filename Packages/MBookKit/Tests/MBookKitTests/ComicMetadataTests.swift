import Foundation
import Testing
import MBookDomain
@testable import MBookFormatEPUB
@testable import MBookFormats
@testable import MBookLibrary

/// Подменная сеть для сведений о комиксах: ответ по адресу и (для POST) куску тела,
/// очередь кодов ответа (429, потом 200), заголовки запросов — для проверки токена.
final class ComicStub: URLProtocol, @unchecked Sendable {
    struct Route {
        var url: String
        var bodyContains: String?
        var data: Data
        var statuses: [Int]
        var headers: [String: String]
    }

    nonisolated(unsafe) static var routes: [Route] = []
    nonisolated(unsafe) static var hits: [String: Int] = [:]
    nonisolated(unsafe) static var authorizations: [String] = []
    static let lock = NSLock()

    static func reset() {
        lock.withLock {
            routes = []
            hits = [:]
            authorizations = []
        }
    }

    static func set(_ url: URL, body: String? = nil, _ data: Data, statuses: [Int] = [200], headers: [String: String] = [:]) {
        lock.withLock { routes.append(Route(url: url.absoluteString, bodyContains: body, data: data, statuses: statuses, headers: headers)) }
    }

    static func hitCount(_ url: URL) -> Int { lock.withLock { hits[url.absoluteString] ?? 0 } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url!
        var body = request.httpBody ?? Data()
        if body.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                body.append(buffer, count: count)
            }
            stream.close()
        }
        let text = String(decoding: body, as: UTF8.self)
        let (data, status, headers) = Self.lock.withLock { () -> (Data?, Int, [String: String]) in
            Self.hits[url.absoluteString, default: 0] += 1
            if let authorization = request.value(forHTTPHeaderField: "Authorization") { Self.authorizations.append(authorization) }
            guard let index = Self.routes.firstIndex(where: { $0.url == url.absoluteString && ($0.bodyContains.map(text.contains) ?? true) }) else {
                return (nil, 404, [:])
            }
            var route = Self.routes[index]
            let status = route.statuses.first ?? 200
            if route.statuses.count > 1 { route.statuses.removeFirst() }
            Self.routes[index] = route
            return (route.data, status, route.headers)
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil,
                                       headerFields: ["Content-Type": "application/json"].merging(headers) { $1 })!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data ?? Data())
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@Suite("Сведения о комиксах и манге", .serialized)
struct ComicMetadataTests {
    static func fixture(_ name: String) throws -> Data {
        try Data(contentsOf: MetadataLookupTests.directory.appendingPathComponent(name))
    }

    static func comic(_ title: String, file: String? = nil, format: BookFormat = .cbz, language: String? = nil,
                      rightToLeft: Bool? = nil) -> BookRecord {
        var record = BookRecord(title: title, authors: [], language: language, format: format, fileName: "original.\(format.rawValue)",
                                fileSize: 1, contentHash: UUID().uuidString, hasCover: false)
        record.originalFileName = file
        record.rightToLeft = rightToLeft
        return record
    }

    static func lookup(_ credentials: ComicCredentials = ComicCredentials(metronToken: "tok", comicVineKey: "KEY"),
                       quotas: [String: MetadataClient.Quota]? = nil) -> MetadataLookup {
        MetadataLookup(
            client: MetadataClient(cacheDirectory: nil, protocolClasses: [ComicStub.self], spacing: [:],
                                   fallbackSpacing: .zero, quotas: quotas),
            credentials: credentials
        )
    }

    // MARK: - Разбор имени файла

    @Test("Имя файла: серия, номер, год серии и обложки, том и глава")
    func parseFileNames() {
        let saga = ComicQuery.parse("Saga 012 (2014) (Digital) (Zone-Empire).cbz")
        #expect(saga.series == "Saga")
        #expect(saga.issue == "12")
        #expect(saga.year == 2014)
        #expect(saga.seriesYear == nil)

        let batman = ComicQuery.parse("Batman (2016) 050.cbr")
        #expect(batman.series == "Batman")
        #expect(batman.issue == "50")
        #expect(batman.seriesYear == 2016, "год до номера — год начала серии")

        let manga = ComicQuery.parse("Yotsuba&! Vol.03 Ch.021 [Group].cbz")
        #expect(manga.series == "Yotsuba&!")
        #expect(manga.volume == 3)
        #expect(manga.chapter == 21)
        #expect(manga.issue == nil)

        let russian = ComicQuery.parse("Ван-Пис. Том 3")
        #expect(russian.series == "Ван-Пис")
        #expect(russian.volume == 3)

        #expect(ComicQuery.parse("X-Men 92 001").issue == "1")
        #expect(ComicQuery.parse("X-Men 92 001").series == "X-Men 92")
        #expect(ComicQuery.parse("2000 AD 2251").series == "2000 AD")
        #expect(ComicQuery.parse("2000 AD 2251").issue == "2251")
        #expect(ComicQuery.parse("Saga #12").issue == "12")
        #expect(ComicQuery.parse("The Walking Dead - 100").series == "The Walking Dead")
        #expect(ComicQuery.parse("Berserk v01").volume == 1)
        #expect(ComicQuery.parse("Berserk v01").series == "Berserk")
        #expect(ComicQuery.parse("Hellboy 1.5").issue == "1.5")
    }

    @Test("Запрос по книге: ComicInfo важнее имени файла, манга — по направлению, языку и ComicInfo")
    func queryFromRecord() {
        var info = ComicInfo(xml: "<ComicInfo><Series>Batman</Series><Number>050</Number><Volume>2016</Volume><Year>2018</Year></ComicInfo>")
        let western = ComicQuery(record: Self.comic("Бэтмен 50", file: "batman_50.cbz"), info: info)
        #expect(western.series == "Batman")
        #expect(western.issue == "50")
        #expect(western.seriesYear == 2016, "Volume 2016 у западных — год начала серии")
        #expect(western.year == 2018)
        #expect(!western.isManga)
        #expect(western.text == "Batman #50")

        #expect(ComicQuery(record: Self.comic("Berserk v01", rightToLeft: true)).isManga)
        #expect(ComicQuery(record: Self.comic("Solo Leveling 3", language: "ko")).isManga)
        #expect(ComicQuery(record: Self.comic("よつばと！ 3")).isManga)
        info = ComicInfo(xml: "<ComicInfo><Series>Yotsuba&amp;!</Series><Volume>3</Volume><Manga>Yes</Manga></ComicInfo>")
        let manga = ComicQuery(record: Self.comic("Yotsuba 3"), info: info)
        #expect(manga.isManga, "Manga=Yes — манга, хоть и отзеркаленная")
        #expect(manga.volume == 3)
        #expect(manga.number == 3)
        #expect(manga.text == "Yotsuba&!")

        // Серия и номер из записи (их правили вручную) — когда в имени номера нет.
        var record = Self.comic("Сага")
        record.series = "Saga"
        record.seriesIndex = 7
        #expect(ComicQuery(record: record).text == "Saga #7")
    }

    @Test("Роли участников: Metron, ComicVine, AniList, MangaUpdates")
    func creditRoles() {
        #expect(CreditRole.parse("Writer") == [.writer])
        #expect(CreditRole.parse("artist, colorist, cover") == [.artist, .colorist, .coverArtist])
        #expect(CreditRole.parse("Story & Art") == [.writer, .artist])
        #expect(CreditRole.parse("Story & Art (vols 1-41)") == [.writer, .artist], "часть томов — та же роль")
        #expect(CreditRole.parse("Translator (French)").isEmpty, "переводчик чужого издания не нужен")
        #expect(CreditRole.parse("Touch-up Art & Lettering (English: vols 1-8)").isEmpty)
        #expect(CreditRole.parse("Author") == [.writer])
        #expect(CreditRole.parse("Editor In Chief") == [.editor])
        #expect(CreditRole.parse("Supervisor").isEmpty)
        let line = BookCredit.line([BookCredit(role: .artist, name: "Fiona Staples"), BookCredit(role: .writer, name: "Brian K. Vaughan")])
        #expect(line == "Сценарий: Brian K. Vaughan · Рисунок: Fiona Staples")
    }

    // MARK: - Metron (синтетические ответы по схеме API)

    @Test("Metron: выдача, выпуск с ролями, рейтингом, жанрами серии и ссылками")
    func metronParsing() throws {
        let found = try Metron.parseIssueList(Self.fixture("metron-issue-search-saga-12.json")).items
        #expect(found.count == 1)
        #expect(found[0].title == "Saga #12")
        #expect(found[0].seriesIndex == 12)
        #expect(found[0].seriesYear == 2012)
        #expect(found[0].seriesID == "1960")
        #expect(found[0].year == 2013)

        let details = try Metron.parseIssue(Self.fixture("metron-issue-31046.json"))
        #expect(details.title == "Saga #12: Chapter Twelve")
        #expect(details.authors == ["Brian K. Vaughan", "Fiona Staples"])
        #expect(details.credits.contains(BookCredit(role: .coverArtist, name: "Fiona Staples")))
        #expect(details.credits.contains(BookCredit(role: .letterer, name: "Fonografiks")))
        #expect(details.credits.contains(BookCredit(role: .editor, name: "Eric Stephenson")))
        #expect(details.publisher == "Image")
        #expect(details.ageRating == "Mature")
        #expect(details.tags == ["Science Fiction", "Fantasy"])
        #expect(details.series == SeriesRef(source: .metron, id: "1960", name: "Saga"))
        #expect(details.seriesIndex == 12)
        #expect(details.link.absoluteString == "https://metron.cloud/issue/saga-2012-12/")
        #expect(details.links.map(\.title) == ["ComicVine", "Grand Comics Database"])
        #expect(details.links[0].url.absoluteString == "https://comicvine.gamespot.com/issue/4000-412345/")
    }

    @Test("Уверенность для выпуска: серия и номер, при перезапусках — год")
    func comicPick() throws {
        let batmen = try Metron.parseIssueList(Self.fixture("metron-issue-search-batman-50.json")).items
        var query = ComicQuery.parse("Batman (2016) 050")
        guard case .confident(let picked) = ComicPick.decide(query, candidates: batmen) else {
            Issue.record("год серии в имени — выбор однозначен")
            return
        }
        #expect(picked.remoteID == "3303")

        query = ComicQuery.parse("Batman 050 (2016)")
        guard case .confident(let byCover) = ComicPick.decide(query, candidates: batmen) else {
            Issue.record("год обложки 2016 — выпуск серии 2011-го")
            return
        }
        #expect(byCover.remoteID == "2202")

        guard case .uncertain(let list) = ComicPick.decide(ComicQuery.parse("Batman 050"), candidates: batmen) else {
            Issue.record("три Бэтмена №50 без года — не угадываем")
            return
        }
        #expect(list.count == 3)
        #expect(ComicPick.decide(ComicQuery.parse("Batman 051"), candidates: batmen) != .confident(batmen[0]))
    }

    // MARK: - ComicVine (синтетические ответы, кроме ошибки ключа)

    @Test("ComicVine: серии, выпуски, выпуск с ролями, серия по порядку, ошибки в теле")
    func comicVineParsing() throws {
        let volumes = try ComicVine.parseVolumes(Self.fixture("comicvine-search-saga.json"))
        #expect(volumes.map(\.name) == ["Saga", "Saga of the Swamp Thing"])
        #expect(volumes[0].startYear == 2012)
        #expect(volumes[0].publisher == "Image")

        let issues = try ComicVine.parseIssues(Self.fixture("comicvine-issues-saga-12.json"), volumes: volumes)
        #expect(issues.count == 1)
        #expect(issues[0].title == "Saga #12: Chapter Twelve")
        #expect(issues[0].publisher == "Image")
        #expect(issues[0].seriesYear == 2012)

        let details = try ComicVine.parseIssue(Self.fixture("comicvine-issue-412345.json"), candidate: issues[0])
        #expect(details.authors == ["Brian K. Vaughan", "Fiona Staples"])
        #expect(details.credits.contains(BookCredit(role: .colorist, name: "Fiona Staples")))
        #expect(details.annotation == "The smash-hit series continues! Prince Robot IV pays a visit to D. Oswald Heist.")
        #expect(details.coverURL?.absoluteString.contains("scale_large") == true)
        #expect(details.series?.id == "49901")

        let series = try ComicVine.parseVolume(Self.fixture("comicvine-volume-49901.json"), ref: details.series!)
        #expect(series.entries.map(\.index) == [1, 2, 12, nil], "по номеру, без номера — в конце")
        #expect(series.entries.last?.isExtra == true)

        #expect(throws: MetadataError.unauthorized) { try ComicVine.status(Self.fixture("comicvine-invalid-key.json")) }
        #expect(throws: MetadataError.rateLimited) { try ComicVine.status(Data(#"{"status_code":107,"results":[]}"#.utf8)) }
    }

    // MARK: - MangaUpdates и AniList (сохранённые ответы, 11.10.2026)

    @Test("MangaUpdates: выдача без додзинси и ранобэ, серия с авторами, издателем и числом томов")
    func mangaUpdatesParsing() throws {
        let found = try MangaUpdates.parseSearch(Self.fixture("mangaupdates-search-yotsuba.json"))
        #expect(found.count == 1, "додзинси — мимо")
        #expect(found[0].title == "Yotsuba to!")
        #expect(found[0].alternativeTitles == ["Yotsuba&!"])
        #expect(found[0].popularity == 2166)
        #expect(found[0].kind == "манга")

        let solo = try MangaUpdates.parseSearch(Self.fixture("mangaupdates-search-solo-leveling.json"))
        #expect(!solo.contains { $0.title.contains("(Novel)") }, "ранобэ — не комикс")
        #expect(solo.first?.kind == "манхва")

        let (details, volumes) = try MangaUpdates.parseSeries(Self.fixture("mangaupdates-series-23606352927.json"), volume: 3, language: "ru")
        #expect(volumes == 16)
        #expect(details.title == "Yotsuba to!, том 3")
        #expect(details.authors == ["AZUMA Kiyohiko"])
        #expect(Set(details.credits) == [BookCredit(role: .writer, name: "AZUMA Kiyohiko"), BookCredit(role: .artist, name: "AZUMA Kiyohiko")])
        #expect(details.publisher == "Media Works", "японский издатель")
        #expect(details.seriesIndex == 3)
        #expect(details.tags == ["Comedy", "Shounen", "Slice of Life"])
        #expect(details.ageRating == nil)
        #expect(details.candidate.alternativeTitles.contains("Ёцуба!"))
        #expect(details.coverURL?.absoluteString == "https://cdn.mangaupdates.com/image/i475257.png")
        let english = try MangaUpdates.parseSeries(Self.fixture("mangaupdates-series-23606352927.json"), volume: nil, language: "en").0
        #expect(english.publisher == "ADV", "книге на английском — английский издатель")
        #expect(MangaUpdates.ageRating(["Action", "Adult"]) == "Adults Only 18+")
    }

    @Test("AniList: выдача, манга с томами, роли по частям томов, ссылка на MyAnimeList")
    func aniListParsing() throws {
        let found = try AniList.parseSearch(Self.fixture("anilist-search-yotsuba.json"))
        #expect(found[0].title == "Yotsuba&!")
        #expect(found[0].alternativeTitles.contains("Yotsuba to!"))
        #expect(found[0].alternativeTitles.contains("Ёцуба!"))
        #expect(found[0].authors == ["Kiyohiko Azuma"], "переводчики изданий — мимо")
        #expect(found[1].kind == "ваншот")

        let (ykk, volumes) = try AniList.parseMedia(Self.fixture("anilist-media-30004.json"), volume: 2)
        #expect(volumes == 14)
        #expect(ykk.title == "Yokohama Kaidashi Kikou, том 2")
        #expect(ykk.authors == ["Hitoshi Ashinano"])
        #expect(ykk.year == 1994)
        #expect(ykk.tags.prefix(2) == ["Sci-Fi", "Slice of Life"])
        #expect(ykk.tags.contains("Iyashikei"))
        #expect(ykk.links.first?.url.absoluteString == "https://myanimelist.net/manga/4")
        #expect(ykk.ageRating == nil)

        let (berserk, unknown) = try AniList.parseMedia(Self.fixture("anilist-media-30002.json"), volume: nil)
        #expect(unknown == nil, "выходит — томов не знаем")
        #expect(berserk.authors.contains("Kentarou Miura"))
        #expect(!berserk.credits.contains { $0.kind == .translator })
    }

    @Test("Манга узнаётся по другому названию и по известности")
    func mangaPick() throws {
        let found = try MangaUpdates.parseSearch(Self.fixture("mangaupdates-search-yotsuba.json"))
        let query = ComicQuery(record: Self.comic("Yotsuba&! Vol.03", file: "Yotsuba&! Vol.03.cbz", rightToLeft: true))
        guard case .confident(let picked) = ComicPick.decide(query, candidates: found) else {
            Issue.record("«Yotsuba&!» — одно из названий «Yotsuba to!»")
            return
        }
        #expect(picked.remoteID == "23606352927")

        let aniList = try AniList.parseSearch(Self.fixture("anilist-search-yotsuba.json"))
        guard case .confident(let byAlt) = ComicPick.decide(ComicQuery(series: "Ёцуба!", isManga: true), candidates: aniList) else {
            Issue.record("русское название из synonyms")
            return
        }
        #expect(byAlt.remoteID == "30104")
    }

    // MARK: - Через подменённую сеть

    @Test("Пакет: том манги дополняется из MangaUpdates — участники, издатель, серия с номером тома")
    func mangaAutoFill() async throws {
        ComicStub.reset()
        ComicStub.set(URL(string: "https://api.mangaupdates.com/v1/series/search")!, body: "Yotsuba", try Self.fixture("mangaupdates-search-yotsuba.json"))
        ComicStub.set(MangaUpdates.seriesURL("23606352927"), try Self.fixture("mangaupdates-series-23606352927.json"))
        let record = Self.comic("Yotsuba&! Vol.03", file: "Yotsuba&! Vol.03 Ch.015.cbz", rightToLeft: true)
        guard case .filled(let updated, let fields, _) = await Self.lookup().autoFill(record) else {
            Issue.record("уверенное совпадение")
            return
        }
        #expect(updated.title == "Yotsuba&! Vol.03", "название не трогаем")
        #expect(updated.series == "Yotsuba to!")
        #expect(updated.seriesIndex == 3)
        #expect(updated.authors == ["AZUMA Kiyohiko"])
        #expect(updated.publisher == "Media Works")
        #expect(updated.credits?.count == 2)
        #expect(fields.isSuperset(of: [.series, .authors, .credits, .publisher, .annotation, .tags, .year, .cover]))
    }

    @Test("Пакет: выпуск из Metron с токеном; без токена и ключа — понятная ошибка")
    func westernAutoFill() async throws {
        ComicStub.reset()
        ComicStub.set(Metron.issueSearchURL(series: "Saga", number: "12"), try Self.fixture("metron-issue-search-saga-12.json"))
        ComicStub.set(Metron.issueURL("31046"), try Self.fixture("metron-issue-31046.json"))
        let record = Self.comic("Saga 012", file: "Saga 012 (2013) (Digital).cbz")
        guard case .filled(let updated, _, let details) = await Self.lookup().autoFill(record) else {
            Issue.record("Saga #12 — однозначно")
            return
        }
        #expect(ComicStub.authorizations.allSatisfy { $0 == "Bearer tok" })
        #expect(!ComicStub.authorizations.isEmpty)
        #expect(updated.series == "Saga")
        #expect(updated.seriesIndex == 12)
        #expect(updated.publisher == "Image")
        #expect(updated.ageRating == "Mature")
        #expect(details.source == .metron)

        let none = await Self.lookup(ComicCredentials()).autoFill(record)
        guard case .failed(let error) = none else {
            Issue.record("без токена Metron и ключа ComicVine — ошибка, а не «не нашлось»")
            return
        }
        #expect(error == .missingCredentials(.metron))
        #expect(error.localizedDescription.contains("Настройках"))

        // Имя и пароль — Basic.
        #expect(ComicCredentials(metronUser: "max", metronPassword: "secret").metronAuthorization == "Basic bWF4OnNlY3JldA==")
    }

    @Test("Metron не пустил — пробуем ComicVine; выпуск и серия оттуда")
    func fallbackToComicVine() async throws {
        ComicStub.reset()
        ComicStub.set(Metron.issueSearchURL(series: "Saga", number: "12"), Data(#"{"detail":"Invalid token."}"#.utf8), statuses: [401])
        ComicStub.set(ComicVine.volumeSearchURL("Saga", key: "KEY"), try Self.fixture("comicvine-search-saga.json"))
        ComicStub.set(ComicVine.issuesURL(volumes: ["49901"], number: "12", key: "KEY"), try Self.fixture("comicvine-issues-saga-12.json"))
        ComicStub.set(ComicVine.issueURL("412345", key: "KEY"), try Self.fixture("comicvine-issue-412345.json"))
        let lookup = Self.lookup(ComicCredentials(metronToken: "bad", comicVineKey: "KEY"))
        guard case .filled(let updated, _, let details) = await lookup.autoFill(Self.comic("Saga #12")) else {
            Issue.record("ComicVine нашёл")
            return
        }
        #expect(details.source == .comicVine)
        #expect(updated.publisher == "Image")
        #expect(updated.credits?.contains(BookCredit(role: .letterer, name: "Steven Finch")) == true)
    }

    @Test("Серия Metron постранично; на полке — по серии и номеру; недостающие в «Хочу прочитать» без повторов")
    func metronSeriesAndShelf() async throws {
        ComicStub.reset()
        ComicStub.set(Metron.seriesIssuesURL("1960"), try Self.fixture("metron-series-1960-page1.json"))
        ComicStub.set(Metron.seriesIssuesURL("1960", page: 2), try Self.fixture("metron-series-1960-page2.json"))
        let listing = try await Self.lookup().series(SeriesRef(source: .metron, id: "1960", name: "Saga"))
        #expect(listing.entries.map(\.index) == [1, 2, 12, 13])
        #expect(listing.entries.map(\.title) == ["Saga #1", "Saga #2", "Saga #12", "Saga #13"])

        var shelfIssue = Self.comic("Chapter Twelve", file: "Saga 012 (2013).cbz")
        shelfIssue.series = nil
        var otherSeries = Self.comic("Saga of the Swamp Thing 001", file: "Saga of the Swamp Thing 001.cbz")
        otherSeries.series = "Saga of the Swamp Thing"
        let book = MetadataLookupTests.book("Saga", ["Someone"])
        let shelved = listing.shelved(in: [shelfIssue, otherSeries, book])
        #expect(shelved.keys.sorted() == ["31046"], "название файла любое — важны серия и номер")

        let wished = WishlistItem(title: "Saga #2 (на английском)", series: "Saga", seriesIndex: 2)
        let missing = listing.missing(books: [shelfIssue], wishlist: [wished])
        #expect(missing.map(\.index) == [1, 13])
        let item = listing.wishlistItem(missing[0])
        #expect(item.series == "Saga")
        #expect(item.seriesIndex == 1)
        #expect(item.recommendedBy == "Metron")
        #expect(listing.missing(books: [shelfIssue], wishlist: [wished, item]).map(\.index) == [13], "второй раз не добавится")
    }

    @Test("Тома манги: список по числу томов, на полке — том 3")
    func mangaVolumes() async throws {
        ComicStub.reset()
        ComicStub.set(MangaUpdates.seriesURL("23606352927"), try Self.fixture("mangaupdates-series-23606352927.json"))
        let ref = SeriesRef(source: .mangaUpdates, id: "23606352927", name: "Yotsuba to!")
        let listing = try await Self.lookup().series(ref)
        #expect(listing.entries.count == 16)
        #expect(listing.entries[2].title == "Yotsuba to!, том 3")
        #expect(listing.entries[2].link.absoluteString.contains("mangaupdates.com"))
        var volume = Self.comic("Yotsuba to! 3", rightToLeft: true)
        volume.series = "Yotsuba to!"
        volume.seriesIndex = 3
        #expect(listing.shelved(in: [volume]).keys.sorted() == ["23606352927-v3"])
        #expect(listing.missing(books: [volume], wishlist: []).count == 15)
    }

    // MARK: - Сеть: квота, кэш без секретов, отступ

    @Test("ComicVine: квота в час на раздел — лишний запрос не уходит; ключ не входит в кэш")
    func quotaAndCacheKey() async throws {
        ComicStub.reset()
        let cache = FileManager.default.temporaryDirectory.appendingPathComponent("comic-quota-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: cache) }
        let client = MetadataClient(cacheDirectory: cache, protocolClasses: [ComicStub.self], spacing: [:], fallbackSpacing: .zero,
                                    quotas: ["comicvine.gamespot.com": .init(limit: 2, window: 3600)])
        let data = try Self.fixture("comicvine-search-saga.json")
        for text in ["A", "B", "C"] { ComicStub.set(ComicVine.volumeSearchURL(text, key: "KEY"), data) }
        _ = try await client.data(ComicVine.request(ComicVine.volumeSearchURL("A", key: "KEY")))
        _ = try await client.data(ComicVine.request(ComicVine.volumeSearchURL("B", key: "KEY")))
        await #expect(throws: MetadataError.quota(minutes: 60)) {
            _ = try await client.data(ComicVine.request(ComicVine.volumeSearchURL("C", key: "KEY")))
        }
        #expect(ComicStub.hitCount(ComicVine.volumeSearchURL("C", key: "KEY")) == 0, "запрос сверх квоты не отправлен")
        // Уже скачанное — из кэша и с другим ключом, квоту не тратит.
        _ = try await client.data(ComicVine.request(ComicVine.volumeSearchURL("A", key: "OTHER")))
        #expect(await client.remainingQuota(ComicVine.volumeSearchURL("Z", key: "KEY")) == 0)
        // Другой раздел — своя квота.
        #expect(await client.remainingQuota(ComicVine.issueURL("1", key: "KEY")) == 2)
        // Счёт переживает перезапуск: новый клиент с той же папкой.
        let restarted = MetadataClient(cacheDirectory: cache, protocolClasses: [ComicStub.self], spacing: [:], fallbackSpacing: .zero,
                                       quotas: ["comicvine.gamespot.com": .init(limit: 2, window: 3600)])
        #expect(await restarted.remainingQuota(ComicVine.volumeSearchURL("Z", key: "KEY")) == 0)
        let key = MetadataRequest(url: ComicVine.volumeSearchURL("A", key: "SECRET"), secretQueryItems: ["api_key"]).cacheKey
        #expect(!key.contains("SECRET"))
    }

    @Test("Ошибка в теле с кодом 200 не кэшируется; 429 — подождать и повторить")
    func validationAndBackoff() async throws {
        ComicStub.reset()
        let client = MetadataClient(cacheDirectory: nil, protocolClasses: [ComicStub.self], spacing: [:], fallbackSpacing: .zero, quotas: [:])
        let url = ComicVine.volumeSearchURL("Saga", key: "BAD")
        ComicStub.set(url, try Self.fixture("comicvine-invalid-key.json"))
        await #expect(throws: MetadataError.unauthorized) { _ = try await client.data(ComicVine.request(url)) }
        await #expect(throws: MetadataError.unauthorized) { _ = try await client.data(ComicVine.request(url)) }
        #expect(ComicStub.hitCount(url) == 2, "ответ с ошибкой не лёг в кэш")

        let busy = URL(string: "https://api.mangaupdates.com/v1/series/1")!
        ComicStub.set(busy, try Self.fixture("mangaupdates-series-23606352927.json"), statuses: [429, 200], headers: ["Retry-After": "0"])
        _ = try await client.data(busy)
        #expect(ComicStub.hitCount(busy) == 2)

        let unauthorized = Metron.issueURL("1")
        ComicStub.set(unauthorized, Data(#"{"detail":"Authentication credentials were not provided."}"#.utf8), statuses: [401])
        await #expect(throws: MetadataError.unauthorized) { _ = try await client.data(unauthorized) }
    }

    // MARK: - Было / станет

    @Test("Было / станет у комикса: участники, издатель, рейтинг; пакет — только пустое")
    func comicMerge() throws {
        let details = try Metron.parseIssue(Self.fixture("metron-issue-31046.json"))
        var record = Self.comic("Saga 012", file: "Saga 012.cbz")
        record.publisher = "Image"
        let changes = MetadataMerge.changes(for: record, details: details)
        #expect(changes.contains { $0.field == .credits && $0.current == nil })
        #expect(!changes.contains { $0.field == .publisher }, "одинаковое не показываем")
        #expect(changes.contains { $0.field == .ageRating && $0.proposed == "Mature" })
        #expect(MetadataMerge.defaultSelection(changes).contains(.credits))
        #expect(!MetadataMerge.fillableFields(record, details: details).contains(.publisher))
        #expect(MetadataMerge.missingFields(Self.comic("x")).contains(.credits))
        #expect(!MetadataMerge.missingFields(MetadataLookupTests.book("Книга", ["Автор"])).contains(.credits), "книгам участники не нужны")
        let applied = MetadataMerge.apply(details, to: record, fields: [.credits, .ageRating])
        #expect(applied.credits == details.credits)
        #expect(applied.ageRating == "Mature")
    }

    @Test("Источники: книги — FantLab и Open Library, комиксы — по типу и ключам")
    func sourceChoice() {
        #expect(MetadataSource.choices(for: MetadataLookupTests.book("Дюна", ["Герберт"])) == [.fantLab, .openLibrary])
        #expect(MetadataSource.choices(for: Self.comic("Saga 1")) == MetadataSource.comicSources)
        #expect(MetadataSource.preferred(for: Self.comic("Berserk v01", rightToLeft: true)) == .mangaUpdates)
        #expect(MetadataSource.preferred(for: Self.comic("Saga 001")) == .metron)
        let onlyKey = Self.lookup(ComicCredentials(comicVineKey: "K"))
        #expect(onlyKey.comicSources(for: ComicQuery.parse("Saga 001")) == [.comicVine])
        #expect(onlyKey.comicSources(for: ComicQuery(series: "Berserk", isManga: true)) == [.mangaUpdates, .aniList])
    }

    // MARK: - ComicInfo.xml в CBZ

    @Test("ComicInfo: правка по элементам — чужое остаётся, новое по порядку схемы, экранирование")
    func comicInfoMerge() {
        let old = """
        <?xml version="1.0"?>
        <ComicInfo>
          <Series>Saga</Series>
          <Number>12</Number>
          <Writer>BKV</Writer>
          <ScanInformation>Zone</ScanInformation>
          <Pages>
            <Page Image="0" Type="FrontCover" />
          </Pages>
        </ComicInfo>
        """
        let merged = ComicInfoWriter.merge(old, values: [
            ("Writer", "Brian K. Vaughan"), ("Publisher", "Image & Co"), ("Summary", "A <b> c"), ("Series", nil), ("AgeRating", "Mature"),
        ])
        #expect(merged.contains("<Writer>Brian K. Vaughan</Writer>"))
        #expect(merged.contains("<Series>Saga</Series>"), "пустое значение не стирает")
        #expect(merged.contains("<Page Image=\"0\" Type=\"FrontCover\" />"), "Pages с атрибутами — как были")
        #expect(merged.contains("<ScanInformation>Zone</ScanInformation>"))
        #expect(merged.contains("<Publisher>Image &amp; Co</Publisher>"))
        #expect(merged.contains("<Summary>A &lt;b&gt; c</Summary>"))
        let order = ["<Series>", "<Number>", "<Summary>", "<Writer>", "<Publisher>", "<ScanInformation>", "<AgeRating>", "<Pages>"]
        let positions = order.map { merged.range(of: $0)!.lowerBound }
        #expect(positions == positions.sorted(), "по порядку схемы ComicInfo 2.0")
        #expect(ComicInfo(xml: merged).publisher == "Image & Co")

        let fresh = ComicInfoWriter.merge(nil, values: [("Series", "Saga"), ("Number", "12")])
        let info = ComicInfo(xml: fresh)
        #expect(info.series == "Saga")
        #expect(info.number == "12")
    }

    @Test("CBZ: ComicInfo.xml заменяется, страницы — байт в байт, CBR не трогаем")
    func rewriteCBZ() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("cbz-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let pages = (1...3).map { Data("page-\($0)-".utf8) + Data(repeating: UInt8($0), count: 5000) }
        var zip = ZIPWriter()
        zip.add("001.jpg", pages[0])
        zip.add("ComicInfo.xml", Data("<ComicInfo><Series>Old</Series><Pages><Page Image=\"0\" Type=\"FrontCover\"/></Pages></ComicInfo>".utf8))
        zip.add("002.jpg", pages[1])
        zip.add("003.jpg", pages[2])
        let url = folder.appendingPathComponent("original.cbz")
        try zip.finish().write(to: url)

        var record = Self.comic("Saga #12", file: "Saga 012.cbz")
        record.series = "Saga"
        record.seriesIndex = 12
        record.publisher = "Image"
        record.credits = [BookCredit(role: .writer, name: "Brian K. Vaughan"), BookCredit(role: .artist, name: "Fiona Staples")]
        let existing = ComicInfoExport.existingXML(url)
        #expect(existing?.contains("Old") == true)
        let xml = ComicInfoWriter.merge(existing, values: ComicInfoExport.values(for: record, info: existing.map(ComicInfo.init(xml:))))
        let size = try CBZRewriter.replaceComicInfo(at: url, xml: Data(xml.utf8))

        let data = try Data(contentsOf: url)
        #expect(size == data.count)
        let archive = try ZIPArchive(data: data)
        #expect(archive.fileNames.filter { $0.lowercased().hasSuffix("comicinfo.xml") }.count == 1)
        for (index, page) in pages.enumerated() { #expect(try archive.data(for: String(format: "%03d.jpg", index + 1)) == page) }
        let info = try #require(ComicInfo.read(url: url))
        #expect(info.series == "Saga")
        #expect(info.number == "12")
        #expect(info.publisher == "Image")
        #expect(info.writers == ["Brian K. Vaughan"])
        #expect(info.pencillers == ["Fiona Staples"])
        #expect(try String(decoding: archive.data(for: "ComicInfo.xml"), as: UTF8.self).contains("FrontCover"))
        let document = try ComicDocument(archive: archive, name: "original.cbz")
        #expect(document.spine.count == 3)
        #expect(document.metadata.title == "Saga #12")

        // Второй раз — тот же результат, архив не растёт.
        try CBZRewriter.replaceComicInfo(at: url, xml: Data(xml.utf8))
        #expect(try Data(contentsOf: url).count == size)

        #expect(!ComicInfoExport.canWrite(Self.comic("x", format: .cbr)))
        #expect(!ComicInfoExport.canWrite(Self.comic("x", format: .cb7)))
        #expect(ComicInfoExport.canWrite(Self.comic("x", format: .cbz)))
        let notZip = folder.appendingPathComponent("rar.cbz")
        try Data("Rar!\u{1A}\u{07}\u{00}junk".utf8).write(to: notZip)
        #expect(throws: CBZRewriter.Failure.notZip) { try CBZRewriter.replaceComicInfo(at: notZip, xml: Data()) }
    }

    @Test("ComicInfo у манги: номер книги — в Volume")
    func mangaComicInfoValues() {
        var record = Self.comic("Yotsuba", rightToLeft: true)
        record.series = "Yotsuba to!"
        record.seriesIndex = 3
        let values = ComicInfoExport.values(for: record, info: nil)
        #expect(values.contains { $0.element == "Volume" && $0.value == "3" })
        #expect(!values.contains { $0.element == "Number" })
    }

    // MARK: - Живые запросы

    @Test("Живые MangaUpdates и AniList", .enabled(if: ProcessInfo.processInfo.environment["MBOOK_NETWORK_TESTS"] == "1"))
    func live() async throws {
        let lookup = MetadataLookup(client: MetadataClient(cacheDirectory: nil), credentials: ComicCredentials())
        let record = Self.comic("Yotsuba&! Vol.03", file: "Yotsuba&! Vol.03.cbz", rightToLeft: true)
        guard case .filled(let updated, _, _) = await lookup.autoFill(record, source: .mangaUpdates) else {
            Issue.record("MangaUpdates")
            return
        }
        #expect(updated.series == "Yotsuba to!")
        let ani = try await lookup.search("Yokohama Kaidashi Kikou", in: .aniList)
        #expect(ani.first?.remoteID == "30004")
    }
}
