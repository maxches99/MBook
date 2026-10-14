import Foundation
import MBookDomain
import MBookLibrary
import MBookTypeset
import Observation

/// Маршруты открытой книги (ADR-108): какие есть, какой выбран, где мы в нём и что
/// по нему прочитано. Один на читалку, живёт в `ReaderViewModel.routes`.
@MainActor
@Observable
public final class RouteController {
    @ObservationIgnored weak var reader: ReaderViewModel?

    /// Сохранённое: выбранный маршрут, места, свои маршруты.
    public private(set) var saved = ReadingRoutes()
    /// Выбранный маршрут; nil — порядок книги.
    public var active: ReadingRoute? { saved.active }
    @ObservationIgnored private(set) var navigator: RouteNavigator?
    /// Кусок маршрута на экране (или последний, где были, если ушли с маршрута).
    public private(set) var cursor: RouteCursor?
    /// Экран не на маршруте: перешли по оглавлению или поиску в чужую главу.
    public private(set) var isOffRoute = false
    /// Дошли до конца маршрута и нажали «дальше».
    public private(set) var isFinished = false
    /// Знак конца экрана в главе куска — для прогресса и прочитанного.
    private var screenEnd = 0

    // MARK: Книга для маршрутов

    /// Главы книги по оглавлению — из них собираются маршруты.
    public private(set) var units: [RouteUnit] = []
    /// Длины текста глав (файлов).
    public private(set) var lengths: [Int] = []
    public private(set) var isPreparing = false
    public private(set) var headingRoutes: [ReadingRoute] = []
    public private(set) var authorRoutes: [ReadingRoute] = []
    /// По модели — все найденные; видимые — `characterRoutes`.
    public private(set) var modelCharacterRoutes: [ReadingRoute] = []
    public private(set) var chronologyRoute: ReadingRoute?
    /// Показывать героев, которых читатель ещё не встретил (возможны спойлеры).
    public var showsAllCharacters = false
    /// Книга изменилась (заменили файл, разметили главы) — выбранный маршрут сброшен.
    public private(set) var notice: String?

    // MARK: Модель

    public enum Job: Equatable, Sendable {
        case idle
        case working(done: Int, total: Int)
        case done
        case failed(String)
    }

    public private(set) var availability: RecapAvailability = RecapModels.systemAvailability
    public private(set) var characterJob = Job.idle
    public private(set) var chronologyJob = Job.idle
    @ObservationIgnored private var engine: RouteModelEngine?
    @ObservationIgnored private var names: [NameIndex.Entry] = []
    @ObservationIgnored private var jobTask: Task<Void, Never>?
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var isLoaded = false

    public init() {}

    // MARK: - Состояние

    /// Сохранённые маршруты с диска — до первой страницы, чтобы листание сразу шло по маршруту.
    func loadSaved() async {
        guard let reader else { return }
        let stored = await reader.store.readingRoutes(for: reader.record.id) ?? ReadingRoutes()
        apply(stored)
        isLoaded = true
    }

    /// С другого устройства пришли маршруты: выбор и места — свежие.
    func reloadSaved() async {
        guard let reader, isLoaded else { return }
        let stored = await reader.store.readingRoutes(for: reader.record.id) ?? ReadingRoutes()
        guard stored != saved else { return }
        let activeChanged = stored.active?.id != saved.active?.id
        apply(stored)
        if activeChanged { reader.routeScreenChanged() }
    }

    private func apply(_ stored: ReadingRoutes) {
        var stored = stored
        if let active = stored.active, let key = reader?.record.layoutKey, active.bookKey != nil, active.bookKey != key {
            // Нарезка книги другая — куски указывали бы не туда.
            stored.active = nil
            notice = String(localized: "Книга изменилась — маршрут выбран заново: порядок книги.")
        }
        saved = stored
        navigator = stored.active.map(RouteNavigator.init)
        if navigator?.isEmpty == true { navigator = nil }
        if let navigator, let place = stored.places[navigator.route.id].flatMap(navigator.validated) {
            cursor = place.cursor
            screenEnd = place.offset
        } else {
            cursor = navigator?.first
            screenEnd = 0
        }
        isFinished = false
    }

    public var isActive: Bool { navigator != nil }

