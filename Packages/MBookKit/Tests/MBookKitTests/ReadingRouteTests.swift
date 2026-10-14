import Foundation
import MBookDomain
@testable import MBookTypeset
import Testing
@testable import MBookLibrary
@testable import MBookReader

@Suite("Маршруты чтения")
struct ReadingRouteTests {
    static let lengths = [100, 200, 150, 120]

    static func unit(_ id: String, _ title: String, _ spans: [RouteSpan], path: [String] = []) -> RouteUnit {
        RouteUnit(id: id, title: title, path: path, spans: spans)
    }

    /// Маршрут: элемент 0 — глава 2 целиком, элемент 1 — глава 0 [20, 80), элемент 2 —
    /// глава 1 и начало главы 2 (глава, разрезанная на два файла).
    static var route: ReadingRoute {
        ReadingRoute(id: "custom:t", kind: .custom, title: "Тест", items: [
            RouteItem(id: "a", title: "A", spans: [RouteSpan(spine: 2, start: 0, end: 150)]),
            RouteItem(id: "b", title: "B", spans: [RouteSpan(spine: 0, start: 20, end: 80)]),
            RouteItem(id: "c", title: "C", spans: [RouteSpan(spine: 1, start: 0, end: 200), RouteSpan(spine: 3, start: 0, end: 60)]),
        ], spineCharacters: lengths)
    }

    // MARK: - Главы по оглавлению

    @Test("Единицы: якоря внутри файла, глава через два файла, пустая часть выброшена")
    func units() {
        let toc = [
            TOCEntry(title: "Часть 1", spineIndex: 0, children: [
                TOCEntry(title: "Глава 1", spineIndex: 0, level: 1),
                TOCEntry(title: "Глава 2", spineIndex: 0, anchor: "c2", level: 1),
            ]),
            TOCEntry(title: "Глава 3", spineIndex: 1),
            TOCEntry(title: "Глава 4", spineIndex: 3, anchor: "c4"),
        ]
        let units = RouteUnits.make(toc: toc, lengths: Self.lengths, anchors: [0: ["c2": 40], 3: ["c4": 30]])
        #expect(units.map(\.title) == ["Глава 1", "Глава 2", "Глава 3", "Глава 4"])
        #expect(units[0].spans == [RouteSpan(spine: 0, start: 0, end: 40)])
        #expect(units[0].path == ["Часть 1"])
        #expect(units[1].spans == [RouteSpan(spine: 0, start: 40, end: 100)])
        // Файл 2 без пункта оглавления продолжает главу 3, конец — у якоря главы 4.
        #expect(units[2].spans == [RouteSpan(spine: 1, start: 0, end: 200), RouteSpan(spine: 2, start: 0, end: 150),
                                   RouteSpan(spine: 3, start: 0, end: 30)])
        #expect(units[3].spans == [RouteSpan(spine: 3, start: 30, end: 120)])
        #expect(units.reduce(0) { $0 + $1.length } == Self.lengths.reduce(0, +))
    }

    @Test("Без оглавления — по файлу с текстом")
    func unitsWithoutTOC() {
        let units = RouteUnits.make(toc: [], lengths: [0, 10, 20], anchors: [:])
        #expect(units.map(\.spans) == [[RouteSpan(spine: 1, start: 0, end: 10)], [RouteSpan(spine: 2, start: 0, end: 20)]])
    }

    // MARK: - Навигация

    @Test("Дальше: внутри куска — обычное листание, конец на экране — к следующему, за концом — финиш")
    func forward() {
        let nav = RouteNavigator(route: Self.route)
        let first = RouteCursor(item: 0)
        #expect(nav.forward(from: first, screenSpine: 2, screenEnd: 70, lastPage: false) == .normal)
        #expect(nav.forward(from: first, screenSpine: 2, screenEnd: 150, lastPage: true)
            == .jump(RouteCursor(item: 1), spine: 0, offset: 20, fromEnd: false))
        // Кусок кончается посреди страницы — конец на экране, хотя страница не последняя.
        #expect(nav.forward(from: RouteCursor(item: 1), screenSpine: 0, screenEnd: 85, lastPage: false)
            == .jump(RouteCursor(item: 2), spine: 1, offset: 0, fromEnd: false))
        // Внутри элемента из двух файлов — к второму куску, файл 2 пропускается.
        #expect(nav.forward(from: RouteCursor(item: 2), screenSpine: 1, screenEnd: 200, lastPage: true)
            == .jump(RouteCursor(item: 2, span: 1), spine: 3, offset: 0, fromEnd: false))
        #expect(nav.forward(from: RouteCursor(item: 2, span: 1), screenSpine: 3, screenEnd: 60, lastPage: false) == .finished)
    }

    @Test("Назад: к концу предыдущего куска, раньше начала — некуда")
    func backward() {
        let nav = RouteNavigator(route: Self.route)
        #expect(nav.backward(from: RouteCursor(item: 1), screenSpine: 0, screenStart: 40) == .normal)
        #expect(nav.backward(from: RouteCursor(item: 1), screenSpine: 0, screenStart: 0)
            == .jump(RouteCursor(item: 0), spine: 2, offset: 149, fromEnd: true))
        #expect(nav.backward(from: RouteCursor(item: 0), screenSpine: 2, screenStart: 0) == .atStart)
    }

    @Test("Какой кусок на экране: текущий, потом ближайший вперёд; вне маршрута — nil")
    func locate() {
        // Глава 131 дважды, как у Кортасара.
        let loop = ReadingRoute(id: "x", kind: .author, title: "x", items: [
            RouteItem(id: "131", title: "131", spans: [RouteSpan(spine: 1, start: 0, end: 50)]),
            RouteItem(id: "58", title: "58", spans: [RouteSpan(spine: 0, start: 0, end: 50)]),
            RouteItem(id: "131", title: "131", spans: [RouteSpan(spine: 1, start: 0, end: 50)]),
        ], spineCharacters: [50, 50])
        let nav = RouteNavigator(route: loop)
        #expect(nav.locate(spine: 1, start: 0, end: 30, near: RouteCursor(item: 2)) == RouteCursor(item: 2))
        #expect(nav.locate(spine: 1, start: 0, end: 30, near: RouteCursor(item: 1)) == RouteCursor(item: 2))
        #expect(nav.locate(spine: 1, start: 0, end: 30, near: nil) == RouteCursor(item: 0))
        #expect(RouteNavigator(route: Self.route).locate(spine: 0, start: 85, end: 100, near: RouteCursor(item: 1)) == nil)
    }

    @Test("Прочитанное и прогресс — по маршруту, а не по порядку книги")
    func coverageAndProgress() {
        let nav = RouteNavigator(route: Self.route)
        let coverage = nav.coverage(through: RouteCursor(item: 1), offset: 50)
        #expect(coverage.spans == [RouteSpan(spine: 2, start: 0, end: 150), RouteSpan(spine: 0, start: 20, end: 50)])
        #expect(coverage.contains(spine: 2, offset: 149))
        #expect(coverage.contains(spine: 0, offset: 30))
        #expect(!coverage.contains(spine: 0, offset: 10)) // начало главы 0 — раньше в книге, но не прочитано
        #expect(!coverage.contains(spine: 1, offset: 0))
        #expect(coverage.spines == [2, 0])
        #expect(coverage.characters == 180)
        #expect(abs(coverage.bookFraction(spineCharacters: Self.lengths) - 180.0 / 570.0) < 1e-9)

        let progress = nav.progress(at: RouteCursor(item: 1), offset: 50)
        #expect(progress.item == 2)
        #expect(progress.count == 3)
        #expect(abs(progress.fraction - 180.0 / Double(Self.route.length)) < 1e-9)
    }

    @Test("Прочитанная часть главы — прочитанные куски подряд; вокруг упоминания — только свой кусок")
    func readPart() {
        let text = String(repeating: "a", count: 20) + String(repeating: "b", count: 20) + String(repeating: "c", count: 20)
        let coverage = RouteCoverage(spans: [RouteSpan(spine: 0, start: 40, end: 60), RouteSpan(spine: 0, start: 0, end: 10)])
        #expect(coverage.readPart(of: text, spine: 0) == String(repeating: "a", count: 10) + "\n" + String(repeating: "c", count: 20))
        #expect(coverage.readPart(of: text, spine: 1) == nil)
        let slice = coverage.slice(of: text, spine: 0, around: 45)
        #expect(slice?.offset == 5)
        #expect(slice?.text == String(repeating: "c", count: 20))
        #expect(coverage.slice(of: text, spine: 0, around: 25) == nil)
    }

    @Test("Граница пересказа по маршруту: части глав, порядок глав, видимость фактов")
    func recapLimit() {
        let coverage = RouteNavigator(route: Self.route).coverage(through: RouteCursor(item: 1), offset: 50)
        let limit = RecapLimit(spineIndex: 0, offset: 50, route: coverage)
        let text = String(repeating: "x", count: 100)
        #expect(RecapText.readPart(of: text, spineIndex: 0, limit: limit)?.utf16.count == 30)
        #expect(RecapText.readPart(of: text, spineIndex: 1, limit: limit) == nil)
        #expect(limit.chaptersInReadingOrder(count: 4) == [2, 0])
        #expect(limit.chaptersBackward() == [0, 2])
        #expect(RelationsSnapshot.isVisible(spine: 2, offset: 100, limit: limit))
        #expect(!RelationsSnapshot.isVisible(spine: 1, offset: 0, limit: limit))
        // Без маршрута — как раньше: всё до места в порядке книги.
        let plain = RecapLimit(spineIndex: 1, offset: 10)
        #expect(plain.chaptersInReadingOrder(count: 4) == [0, 1])
        #expect(plain.contains(spine: 0, offset: 99))
        #expect(plain.routeTag.isEmpty && !limit.routeTag.isEmpty)
    }

    @Test("Пересказ по маршруту видит только пройденное по нему")
    func recapEngineParts() async throws {
        let texts = ["нулевая глава", "первая глава", "вторая глава"]
        let book = RecapBook(key: "k", chapterCount: 3, titles: ["0", "1", "2"], language: "ru", text: { texts[$0] })
        let engine = RecapEngine(book: book, model: FakeRecapModel(),
                                 cache: RecapCache(book: "routes-test", root: FileManager.default.temporaryDirectory
                                     .appendingPathComponent(UUID().uuidString)), answerLanguage: "ru")
        let coverage = RouteCoverage(spans: [RouteSpan(spine: 2, start: 0, end: 12), RouteSpan(spine: 0, start: 0, end: 7)])
        let parts = try await engine.readParts(upTo: RecapLimit(spineIndex: 0, offset: 7, route: coverage))
        #expect(parts.map(\.spine) == [2, 0])
        #expect(parts.map(\.text) == ["вторая глава", "нулевая"])
    }

    // MARK: - По героям

    @Test("Имя из заголовка")
    func headingNames() {
        #expect(CharacterRoutes.headingName("Арья") == "Арья")
        #expect(CharacterRoutes.headingName("Глава 12. Тирион") == "Тирион")
        #expect(CharacterRoutes.headingName("JON") == "Jon")
        #expect(CharacterRoutes.headingName("Bran II") == "Bran")
        #expect(CharacterRoutes.headingName("Пролог") == nil)
        #expect(CharacterRoutes.headingName("Глава 1") == nil)
        #expect(CharacterRoutes.headingName("в которой все умерли") == nil)
        #expect(CharacterRoutes.headingName("The Long Night Is Coming") == nil)
    }

    @Test("Маршруты по заголовкам — как в «Песни льда и огня»")
    func byHeadings() {
        let titles = ["Пролог", "Бран", "Кейтилин", "Дейенерис", "Эддард", "Джон", "Кейтилин", "Арья", "Бран", "Тирион", "Арья", "Эпилог"]
        let units = titles.enumerated().map { Self.unit("u\($0.offset)", $0.element, [RouteSpan(spine: $0.offset, start: 0, end: 10)]) }
        let lengths = Array(repeating: 10, count: titles.count)
        let routes = CharacterRoutes.byHeadings(units, nameStems: [], spineCharacters: lengths)
        #expect(Set(routes.map(\.title)) == ["Бран", "Кейтилин", "Арья"])
        let arya = routes.first { $0.title == "Арья" }
        #expect(arya?.items.map(\.id) == ["u7", "u10"])
        #expect(arya?.id == "character:арья")
        #expect(arya?.isEstimate == false)
        // Обычный роман: повторов нет — маршрутов по заголовкам нет.
        let plain = (0..<10).map { Self.unit("p\($0)", "Глава \($0 + 1)", [RouteSpan(spine: $0, start: 0, end: 10)]) }
        #expect(CharacterRoutes.byHeadings(plain, nameStems: [], spineCharacters: lengths).isEmpty)
    }

    @Test("Маршруты по ответам модели — оценка, герои хотя бы с двумя главами")
    func byAssignments() {
        let units = (0..<5).map { Self.unit("u\($0)", "Глава \($0)", [RouteSpan(spine: $0, start: 0, end: 10)]) }
        let routes = CharacterRoutes.byAssignments(units, owners: ["u0": "Анна", "u2": "Левин", "u3": "Анна"],
                                                   spineCharacters: Array(repeating: 10, count: 5))
        #expect(routes.map(\.title) == ["Анна"])
        #expect(routes[0].isEstimate)
        #expect(routes[0].items.map(\.id) == ["u0", "u3"])
    }

    @Test("Ответ модели о точке зрения")
    func parseOwner() {
        #expect(RoutePrompts.parseOwner("POV: Arya") == "Arya")
        #expect(RoutePrompts.parseOwner("Sure!\n- POV: «Тирион».") == "Тирион")
        #expect(RoutePrompts.parseOwner("POV: none") == nil)
        #expect(RoutePrompts.parseOwner("Arya") == nil)
    }

    // MARK: - Хронология

    @Test("Разбор оценки времени")
    func chronologyParse() {
        #expect(ChronologyMark.parse("TIME: MAIN") == .main)
        #expect(ChronologyMark.parse("time: 1812") == .year(1812))
        #expect(ChronologyMark.parse("TIME: BEFORE 20 years") == .before(days: 7300))
        #expect(ChronologyMark.parse("TIME: AFTER 3 days") == .after(days: 3))
        #expect(ChronologyMark.parse("TIME: UNKNOWN") == .unknown)
        #expect(ChronologyMark.parse("I think it is the past") == .unknown)
    }

    @Test("Порядок по времени: флешбэк — перед линией, годы — по годам, равные — как в книге")
    func chronologyOrder() {
        // Линия, линия, флешбэк на 20 лет (две главы), линия.
        let relative: [ChronologyMark] = [.main, .main, .before(days: 7300), .before(days: 7300), .main]
        #expect(ChronologyRoutes.order(relative) == [2, 3, 0, 1, 4])
        let years: [ChronologyMark] = [.year(1812), .year(1805), .main, .year(1820)]
        #expect(ChronologyRoutes.order(years) == [1, 2, 0, 3])
        // Всё по порядку — маршрута нет.
        let units = (0..<3).map { Self.unit("u\($0)", "\($0)", [RouteSpan(spine: $0, start: 0, end: 5)]) }
        #expect(ChronologyRoutes.route(units, marks: ["u0": .main, "u1": .main, "u2": .main], spineCharacters: [5, 5, 5]) == nil)
        let route = ChronologyRoutes.route(units, marks: ["u0": .main, "u1": .main, "u2": .before(days: 30)],
                                           spineCharacters: [5, 5, 5])
        #expect(route?.items.map(\.id) == ["u2", "u0", "u1"])
        #expect(route?.isEstimate == true)
        #expect(route?.coversBook == true)
    }

    // MARK: - Авторские

    @Test("«Таблица для руководства»: 155 ходов, без 55-й, 131 дважды, первые 56 по порядку")
    func hopscotchTable() {
        let table = AuthorRoutes.hopscotchTable
        #expect(table.count == 155)
        #expect(table.prefix(6) == [73, 1, 2, 116, 3, 84])
        #expect(table.suffix(3) == [131, 58, 131])
        #expect(Set(1...155).subtracting(table) == [55])
        #expect(table.filter { $0 == 131 }.count == 2)
        let early = table.filter { $0 <= 56 }
        #expect(early == early.sorted())
    }

    @Test("Книга узнаётся по названию и автору")
    func recognize() {
        #expect(AuthorRoutes.recognize(title: "Игра в классики", authors: ["Хулио Кортасар"]) == .hopscotch)
        #expect(AuthorRoutes.recognize(title: "Rayuela", authors: ["Julio Cortázar"]) == .hopscotch)
        #expect(AuthorRoutes.recognize(title: "Hopscotch", authors: ["Someone Else"]) == nil)
        #expect(AuthorRoutes.recognize(title: "Хазарский словарь. Мужская версия", authors: ["Милорад Павич"]) == .khazars)
        #expect(AuthorRoutes.recognize(title: "Dictionary of the Khazars", authors: []) == .khazars)
        #expect(AuthorRoutes.recognize(title: "Война и мир", authors: ["Лев Толстой"]) == nil)
    }

    @Test("Номер главы и указатель «(-N)»")
    func hopscotchParsing() {
        #expect(AuthorRoutes.chapterNumber("73") == 73)
        #expect(AuthorRoutes.chapterNumber("Глава 116") == 116)
        #expect(AuthorRoutes.chapterNumber("Capítulo LXXIII") == 73)
        #expect(AuthorRoutes.pointer(inTail: "…и всё.\n(-116)") == 116)
        #expect(AuthorRoutes.pointer(inTail: "конец ( – 2 )  ") == 2)
        #expect(AuthorRoutes.pointer(inTail: "без указателя") == nil)
    }

    @Test("Второе прочтение: по указателям книги, без них — по таблице")
    func hopscotchRoute() {
        let units = (1...155).map { Self.unit("c\($0)", "\($0)", [RouteSpan(spine: $0 - 1, start: 0, end: 10)]) }
        let lengths = Array(repeating: 10, count: 155)
        let byTable = AuthorRoutes.hopscotch(units, tails: [:], spineCharacters: lengths)
        #expect(byTable?.items.map(\.id) == AuthorRoutes.hopscotchTable.map { "c\($0)" })
        #expect(byTable?.coversBook == true)

        var tails: [String: String] = [:]
        let table = AuthorRoutes.hopscotchTable
        for (index, number) in table.enumerated().dropLast() where tails["c\(number)"] == nil {
            tails["c\(number)"] = "текст (-\(table[index + 1]))"
        }
        let byBook = AuthorRoutes.hopscotch(units, tails: tails, spineCharacters: lengths)
        #expect(byBook?.items.map(\.id) == table.map { "c\($0)" })
        #expect(byBook?.detail != byTable?.detail)

        // Главы не пронумерованы — маршрута нет.
        let named = (1...155).map { Self.unit("n\($0)", "Глава без номера", [RouteSpan(spine: $0 - 1, start: 0, end: 10)]) }
        #expect(AuthorRoutes.hopscotch(named, tails: [:], spineCharacters: lengths) == nil)
    }

    @Test("«Хазарский словарь»: три книги и статьи, которые есть в нескольких")
    func khazars() {
        var units: [RouteUnit] = []
        var spine = 0
        for (book, entries) in [("Красная книга", ["Атех ✝", "Каган ✝", "Бранкович Аврам ✝"]),
                                ("Зелёная книга", ["Атех ☪", "Каган ☪", "Масуди Юсуф ☪"]),
                                ("Жёлтая книга", ["Атех ✡", "Каган ✡", "Коэн Самуэль ✡"])] {
            units.append(Self.unit("h\(spine)", book, [RouteSpan(spine: spine, start: 0, end: 5)]))
            spine += 1
            for entry in entries {
                units.append(Self.unit("e\(spine)", entry, [RouteSpan(spine: spine, start: 0, end: 5)], path: [book]))
                spine += 1
            }
        }
        let routes = AuthorRoutes.khazars(units, spineCharacters: Array(repeating: 5, count: spine))
        #expect(routes.prefix(3).map(\.title) == ["Красная книга", "Зелёная книга", "Жёлтая книга"])
        #expect(routes[0].items.map(\.title) == ["Атех ✝", "Каган ✝", "Бранкович Аврам ✝"])
        let cross = routes.dropFirst(3)
        #expect(cross.count == 2)
        #expect(cross.first?.items.map(\.title) == ["Атех ✝", "Атех ☪", "Атех ✡"])
    }

    // MARK: - Свой маршрут и файл

    @Test("Файл маршрута: та же книга — куски как есть, другое издание — по названиям глав")
    func routeFile() throws {
        let units = [
            Self.unit("u0", "Арья", [RouteSpan(spine: 0, start: 0, end: 10)]),
            Self.unit("u1", "Бран", [RouteSpan(spine: 1, start: 0, end: 10)]),
            Self.unit("u2", "Арья", [RouteSpan(spine: 2, start: 0, end: 10)]),
        ]
        let route = CustomRoutes.make(title: "Обе Арьи наоборот", items: [units[2].item, units[0].item], spineCharacters: [10, 10, 10])
        #expect(route.id.hasPrefix("custom:"))
        let file = RouteFile(route: route, units: units, title: "Игра престолов", authors: ["Мартин"], contentHash: "h1")
        let decoded = try RouteFile.decode(try file.encoded())
        #expect(decoded == file)
        #expect(decoded.suggestedFileName.hasSuffix(".mbookroute"))

        let exact = try #require(decoded.resolve(units: units, lengths: [10, 10, 10], contentHash: "h1"))
        #expect(exact.exact)
        #expect(exact.route.items.map(\.spans) == route.items.map(\.spans))

        // Другое издание: главы длиннее и в других файлах — по названию и номеру повтора.
        let other = [
            Self.unit("v0", "Пролог", [RouteSpan(spine: 0, start: 0, end: 30)]),
            Self.unit("v1", "Арья", [RouteSpan(spine: 1, start: 0, end: 30)]),
            Self.unit("v2", "Бран", [RouteSpan(spine: 2, start: 0, end: 30)]),
            Self.unit("v3", "Арья", [RouteSpan(spine: 3, start: 0, end: 30)]),
        ]
        let byTitle = try #require(decoded.resolve(units: other, lengths: [30, 30, 30, 30], contentHash: "h2"))
        #expect(!byTitle.exact)
        #expect(byTitle.route.items.map(\.id) == ["v3", "v1"])
        #expect(byTitle.missing.isEmpty)
        #expect(decoded.resolve(units: [Self.unit("z", "Другое", [RouteSpan(spine: 0, start: 0, end: 5)])], lengths: [5],
                                contentHash: "h3") == nil)
        #expect(throws: RouteFile.ReadError.notRoute) { try RouteFile.decode(Data("{}".utf8)) }
    }

    @Test("Слияние копий: свежий выбор, свежие места, удалённое не возвращается")
    func merge() {
        let old = Date(timeIntervalSince1970: 100), new = Date(timeIntervalSince1970: 200)
        var custom = Self.route
        custom.updatedAt = old
        let mac = ReadingRoutes(active: custom, activeUpdatedAt: new,
                                places: ["a": RoutePlace(cursor: RouteCursor(item: 2), offset: 5, updatedAt: old)],
                                custom: [custom])
        let phone = ReadingRoutes(active: nil, activeUpdatedAt: old,
                                  places: ["a": RoutePlace(cursor: RouteCursor(item: 3), offset: 9, updatedAt: new),
                                           "b": RoutePlace(cursor: RouteCursor(item: 0), offset: 0, updatedAt: old)],
                                  deleted: [custom.id: new])
        let merged = ReadingRoutes.merged([phone, mac])
        #expect(merged?.places["a"]?.cursor.item == 3)
        #expect(merged?.places["b"] != nil)
        #expect(merged?.custom.isEmpty == true)
        // Выбранный свой маршрут удалён на другом устройстве — порядок книги.
        #expect(merged?.active == nil)
        let kept = ReadingRoutes.merged([ReadingRoutes(active: nil, activeUpdatedAt: old), ReadingRoutes(
            active: ReadingRoute(id: "author:x", kind: .author, title: "x", items: Self.route.items, spineCharacters: []),
            activeUpdatedAt: new)])
        #expect(kept?.active?.id == "author:x")
    }

    @Test("Хранилище маршрутов книги")
    func storage() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = LibraryStore(root: root)
        let id = UUID()
        #expect(await store.readingRoutes(for: id) == nil)
        let routes = ReadingRoutes(active: Self.route, activeUpdatedAt: Date(timeIntervalSince1970: 5))
        await store.saveReadingRoutes(routes, for: id)
        #expect(await store.readingRoutes(for: id) == routes)
        await store.saveReadingRoutes(ReadingRoutes(), for: id)
        #expect(await store.readingRoutes(for: id) == nil)
    }

    @Test("Статистика: переход по маршруту назад по книге — не возврат и не перечитывание")
    func trackerJump() {
        let start = Date(timeIntervalSince1970: 0)
        var tracker = ReadingTracker(bookID: UUID(), progression: 0.8, furthest: 0.8, now: start)
        tracker.jumped(to: 0.1, at: start.addingTimeInterval(30))
        tracker.pageTurned(forward: true, characters: 1000, progression: 0.1, at: start.addingTimeInterval(31))
        tracker.activity(at: start.addingTimeInterval(90))
        let spans = tracker.session.spans ?? []
        #expect(spans.reduce(0) { $0 + $1.returns } == 0)
        #expect(spans.reduce(0) { $0 + $1.rereadSeconds } == 0)
        #expect(tracker.session.charactersRead == 1000)
    }

    // MARK: - Модель

    @Test("Чья глава и время по модели: имя только из выборки, ответы — в кэше")
    func modelEngine() async throws {
        let model = ScriptedRouteModel()
        let cache = RouteCache(book: "b", root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let engine = RouteModelEngine(model: model, cache: cache, language: "en")
        let units = [
            Self.unit("u0", "One", [RouteSpan(spine: 0, start: 0, end: 10)]),
            Self.unit("u1", "Two", [RouteSpan(spine: 1, start: 0, end: 10)]),
            Self.unit("u2", "Three", [RouteSpan(spine: 2, start: 0, end: 10)]),
        ]
        let texts = ["u0": "Arya ran across the yard.", "u1": "Arya and Sansa argued.", "u2": "Years ago, Ned Stark rode south."]
        let names = [NameIndex.Entry(name: "Arya", stem: BookSearch.stem("Arya"), count: 10, firstSpine: 0, firstOffset: 0),
                     NameIndex.Entry(name: "Ned", stem: BookSearch.stem("Ned"), count: 4, firstSpine: 2, firstOffset: 10),
                     NameIndex.Entry(name: "Jon", stem: BookSearch.stem("Jon"), count: 4, firstSpine: 5, firstOffset: 0)]
        let owners = try await engine.owners(of: units, text: { texts[$0.id] ?? "" }, names: names, generate: true)
        // u2: модель назвала Джона, которого в выборке нет, — отброшено.
        #expect(owners == ["u0": "Arya", "u1": "Arya"])
        let asked = model.count
        let again = try await engine.owners(of: units, text: { texts[$0.id] ?? "" }, names: names, generate: false)
        #expect(again == owners)
        #expect(model.count == asked)

        let marks = try await engine.chronology(of: units, text: { texts[$0.id] ?? "" }, generate: true)
        #expect(marks["u2"] == .before(days: 7300))
        #expect(marks["u0"] == .main)
    }
}

/// Модель-подделка для маршрутов: отвечает по ключевым словам выборки.
final class ScriptedRouteModel: RecapLanguageModel, @unchecked Sendable {
    private let lock = NSLock()
    private var asked = 0
    var count: Int { lock.withLock { asked } }

    func stream(_ request: RecapRequest) -> AsyncThrowingStream<String, any Error> {
        lock.withLock { asked += 1 }
        let isTime = request.instructions.contains("TIME:")
        let answer: String
        if isTime {
            answer = request.prompt.contains("Years ago") ? "TIME: BEFORE 20 years" : "TIME: MAIN"
        } else if request.prompt.contains("Ned") {
            answer = "POV: Jon"
        } else {
            answer = "POV: Arya"
        }
        return AsyncThrowingStream { continuation in
            continuation.yield(answer)
            continuation.finish()
        }
    }
}