    /// «Маршрут: Арья · 3 из 24» — для панели.
    public var headline: String? {
        guard let navigator, let cursor else { return nil }
        if isOffRoute { return String(localized: "Маршрут: \(navigator.route.title) · вне маршрута") }
        let progress = navigator.progress(at: cursor, offset: screenEnd)
        return String(localized: "Маршрут: \(navigator.route.title) · \(progress.item) из \(progress.count)")
    }

    /// Прогресс по маршруту.
    public var progress: RouteProgress? {
        guard let navigator, let cursor else { return nil }
        return navigator.progress(at: cursor, offset: screenEnd)
    }

    /// Прочитанное по маршруту — граница спойлеров для пересказа и «Кто это?».
    public var coverage: RouteCoverage? {
        guard let navigator, let cursor else { return nil }
        return navigator.coverage(through: cursor, offset: screenEnd)
    }

    /// Доля книги, прочитанная по маршруту, — в запись книги вместо доли по spine.
    var bookFraction: Double? {
        guard let coverage, let route = navigator?.route else { return nil }
        return coverage.bookFraction(spineCharacters: route.spineCharacters)
    }

    // MARK: - Листание

    /// Что делать читалке на «дальше»/«назад».
    enum Turn: Equatable {
        case normal
        case jump(RouteCursor, spine: Int, offset: Int, fromEnd: Bool)
        /// Конец маршрута.
        case end
        /// Раньше начала маршрута.
        case start
    }

    func turn(forward: Bool, screen: RouteScreen) -> Turn {
        guard let navigator, let cursor, !isOffRoute else { return .normal }
        let step = forward
            ? navigator.forward(from: cursor, screenSpine: screen.spine, screenEnd: screen.end, lastPage: screen.isLastPage)
            : navigator.backward(from: cursor, screenSpine: screen.spine, screenStart: screen.start)
        switch step {
        case .normal: return .normal
        case .jump(let next, let spine, let offset, let fromEnd): return .jump(next, spine: spine, offset: offset, fromEnd: fromEnd)
        case .finished: return .end
        case .atStart: return .start
        }
    }

    /// Переход по маршруту начинается: курсор — сразу на цель (у Кортасара глава 131
    /// повторяется, и место само по себе не скажет, какая это из двух).
    func willJump(to target: RouteCursor) {
        cursor = target
        isOffRoute = false
    }

    func didReachEnd() {
        isFinished = true
    }

    /// Экран сменился: какой кусок маршрута на нём, прочитанное, место — на диск.
    func screenChanged(_ screen: RouteScreen) {
        guard let navigator else { return }
        isFinished = false
        if let found = navigator.locate(spine: screen.spine, start: screen.start, end: screen.end, near: cursor) {
            cursor = found
            isOffRoute = false
            screenEnd = screen.end
            scheduleSave(RoutePlace(cursor: found, offset: max(screen.anchor, navigator.span(at: found)?.start ?? 0)))
        } else {
            isOffRoute = true
        }
    }

    private func scheduleSave(_ place: RoutePlace) {
        guard let routeID = navigator?.route.id else { return }
        saved.places[routeID] = place
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            await self?.persist(notify: false)
        }
    }

    func persist(notify: Bool) async {
        saveTask?.cancel()
        saveTask = nil
        guard let reader else { return }
        await reader.store.saveReadingRoutes(saved, for: reader.record.id, notify: notify)
    }

    func close() {
        guard saveTask != nil else { return }
        let saved = saved
        if let reader {
            let store = reader.store, id = reader.record.id
            Task { await store.saveReadingRoutes(saved, for: id) }
        }
        saveTask?.cancel()
        jobTask?.cancel()
    }

    // MARK: - Выбор маршрута

    /// Читать по маршруту: с его сохранённого места или с начала. Место в порядке книги
    /// запоминается — «Порядок книги» вернёт к нему.
    public func activate(_ route: ReadingRoute) async {
        guard let reader, !route.items.isEmpty else { return }
        var route = route
        route.bookKey = reader.record.layoutKey
        let now = Date()
        if saved.active == nil, let here = reader.handoffLocator {
            saved.bookPlace = here
            saved.bookPlaceUpdatedAt = now
        }
        saved.active = route
        saved.activeUpdatedAt = now
        notice = nil
        let navigator = RouteNavigator(route: route)
        self.navigator = navigator
        isOffRoute = false
        isFinished = false
        let target: (cursor: RouteCursor, spine: Int, offset: Int)
        if let place = saved.places[route.id].flatMap(navigator.validated), let span = navigator.span(at: place.cursor) {
            target = (place.cursor, span.spine, place.offset)
        } else if let start = navigator.start(ofItem: 0) {
            target = start
        } else {
            return
        }
        cursor = target.cursor
        screenEnd = target.offset
        await persist(notify: true)
        await reader.routeGo(spine: target.spine, offset: target.offset)
    }

    /// Обратно к порядку книги — на место, с которого уходили на маршрут.
    public func deactivate() async {
        guard let reader, saved.active != nil else { return }
        saved.active = nil
        saved.activeUpdatedAt = Date()
        navigator = nil
        cursor = nil
        isOffRoute = false
        isFinished = false
        let place = saved.bookPlace
        await persist(notify: true)
        reader.routeScreenChanged()
        if let place { await reader.routeGo(spine: place.spineIndex, offset: place.characterOffset) }
    }

    /// К элементу выбранного маршрута — из оглавления маршрута.
    public func go(toItem item: Int) async {
        guard let reader, let navigator, let start = navigator.start(ofItem: item) else { return }
        willJump(to: start.cursor)
        screenEnd = start.offset
        await reader.routeGo(spine: start.spine, offset: start.offset)
    }

    /// Вернуться на маршрут — к последнему месту на нём.
    public func returnToRoute() async {
        guard let reader, let navigator, let cursor, let span = navigator.span(at: cursor) else { return }
        let offset = saved.places[navigator.route.id].map { min(max($0.offset, span.start), max(span.end - 1, span.start)) } ?? span.start
        willJump(to: cursor)
        await reader.routeGo(spine: span.spine, offset: offset)
    }

    /// Прогресс маршрута по сохранённому месту — для списка маршрутов.
    public func savedProgress(of route: ReadingRoute) -> RouteProgress? {
        let navigator = RouteNavigator(route: route)
        guard let place = saved.places[route.id].flatMap(navigator.validated) else { return nil }
        return navigator.progress(at: place.cursor, offset: place.offset)
    }

    // MARK: - Свои маршруты

    public var custom: [ReadingRoute] { saved.custom }

    /// Сохранить свой маршрут (новый или правку).
    public func save(custom route: ReadingRoute) async {
        var route = route
        route.updatedAt = Date()
        route.bookKey = reader?.record.layoutKey
        if let index = saved.custom.firstIndex(where: { $0.id == route.id }) {
            saved.custom[index] = route
        } else {
            saved.custom.append(route)
        }
        saved.deleted[route.id] = nil
        if saved.active?.id == route.id {
            // Правят тот, по которому читают: курсор мог уехать — с начала элемента на экране.
            saved.active = route
            saved.activeUpdatedAt = Date()
            navigator = RouteNavigator(route: route)
            cursor = navigator?.first
            reader?.routeScreenChanged()
        }
        await persist(notify: true)
    }

    public func delete(custom id: String) async {
        saved.custom.removeAll { $0.id == id }
        saved.deleted[id] = Date()
        saved.places[id] = nil
        if saved.active?.id == id {
            await deactivate()
            return
        }
        await persist(notify: true)
    }

    /// Новый свой маршрут из глав по порядку.
    public func makeCustom(title: String, units: [RouteUnit], id: String? = nil) -> ReadingRoute {
        CustomRoutes.make(title: title, items: units.map(\.item), spineCharacters: lengths, id: id ?? UUID().uuidString)
    }

    /// Файл маршрута во временной папке — для «Поделиться».
    public func exportFile(_ route: ReadingRoute) throws -> URL {
        guard let reader else { throw CocoaError(.fileWriteUnknown) }
        let file = RouteFile(route: route, units: units, title: reader.record.title, authors: reader.record.authors,
                             contentHash: reader.record.contentHash)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(file.suggestedFileName)
        try file.encoded().write(to: url, options: .atomic)
        return url
    }

    /// Принять файл маршрута. Возвращает, что сказать читателю.
    public func importFile(_ url: URL) async -> String {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        guard let reader, let data = try? Data(contentsOf: url) else { return String(localized: "Файл не открылся.") }
        let file: RouteFile
        do {
            file = try RouteFile.decode(data)
        } catch RouteFile.ReadError.newerVersion {
            return String(localized: "Маршрут сделан в более новой версии MBook.")
        } catch {
            return String(localized: "Это не файл маршрута.")
        }
        await prepare()
        guard let resolution = file.resolve(units: units, lengths: lengths, contentHash: reader.record.contentHash) else {
            return String(localized: "Ни одной главы маршрута в этой книге не нашлось — похоже, он для другой книги.")
        }
        await save(custom: resolution.route)
        if resolution.missing.isEmpty { return String(localized: "Маршрут «\(file.title)» добавлен.") }
        return String(localized: "Маршрут «\(file.title)» добавлен, не нашлось глав: \(resolution.missing.count).")
    }

    // MARK: - Сборка маршрутов

    /// Главы книги и маршруты, которые получаются без модели, плюс сохранённые ответы
    /// модели. Зовём при открытии оглавления или листа маршрутов.
    public func prepare() async {
        guard let reader, units.isEmpty, !isPreparing else { return }
        isPreparing = true
        defer { isPreparing = false }
        let search = reader.search
        let count = reader.spineCount
        // Якоря нужны только главам, на которые оглавление ссылается якорем.
        var anchored = Set<Int>()
        func walk(_ entries: [TOCEntry]) {
            for entry in entries {
                if entry.anchor != nil { anchored.insert(entry.spineIndex) }
                walk(entry.children)
            }
        }
        walk(reader.toc)
        var lengths: [Int] = []
        var anchors: [Int: [String: Int]] = [:]
        for spine in 0..<count {
            if Task.isCancelled { return }
            if anchored.contains(spine) {
                let chapter = await search.chapterAnchors(at: spine)
                lengths.append(chapter.text.utf16.count)
                anchors[spine] = chapter.anchors
            } else {
                lengths.append(await search.chapterText(at: spine).utf16.count)
            }
        }
        self.lengths = lengths
        let toc = reader.toc
        units = await Task.detached(priority: .userInitiated) {
            RouteUnits.make(toc: toc, lengths: lengths, anchors: anchors)
        }.value

        names = await reader.names()
        let stems = Set(names.map { $0.stem.lowercased() })
        headingRoutes = CharacterRoutes.byHeadings(units, nameStems: stems, spineCharacters: lengths)
        authorRoutes = await buildAuthorRoutes()
        await refreshModel()
        await loadModelResults(generate: false)
    }

    private func buildAuthorRoutes() async -> [ReadingRoute] {
        guard let reader, let work = AuthorRoutes.recognize(title: reader.record.title, authors: reader.record.authors) else {
            return []
        }
        switch work {
        case .hopscotch:
            var tails: [String: String] = [:]
            for unit in units {
                guard let last = unit.spans.last else { continue }
                let chapter: String = await reader.search.chapterText(at: last.spine)
                let text = chapter as NSString
                let end = min(last.end, text.length), start = max(min(last.start, end), end - 60)
                tails[unit.id] = text.substring(with: NSRange(location: start, length: end - start))
            }
            return AuthorRoutes.hopscotch(units, tails: tails, spineCharacters: lengths).map { [$0] } ?? []
        case .khazars:
            return AuthorRoutes.khazars(units, spineCharacters: lengths)
        }
    }

    /// Текст главы — из кэша поиска.
    nonisolated static func text(of unit: RouteUnit, search: BookSearchService) async -> String {
        var parts: [String] = []
        for span in unit.spans {
            let chapter: String = await search.chapterText(at: span.spine)
            let text = chapter as NSString
            let end = min(span.end, text.length), start = min(span.start, end)
            parts.append(text.substring(with: NSRange(location: start, length: end - start)))
        }
        return parts.joined(separator: "\n")
    }

    /// Маршруты по героям, которых показываем: из заголовков — все (они и так в
    /// оглавлении), по модели — только тех, кого читатель уже встретил.
    public var characterRoutes: [ReadingRoute] {
        guard headingRoutes.isEmpty else { return headingRoutes }
        guard !showsAllCharacters, let limit = reader?.recapLimit else { return modelCharacterRoutes }
        return modelCharacterRoutes.filter { route in
            guard let entry = names.first(where: { $0.name.lowercased() == route.title.lowercased() }) else { return false }
            return limit.contains(spine: entry.firstSpine, offset: entry.firstOffset)
        }
    }

    /// Скрыто героев, которых ещё не встречали.
    public var hiddenCharacters: Int {
        headingRoutes.isEmpty ? modelCharacterRoutes.count - characterRoutes.count : 0
    }

    // MARK: - Модель

    public var isModelVisible: Bool { !availability.isHidden }

    /// Проверить модель и язык книги.
    public func refreshModel() async {
        guard let reader else { return }
        let system = RecapModels.systemAvailability
        guard system == .available, let model = RecapModels.system() else {
            availability = system
            engine = nil
            return
        }
        let bookLanguage = await reader.recapBookLanguage()
        switch RecapLanguages.resolve(book: bookLanguage, interface: Bundle.main.preferredLocalizations,
                                      supported: RecapModels.supportedLanguages) {
        case .unsupportedBook(let code):
            availability = .unsupportedLanguage(code)
            engine = nil
        case .answer(let answer):
            availability = .available
            if engine == nil {
                engine = RouteModelEngine(model: model, cache: RouteCache(book: reader.record.layoutKey),
                                          language: bookLanguage ?? answer)
            }
        }
    }

    private func loadModelResults(generate: Bool) async {
        guard let engine, let reader else { return }
        let search = reader.search
        let text: @Sendable (RouteUnit) async -> String = { await RouteController.text(of: $0, search: search) }
        if headingRoutes.isEmpty, let owners = try? await engine.owners(of: units, text: text, names: names, generate: false),
           !owners.isEmpty {
            modelCharacterRoutes = CharacterRoutes.byAssignments(units, owners: owners, spineCharacters: lengths)
        }
        if let marks = try? await engine.chronology(of: units, text: text, generate: false), marks.count >= units.count / 2 {
            chronologyRoute = ChronologyRoutes.route(units, marks: marks, spineCharacters: lengths)
        }
    }

    public var isWorking: Bool {
        if case .working = characterJob { return true }
        if case .working = chronologyJob { return true }
        return false
    }

    /// Найти, чья какая глава, — моделью на устройстве, в фоне.
    public func findCharacters() {
        guard !isWorking else { return }
        guard availability.isAvailable, let engine, let reader else {
            characterJob = .failed(availability.message)
            return
        }
        characterJob = .working(done: 0, total: min(units.count, RouteModelEngine.maxUnits))
        let units = units, names = names, lengths = lengths, search = reader.search
        let onProgress: RouteModelEngine.Progress = { [weak self] done, total in
            Task { @MainActor in
                if case .working = self?.characterJob { self?.characterJob = .working(done: done, total: total) }
            }
        }
        jobTask = Task(priority: .utility) { [weak self] in
            do {
                let owners = try await engine.owners(of: units, text: { await RouteController.text(of: $0, search: search) },
                                                     names: names, generate: true, progress: onProgress)
                self?.modelCharacterRoutes = CharacterRoutes.byAssignments(units, owners: owners, spineCharacters: lengths)
                self?.characterJob = .done
            } catch is CancellationError {
                self?.characterJob = .idle
            } catch {
                self?.characterJob = .failed(RecapController.message(for: error))
            }
            self?.jobTask = nil
        }
    }

    /// Оценить время действия глав — моделью, в фоне.
    public func estimateChronology() {
        guard !isWorking else { return }
        guard availability.isAvailable, let engine, let reader else {
            chronologyJob = .failed(availability.message)
            return
        }
        chronologyJob = .working(done: 0, total: min(units.count, RouteModelEngine.maxUnits))
        let units = units, lengths = lengths, search = reader.search
        let onProgress: RouteModelEngine.Progress = { [weak self] done, total in
            Task { @MainActor in
                if case .working = self?.chronologyJob { self?.chronologyJob = .working(done: done, total: total) }
            }
        }
        jobTask = Task(priority: .utility) { [weak self] in
            do {
                let marks = try await engine.chronology(of: units, text: { await RouteController.text(of: $0, search: search) },
                                                        generate: true, progress: onProgress)
                let route = ChronologyRoutes.route(units, marks: marks, spineCharacters: lengths)
                self?.chronologyRoute = route
                self?.chronologyJob = route == nil
                    ? .failed(String(localized: "По оценке модели порядок времени совпадает с порядком книги."))
                    : .done
            } catch is CancellationError {
                self?.chronologyJob = .idle
            } catch {
                self?.chronologyJob = .failed(RecapController.message(for: error))
            }
            self?.jobTask = nil
        }
    }

    public func cancelJob() {
        jobTask?.cancel()
    }
}

/// Экран читалки в единицах маршрута: глава, начало и конец экрана в знаках главы.
struct RouteScreen: Equatable {
    var spine: Int
    var start: Int
    var end: Int
    /// Место чтения (якорь) — его и сохраняем.
    var anchor: Int
    var isLastPage: Bool
}
