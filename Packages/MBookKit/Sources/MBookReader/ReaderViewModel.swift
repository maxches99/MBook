import CoreGraphics
import Foundation
import MBookDomain
import MBookLibrary
import MBookExport
import MBookFormatEPUB
import MBookTypeset
import Observation
import os

/// Состояние открытой книги. Один экземпляр на сцену читалки.
@MainActor
@Observable
public final class ReaderViewModel {
    public struct Position: Equatable {
        public var spineIndex: Int
        public var pageIndex: Int
    }

    /// Запись, с которой открыли книгу; место в ней обновляется из библиотеки перед
    /// первой страницей — `LibraryStore.open` мог перенести его в новую нарезку (ADR-061).
    public private(set) var record: BookRecord
    public private(set) var chapter: TypesetService.Chapter?
    public private(set) var position = Position(spineIndex: 0, pageIndex: 0)
    public private(set) var isLoading = true
    public private(set) var errorMessage: String?
    public private(set) var toc: [TOCEntry] = []
    public private(set) var progression: Double = 0

    /// Подсвеченный кусок текущей главы (совпадение из поиска), в координатах
    /// строки вёрстки — вместе с мягкими переносами.
    public private(set) var highlight: NSRange?
    public private(set) var searchHits: [SearchHit] = []
    public private(set) var isSearching = false
    public private(set) var searchProgress: Double = 0
    public private(set) var searchIsTruncated = false
    public private(set) var searchQuery = ""
    /// Номер результата, к которому перешли, — для кнопок «предыдущий/следующий».
    public private(set) var currentHitIndex: Int?

    /// Откуда уходили по внутренним ссылкам — для кнопки «Назад».
    public struct BackEntry: Equatable {
        public let locator: ReadingLocator
        public let chapterTitle: String
        public let page: Int
    }

    public private(set) var backStack: [BackEntry] = []

    /// Закладки и цитаты книги.
    public private(set) var annotations = BookAnnotations() {
        didSet {
            // Подсказки над словами знают словарик: выученное не подсказывают (ADR-065).
            if annotations.words != oldValue.words { wordWise.setVocabulary(annotations.words) }
        }
    }
    /// Цитаты текущей главы с диапазонами в строке вёрстки — для отрисовки и попадания.
    public private(set) var chapterHighlights: [(highlight: Highlight, range: NSRange)] = []
    private var annotationsLoaded = false
    private let backStackLimit = 20

    /// Слои чужих заметок (ADR-063): лежат отдельно от ваших, в тексте — подчёркиванием.
    public private(set) var layers: [NotesLayer] = []
    /// Диапазоны цитат видимых слоёв в текущей главе, в строке вёрстки.
    public private(set) var layerRanges: [NSRange] = []
    public var visibleLayers: [NotesLayer] { layers.filter { !$0.isHidden } }

    /// Пометки друзей на полях без спойлеров (ADR-098).
    public let club: BookClubReader
    /// Маршруты чтения (ADR-108): своя последовательность глав поверх порядка книги.
    public let routes = RouteController()
    /// Идёт переход по маршруту: время до него — прежнему месту, а не «возврат назад».
    @ObservationIgnored var routeJumping = false
    /// «Что изменилось» в новой версии книги (ADR-111): полосы на полях, переходы.
    public let versionChanges: VersionChangesReader
    /// Значок ветки друзей и диапазон её текста в строке вёрстки текущей главы.
    public struct ClubMarkRange: Hashable, Sendable {
        public let mark: BookClubReader.Mark
        public let range: NSRange
    }

    /// Видимые значки друзей в текущей главе.
    public private(set) var clubMarks: [ClubMarkRange] = []

    /// Прочтения книги (ADR-099): последнее — нынешнее.
    public private(set) var passes: [ReadingPass] = []
    /// «Я при прошлом чтении»: отметки предыдущего прочтения и какие цитаты — прошлые.
    public private(set) var pastLayer: PastReading.Layer?
    /// Цитаты прошлых прочтений в текущей главе — приглушённым стилем, если слой включён.
    public private(set) var pastRanges: [(highlight: Highlight, range: NSRange)] = []
    /// Отметки прошлого прочтения на полях текущей главы.
    public private(set) var pastMarks: [PastMark] = []
    /// Предложить «Начать перечитывание?»: книга дочитана, а читатель — в её начале.
    public private(set) var offersReread = false
    /// Нынешнее прочтение уже дочитано (отметкой или до конца книги).
    private var currentPassFinished = false
    /// Слой прошлого прочтения включён — у каждой книги свой выбор на этом устройстве;
    /// на перечитывании по умолчанию включён.
    public var showsPastReading: Bool {
        didSet {
            guard showsPastReading != oldValue else { return }
            UserDefaults.standard.set(!showsPastReading, forKey: Self.pastHiddenKey(record.id))
            recomputeChapterHighlights()
        }
    }

    /// Дочитали: листнули дальше последней страницы — пора показать «Конец книги».
    public private(set) var reachedEnd = false

    public func dismissEnd() {
        reachedEnd = false
    }

    /// Отметить прочитанной с оценкой и отзывом.
    public func finish(rating: Int?, review: String?) async {
        await store.setFinished(bookID: record.id, rating: rating, review: review)
        currentPassFinished = true
        if let fresh = await store.book(id: record.id) { record = fresh }
    }

    /// Следующая книга серии на полке, если есть.
    public func nextInSeries() async -> BookRecord? {
        let books = await store.books()
        let current = books.first { $0.id == record.id } ?? record
        return Shelf.nextInSeries(after: current, in: books)
    }

    /// Линейка: строка экрана, которую не приглушаем. Считается сквозь колонки
    /// разворота; -1 — последняя строка (пришли на страницу листанием назад).
    public private(set) var rulerLine = 0
    private var rulerPosition: Position?

    /// Строка линейки на текущем экране: на новом экране — первая.
    public var currentRulerLine: Int { rulerPosition == position ? rulerLine : 0 }

    /// Линейка на строку вперёд или назад в пределах экрана. false — линейка
    /// у края: пора листать (перелистывание само поставит её на первую или
    /// последнюю строку нового экрана).
    public func stepRuler(forward: Bool, lineCount: Int) -> Bool {
        guard lineCount > 0 else { return false }
        var line = currentRulerLine
        if line < 0 { line = lineCount - 1 }
        let next = forward ? line + 1 : line - 1
        guard next >= 0, next < lineCount else { return false }
        rulerLine = next
        rulerPosition = position
        return true
    }

    /// То же, но у края сразу листает — без анимации (Mac).
    public func moveRuler(forward: Bool, lineCount: Int) async {
        guard !stepRuler(forward: forward, lineCount: lineCount) else { return }
        _ = forward ? await goToNextPage() : await goToPreviousPage()
    }

    /// После перелистывания вперёд линейка — на первой строке, назад — на последней.
    private func placeRuler(forward: Bool) {
        rulerLine = forward ? 0 : -1
        rulerPosition = position
    }

    /// Место чтения с другого устройства, свежее здешнего, — для плашки
    /// «На Mac вы дальше · Перейти».
    public private(set) var remoteProgress: (locator: ReadingLocator, device: String)?
    /// Что записано как место чтения: пишем только сдвиг, иначе открыть и
    /// закрыть книгу значило бы перебить более свежее место с другого устройства.
    private var savedPosition: (spineIndex: Int, offset: Int)?
    private var syncObserver: (any NSObjectProtocol)?

    public var settings: ReaderSettings {
        didSet {
            guard settings != oldValue else { return }
            // Тема, листание и зоны тапов — только перерисовка; пересборка нужна,
            // когда меняется то, от чего зависит разбивка на страницы.
            guard settings.layout != oldValue.layout else {
                Task { await service.update(settings: settings, columnSize: columnSize) }
                return
            }
            settingsTask?.cancel()
            settingsTask = Task { await applySettings() }
        }
    }

    /// Страницы по главам из фоновой индексации (и с диска). Когда известны все —
    /// работает сквозная нумерация «стр. 1234 из 4812».
    public private(set) var bookPageCounts: [Int: Int] = [:]
    private var indexTask: Task<Void, Never>?

    private var settingsTask: Task<Void, Never>?
    /// Место чтения, за которое держимся при пересборке: начало страницы, до которой
    /// читатель дошёл сам. Пересборка его не трогает — иначе каждая смена кегля
    /// брала бы за якорь начало новой страницы, и место сползало бы на страницу
    /// за шаг (проверено на «Heart and soul»: пять нажатий «−» — минус пять страниц).
    private var readingAnchor: ReadingLocator?
    /// Счётчик, а не флаг: пересборки из серии изменений могут накладываться.
    private var relayoutDepth = 0

    let document: any BookDocument
    public let store: LibraryStore
    private let service: TypesetService
    private var columnSize: CGSize
    /// Колонок на экране: 2 — разворот на iPad в альбомной ориентации.
    public private(set) var columns = 1
    /// Сколько места слева в шапке занимают кнопки окна iPadOS («светофор»):
    /// кнопку «назад» сдвигаем, чтобы она не оказалась под ними.
    public var windowControlsInset: CGFloat = 0
    private var characterTotals: [Int] = []
    private var totalCharacters: Int = 1
    private var saveTask: Task<Void, Never>?
    private var searchTask: Task<Void, Never>?
    let search: BookSearchService
    /// Перевод под абзацем (ADR-050).
    public let interlinear: InterlinearController
    /// Подсказки над трудными словами (ADR-065).
    public let wordWise: WordWiseController
    /// Комментарий к реалиям русской классики (ADR-120).
    public let realia: RealiaController
    /// Список литературы и ссылки на него в тексте (ADR-118).
    public let references = ReferenceController()
    /// Интервал «Первая страница»: от создания читалки до первой отрисовки.
    private var openInterval: OSSignpostIntervalState?

    public init(record: BookRecord, document: any BookDocument, store: LibraryStore, settings: ReaderSettings) {
        self.record = record
        self.document = document
        self.store = store
        self.settings = settings
        showsPastReading = !UserDefaults.standard.bool(forKey: Self.pastHiddenKey(record.id))
        openInterval = Trace.signposter.beginInterval("Первая страница", id: Trace.signposter.makeSignpostID())
        let initialColumn = CGSize(width: 320, height: 520)
        columnSize = initialColumn
        service = TypesetService(
            document: document,
            settings: settings,
            columnSize: initialColumn,
            bookKey: record.layoutKey,
            diskCache: PaginationCache()
        )
        search = BookSearchService(document: document, settings: settings)
        club = BookClubReader(store: store, record: record)
        versionChanges = VersionChangesReader(store: store, bookID: record.id)
        interlinear = InterlinearController(
            bookID: record.id,
            bookKey: record.layoutKey,
            sourceLanguage: record.language ?? document.metadata.language,
            service: service
        )
        wordWise = WordWiseController(
            bookID: record.id,
            sourceLanguage: record.language ?? document.metadata.language,
            service: service,
            broker: interlinear.broker
        )
        realia = RealiaController(
            bookID: record.id,
            language: record.language ?? document.metadata.language,
            year: record.year,
            tags: record.tags ?? [],
            authors: record.authors.isEmpty ? document.metadata.authors : record.authors
        )
        toc = document.toc
        savedPosition = record.locator.map { ($0.spineIndex, $0.characterOffset) }

        var running = 0
        characterTotals = document.spine.map { item in
            defer { running += max(item.characterCount, 1) }
            return running
        }
        totalCharacters = max(running, 1)
        club.sizes = document.spine.map(\.characterCount)
        club.chapterText = { [search] index in await search.chapterText(at: index) }
        club.ownHighlights = { [weak self] in self?.annotations.highlights ?? [] }
        club.onChange = { [weak self] in self?.recomputeChapterHighlights() }
        routes.reader = self
        versionChanges.onChange = { [weak self] in self?.recomputeChapterHighlights() }
        realia.chapterText = { [search] index in await search.chapterText(at: index) }
        realia.names = { [search] in await search.names() }
        realia.chapterTitle = { [weak self] spine in self?.title(forSpineIndex: spine) ?? "" }
        realia.limit = { [weak self] in self?.recapLimit }
        realia.detectLanguage = { [weak self] in await self?.recapBookLanguage() }

        interlinear.onChapterUpdated = { [weak self] spine in
            // Пришёл перевод главы на экране: перевёрстка держится за якорь чтения.
            guard let self, !self.isClosed, self.chapter != nil, spine == self.position.spineIndex else { return }
            await self.relayout()
        }
        interlinear.onLayoutChanged = { [weak self] in
            guard let self, !self.isClosed, self.chapter != nil else { return }
            await self.relayout()
            self.startIndexing()
        }
        // Режим подсказок включили или выключили: зазор между строками другой — страницы
        // пересчитываются, место держится якорем чтения.
        wordWise.onLayoutChanged = { [weak self] in
            guard let self, !self.isClosed, self.chapter != nil else { return }
            await self.relayout()
            self.startIndexing()
        }
    }

    public var title: String { record.title }

    /// EPUB 3 со встроенной озвучкой (ADR-078) — для «Слушать озвучку»; иначе nil.
    /// Книга-макет (фиксированная вёрстка) открывается не здесь.
    public var mediaOverlayDocument: EPUBDocument? {
        (document as? EPUBDocument).flatMap { $0.hasMediaOverlay ? $0 : nil }
    }

    /// Знаков по главам — для сопоставления с переводом.
    public var spineSizes: [Int] { document.spine.map(\.characterCount) }

    /// Страница нарисована. Первая отрисовка закрывает интервал открытия книги.
    public func pageDrawn() {
        guard let interval = openInterval else { return }
        openInterval = nil
        Trace.signposter.endInterval("Первая страница", interval)
        Trace.memory("книга открыта")
    }

    public var pages: [PageBox] { chapter?.pages ?? [] }

    /// Первая страница разворота, в который попадает позиция. В позиции хранится
    /// сама страница цели (совпадение, сноска, закладка): при повороте iPad
    /// разворот пересчитывается, а цель остаётся на экране.
    public var spreadStart: Int { Self.spreadStart(position.pageIndex, columns: columns) }

    public static func spreadStart(_ pageIndex: Int, columns: Int) -> Int {
        max(0, pageIndex - pageIndex % max(columns, 1))
    }

    /// Первая страница экрана — по ней считаются место чтения, закладки и прогресс.
    public var currentPage: PageBox? {
        guard let chapter, chapter.pages.indices.contains(spreadStart) else { return nil }
        return chapter.pages[spreadStart]
    }

    /// Страницы экрана: одна или две. Глава всегда начинается с левой колонки,
    /// поэтому последний разворот главы может быть неполным.
    public var currentPages: [PageBox] {
        guard let chapter else { return [] }
        return Self.spread(of: chapter, at: spreadStart, columns: columns)
    }

    public static func spread(of chapter: TypesetService.Chapter, at start: Int, columns: Int) -> [PageBox] {
        guard chapter.pages.indices.contains(start) else { return [] }
        return Array(chapter.pages[start..<min(start + max(columns, 1), chapter.pages.count)])
    }

    /// Диапазон всего экрана в строке вёрстки: от начала первой страницы до конца последней.
    public var visibleRange: NSRange? {
        guard let first = currentPages.first, let last = currentPages.last else { return nil }
        return NSRange(location: first.range.location,
                       length: last.range.location + last.range.length - first.range.location)
    }

    public var pageLabel: String {
        guard let chapter, !chapter.pages.isEmpty else { return "" }
        let last = spreadStart + max(currentPages.count, 1)
        let current = last - spreadStart > 1 ? "\(spreadStart + 1)–\(last)" : "\(spreadStart + 1)"
        return "\(current) / \(chapter.pages.count)"
    }

    /// Сквозной номер страницы, когда индексация закончена.
    public var bookPage: (current: Int, total: Int)? {
        guard !document.spine.isEmpty, bookPageCounts.count == document.spine.count, chapter != nil else { return nil }
        let before = (0..<position.spineIndex).reduce(0) { $0 + (bookPageCounts[$1] ?? 0) }
        let total = bookPageCounts.values.reduce(0, +)
        return (min(before + spreadStart + 1, total), total)
    }

    /// Страниц до конца главы — как в Apple Books, пока полной нумерации нет.
    public var pagesLeftInChapter: Int? {
        guard let chapter, !chapter.pages.isEmpty else { return nil }
        return max(0, chapter.pages.count - spreadStart - max(currentPages.count, 1))
    }

    /// Подпись для подвала страницы.
    public var footerLabel: String {
        if let page = bookPage {
            let shown = currentPages.count
            if shown > 1 { return String(localized: "\(page.current)–\(min(page.current + shown - 1, page.total)) из \(page.total)") }
            return String(localized: "\(page.current) из \(page.total)")
        }
        guard let left = pagesLeftInChapter else { return "" }
        return left == 0 ? String(localized: "Последняя страница главы") : String(localized: "\(left) стр. до конца главы")
    }

    /// Короткая подпись рядом с ползунком: сквозной номер или страница главы.
    public var footerLabelShort: String {
        if let page = bookPage {
            let last = min(page.current + max(currentPages.count, 1) - 1, page.total)
            return last > page.current ? "\(page.current)–\(last)/\(page.total)" : "\(page.current)/\(page.total)"
        }
        return pageLabel.replacingOccurrences(of: " ", with: "")
    }

    /// Фоновый подсчёт страниц всей книги. Перезапускается после смены макета.
    private func startIndexing() {
        bookPageCounts = [:]
        runIndexing()
    }

    private func runIndexing() {
        indexTask?.cancel()
        indexTask = Task(priority: .utility) { [service, weak self] in
            await service.indexBook { progress in
                await MainActor.run { self?.bookPageCounts = progress.pageCounts }
            }
        }
    }

    /// Приложение ушло в фон: вёрстка всей книги не должна греть телефон, пока
    /// его не читают (ARCHITECTURE §4.6). Посчитанное остаётся в кэше.
    public func suspendIndexing() {
        indexTask?.cancel()
        indexTask = nil
    }

    /// Вернулись — считаем дальше с той главы, где остановились.
    public func resumeIndexing() {
        guard !isClosed, indexTask == nil, chapter != nil,
              bookPageCounts.count < document.spine.count else { return }
        runIndexing()
    }

    private var isClosed = false

    /// Книгу закрыли: фоновая работа больше не нужна.
    public func close() {
        isClosed = true
        club.close()
        references.close()
        routes.close()
        interlinear.stop()
        wordWise.stop()
        realia.stop()
        if let syncObserver { NotificationCenter.default.removeObserver(syncObserver) }
        syncObserver = nil
        indexTask?.cancel()
        indexTask = nil
        tracker?.pause(at: Date())
        saveSession()
        // Напоминание дневника (ADR-094) решает само, стоит ли сессия пары слов.
        if let session = tracker?.session, session.isMeaningful {
            NotificationCenter.default.post(name: .readingSessionEnded, object: nil, userInfo: [
                "seconds": session.activeSeconds, "bookID": record.id, "title": record.title,
            ])
        }
    }

    // MARK: - Статистика чтения

    private var tracker: ReadingTracker?
    /// Прошлые сессии: этой книги — для её темпа, всех — пока своих мало.
    private var bookSessions: [ReadingSession] = []
    private var allSessions: [ReadingSession] = []
    private var sessionSaveTask: Task<Void, Never>?

    private func startTracking() async {
        let sessions = await store.readingSessions()
        allSessions = sessions
        bookSessions = sessions.filter { $0.bookID == record.id }
        await preparePasses()
        // Самое дальнее место прошлых сессий: время позади него — перечитывание (ADR-060).
        // Только нынешнего прочтения (ADR-099): перечитывание книги целиком — не
        // «перечитывание» участков, а новое чтение.
        // По маршруту (ADR-108) место прыгает по книге — «позади самого дальнего» не значит «перечитывает».
        let furthest = routes.isActive ? nil
            : currentPassSessions(bookSessions).map { max($0.startProgression, $0.endProgression) }.max()
        tracker = ReadingTracker(bookID: record.id, progression: progression, furthest: furthest, now: Date())
        await store.saveOutline(outline, for: record.id)
    }

    /// Главы в долях книги — для тепловой карты; карточка книги берёт их с диска.
    public var outline: BookOutline {
        BookOutline(spineCharacters: document.spine.map(\.characterCount), toc: toc)
    }

    /// Тепловая карта книги с текущей сессией и цитатами, какие они сейчас (ADR-060).
    public func heatmap() async -> BookHeatmap {
        let stored = await store.readingSessions()
        var sessions = stored.filter { $0.bookID == record.id }
        if let current = tracker?.session, current.isMeaningful {
            sessions.removeAll { $0.id == current.id }
            sessions.append(current)
        }
        // На перечитывании — карта нынешнего прочтения; прошлое — в сравнении (ADR-099).
        let notes = passes.count > 1 ? ReadingPasses.annotations(annotations, pass: passes.count - 1, in: passes) : annotations
        return BookHeatmap.build(
            sessions: currentPassSessions(sessions), outline: outline, annotations: notes,
            usualPace: ReadingStats.charactersPerSecond(stored)
        )
    }

    private func notePageTurn(forward: Bool, characters: Int) {
        tracker?.pageTurned(forward: forward, characters: characters, progression: progression, at: Date())
        scheduleSessionSave()
    }

    /// Тап, панели, выделение — читатель здесь, время идёт.
    public func noteActivity() {
        tracker?.activity(at: Date())
    }

    /// Приложение ушло в фон: время чтения останавливается, сессия сохраняется.
    public func pauseTracking() {
        tracker?.pause(at: Date())
        saveSession()
    }

    public func resumeTracking() {
        tracker?.resume(at: Date())
    }

    // MARK: - Быстрое чтение по слову (ADR-079)

    /// Глав в книге.
    public var spineCount: Int { document.spine.count }

    /// Следующая глава при чтении подряд: главу вне основного потока (`linear="no"`,
    /// FORMATS §1.2) пропускаем, если читаем не её саму.
    public func nextReadingSpine(after spine: Int) -> Int? { document.spine.readingIndex(after: spine) }

    /// Предыдущая глава при чтении подряд — по тому же правилу.
    public func previousReadingSpine(before spine: Int) -> Int? { document.spine.readingIndex(before: spine) }

    /// Язык текста — для слов и слогов быстрого чтения.
    public var textLanguage: String? { record.language ?? document.metadata.language }

    /// Сверстанная глава для быстрого чтения: та же строка, что на странице, поэтому
    /// смещения кадров — смещения читателя. Текущая глава — без повторной вёрстки.
    public func typesetChapter(at index: Int) async -> TypesetChapter? {
        guard document.spine.indices.contains(index) else { return nil }
        if let chapter, chapter.typeset.spineIndex == index { return chapter.typeset }
        return try? await service.chapter(at: index).typeset
    }

    /// Дерево главы — атлас ищет в нём рисунок-карту (ADR-101).
    func chapterNode(at index: Int) async -> DocumentNode? {
        guard document.spine.indices.contains(index) else { return nil }
        return try? await document.content(of: document.spine[index])
    }

    /// Байты картинки книги — рисунок-карта атласа.
    public func resourceData(_ identifier: String) async -> Data? {
        try? await document.resource(ResourceRef(identifier))
    }

    /// Быстрое чтение началось: время дальше — активное с пометкой режима, но не
    /// участкам книги (тепловая карта) и не темпу.
    public func beginRapidReading() {
        tracker?.rapidReading(true, at: Date())
    }

    /// Быстрое чтение кончилось: время снова идёт обычному чтению.
    public func endRapidReading() {
        let now = Date()
        tracker?.rapidReading(false, at: now)
        tracker?.resume(at: now)
        scheduleSessionSave()
    }

    /// Чтение вслух началось или кончилось: время сессии — с пометкой (ADR-094).
    public func setReadingAloud(_ on: Bool) {
        let now = Date()
        tracker?.readingAloud(on, at: now)
        if !on { tracker?.resume(at: now) }
        scheduleSessionSave()
    }

    /// Кадры идут — читатель читает, хотя экрана не касается.
    public func noteRapidActivity() {
        tracker?.activity(at: Date())
        scheduleSessionSave()
    }

    /// Сессию пишем по ходу чтения, не чаще раза в 20 секунд: если приложение
    /// выгрузят, потеряется не больше.
    private func scheduleSessionSave() {
        guard sessionSaveTask == nil else { return }
        sessionSaveTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(20))
            guard !Task.isCancelled else { return }
            self?.saveSession()
        }
    }

    private func saveSession() {
        sessionSaveTask?.cancel()
        sessionSaveTask = nil
        guard var session = tracker?.session else { return }
        session.endProgression = progression
        let store = store
        Task { await store.record(session) }
    }

    /// Темп, символов в секунду: сначала по этой книге с текущей сессией,
    /// потом по всем книгам. Пока данных мало — nil, и оценки не показываются.
    public var charactersPerSecond: Double? {
        let current = tracker.map { [$0.session] } ?? []
        return ReadingStats.charactersPerSecond(bookSessions + current)
            ?? ReadingStats.charactersPerSecond(allSessions + current)
    }

    /// Секунд до конца главы: остаток текста главы известен точно.
    public var chapterTimeLeft: Double? {
        guard let pace = charactersPerSecond, pace > 0, let chapter, let range = visibleRange else { return nil }
        let remaining = chapter.typeset.plainLength
            - chapter.typeset.plainOffset(for: range.location + range.length)
        return Double(max(remaining, 0)) / pace
    }

    /// Секунд до конца книги: страниц осталось × символов на странице этой главы.
    public var bookTimeLeft: Double? {
        guard let pace = charactersPerSecond, pace > 0, let page = bookPage,
              let chapter, !chapter.pages.isEmpty else { return nil }
        let perPage = Double(chapter.typeset.plainLength) / Double(chapter.pages.count)
        return Double(max(page.total - page.current - currentPages.count + 1, 0)) * perPage / pace
    }

    /// Что показывает подвал: переключается тапом по нему, как в Apple Books.
    public enum FooterMode: String, CaseIterable {
        case page, chapterLeft, bookLeft
        /// План к сроку на сегодня (ADR-088) — только у книги со сроком.
        case deadline
        /// Страница бумажного издания (ADR-097) — только у книги с отметками страниц.
        case paperPage
    }

    public var footerMode: FooterMode = FooterMode(
        rawValue: UserDefaults.standard.string(forKey: "reader.footerMode") ?? ""
    ) ?? .page {
        didSet { UserDefaults.standard.set(footerMode.rawValue, forKey: "reader.footerMode") }
    }

    public func cycleFooterMode() {
        let all = FooterMode.allCases.filter { mode in
            switch mode {
            case .deadline: record.deadline != nil
            case .paperPage: !(record.paperEdition?.isEmpty ?? true)
            default: true
            }
        }
        footerMode = all[((all.firstIndex(of: footerMode) ?? -1) + 1) % all.count]
    }

    // MARK: - Срок (ADR-088)

    /// План к сроку с текущей сессией: темп — тот же, что у «до конца книги»,
    /// знаки — всей книги, место — сейчас. Нет срока — nil.
    public var deadlinePlan: DeadlinePlan? {
        guard let deadline = record.deadline else { return nil }
        var sessions = allSessions
        if let current = tracker?.session {
            sessions.removeAll { $0.id == current.id }
            sessions.append(current)
        }
        var book = record
        book.progression = progression
        let characters = document.spine.reduce(0) { $0 + $1.characterCount }
        return DeadlinePlan.make(
            deadline: deadline, progression: progression, isFinished: record.finishedAt != nil,
            dayStart: DeadlinePlan.dayStart(deadline: deadline, progression: progression,
                                            sessions: sessions.filter { $0.bookID == record.id }),
            secondsPerBook: DeadlinePlan.secondsPerBook(book, characters: characters > 0 ? characters : nil, sessions: sessions)
        )
    }

    /// Срок поставили или сняли из читалки: хранилище уже записало, здесь — для подвала.
    public func deadlineChanged(_ deadline: ReadingDeadline?) {
        record.deadline = deadline
        if deadline == nil, footerMode == .deadline { footerMode = .page }
        if deadline != nil { footerMode = .deadline }
    }

    /// Подпись подвала в выбранном режиме. Если оценки ещё нет (мало прочитано
    /// или книга не проиндексирована) — честно говорим, что считаем.
    public var footerText: String {
        switch footerMode {
        case .page:
            return footerLabel
        case .chapterLeft:
            guard let seconds = chapterTimeLeft else {
                return charactersPerSecond == nil ? String(localized: "Узнаю ваш темп чтения…") : footerLabel
            }
            return seconds < 60 ? String(localized: "Меньше минуты до конца главы") : String(localized: "\(ReadingStats.duration(seconds)) до конца главы")
        case .bookLeft:
            guard let seconds = bookTimeLeft else {
                if charactersPerSecond == nil { return String(localized: "Узнаю ваш темп чтения…") }
                return bookPage == nil ? String(localized: "Считаю страницы книги…") : footerLabel
            }
            return String(localized: "\(ReadingStats.duration(seconds)) до конца книги")
        case .deadline:
            guard let plan = deadlinePlan else { return footerLabel }
            return plan.isActive ? "\(plan.todayText) · \(plan.statusText)" : plan.summary
        case .paperPage:
            guard let estimate = paperPageEstimate else { return footerLabel }
            return String(localized: "\(estimate.text) в бумажной книге")
        }
    }

    // MARK: - Бумажное издание (ADR-097)

    /// Документ книги — для поиска места по бумажной странице без индекса.
    public var bookDocument: any BookDocument { document }

    /// Оценка страницы бумажного издания для места на экране; нет отметок — nil.
    public var paperPageEstimate: PaperPageEstimate? {
        record.paperEdition?.estimate(at: progression)
    }

    /// Доля книги для знака `offset` главы `spine` — так же, как её считает подвал
    /// (`updateProgress`): по весам глав, внутри главы — по доле её текста.
    public func bookProgression(spine: Int, offset: Int) -> Double {
        guard document.spine.indices.contains(spine), characterTotals.indices.contains(spine) else { return progression }
        let weight = max(document.spine[spine].characterCount, 1)
        let length = chapter.flatMap { $0.typeset.spineIndex == spine ? $0.typeset.plainLength : nil } ?? weight
        let inside = min(max(Double(offset) / Double(max(length, 1)), 0), 1)
        return min(max((Double(characterTotals[spine]) + Double(weight) * inside) / Double(totalCharacters), 0), 1)
    }

    /// Отметить: место `spine`/`offset` — страница `page` бумажной книги.
    public func markPaperPage(_ page: Int, spine: Int, offset: Int) async {
        let calibration = PaperPageCalibration(
            spineIndex: spine, characterOffset: offset, progression: bookProgression(spine: spine, offset: offset), page: page
        )
        if let edition = await store.addPaperCalibration(bookID: record.id, calibration) {
            record.paperEdition = edition
        }
    }

    public func removePaperCalibration(_ id: UUID) async {
        guard let edition = await store.removePaperCalibration(bookID: record.id, id: id) else { return }
        record.paperEdition = edition
        if edition.isEmpty, footerMode == .paperPage { footerMode = .page }
    }

    public var chapterTitle: String { title(forSpineIndex: position.spineIndex) }

    /// Язык книги — для голоса чтения вслух.
    public var bookLanguage: String? { document.metadata.language }

    /// Предложение, которое сейчас читается вслух: глава и диапазон в её строке вёрстки.
    public var speechRange: (spineIndex: Int, range: NSRange)? {
        didSet { onSpeechMoved?() }
    }

    // MARK: - Читать вместе (ADR-100)

    /// Отметки сессии SharePlay поверх страницы и её действия.
    public let together = ReadTogetherOverlay()
    /// Страница на экране сменилась (листание, переход, пересборка) — ведущий шлёт место.
    @ObservationIgnored public var onPageMoved: (@MainActor () -> Void)?
    /// Сменилось читаемое вслух предложение — ведущий шлёт указку.
    @ObservationIgnored public var onSpeechMoved: (@MainActor () -> Void)?

    /// Начало страницы на экране — то, что ведущий отправляет участникам: не якорь
    /// чтения (он держится за цель перехода), а именно первая строка экрана.
    public var pageStartLocator: ReadingLocator? { currentLocator() }

    /// Что видно на экране, в тексте главы и в доле книги.
    public var togetherScreen: ReadTogetherPaging.Screen? {
        guard let chapter, let page = currentPage, let visible = visibleRange else { return nil }
        let start = chapter.typeset.plainOffset(for: page.range.location)
        let end = chapter.typeset.plainOffset(for: visible.location + visible.length)
        return ReadTogetherPaging.Screen(
            spineIndex: position.spineIndex, start: start, end: end,
            startProgression: progression, endProgression: bookProgression(spine: position.spineIndex, plainOffset: end)
        )
    }

    /// Доля книги в знаке `plainOffset` главы `spine` — тем же счётом, что у прогресса.
    func bookProgression(spine: Int, plainOffset: Int) -> Double {
        guard let chapter, document.spine.indices.contains(spine) else { return progression }
        let chapterLength = max(chapter.typeset.plainLength, 1)
        let chapterChars = max(document.spine[spine].characterCount, 1)
        let consumed = Double(characterTotals[spine]) + Double(chapterChars) * Double(plainOffset) / Double(chapterLength)
        return min(max(consumed / Double(totalCharacters), 0), 1)
    }

    /// За ведущим, у которого тот же файл: к знаку главы, без записи в «Назад».
    public func follow(spineIndex: Int, offset: Int) async {
        await reveal(spine: spineIndex, plainOffset: offset)
    }

    /// За ведущим с другой редакцией книги: к доле книги, без записи в «Назад».
    public func follow(progression value: Double) async {
        await move(toProgression: value)
    }

    // MARK: - Жизненный цикл

    public func prepare(columnSize: CGSize, columns: Int = 1) async {
        guard columnSize.width > 1, columnSize.height > 1 else { return }
        let changed = columnSize != self.columnSize || columns != self.columns
        self.columnSize = columnSize
        self.columns = max(columns, 1)
        await service.update(settings: settings, columnSize: columnSize)

        if !annotationsLoaded {
            annotationsLoaded = true
            annotations = await store.annotations(for: record.id)
            // Отметки момента этой книги (ADR-117) — через читалку, пока она открыта.
            MomentCenter.shared.register(self)
            layers = await store.layers(for: record.id)
            wordWise.setVocabulary(annotations.words)
            await routes.loadSaved()
            let start = (await store.book(id: record.id) ?? record).locator
            await club.load(initial: start.map { ReadPoint(spineIndex: $0.spineIndex, offset: $0.characterOffset) })
        }
        if chapter == nil {
            if let fresh = await store.book(id: record.id), fresh.locator != record.locator {
                record = fresh
                savedPosition = fresh.locator.map { ($0.spineIndex, $0.characterOffset) }
            }
            // Новая книга — с первой главы основного потока: обложку с `linear="no"` не показываем.
            let locator = record.locator ?? ReadingLocator(spineIndex: document.spine.firstReadingIndex, characterOffset: 0)
            await store.markOpened(bookID: record.id)
            observeSync()
            await interlinear.prepare(spine: locator.spineIndex)
            await wordWise.prepare(spine: locator.spineIndex)
            await load(spineIndex: locator.spineIndex, restoring: locator)
            startIndexing()
            await startTracking()
            references.start(record: record, document: document, search: search, store: store)
        } else if changed {
            await relayout()
            startIndexing()
        }
    }

    private func applySettings() async {
        await service.update(settings: settings, columnSize: columnSize)
        guard !Task.isCancelled else { return }
        await relayout()
        guard !Task.isCancelled else { return }
        startIndexing()
    }

    /// Пересборка с сохранением места: держимся за якорь чтения, а не за номер страницы.
    private func relayout() async {
        guard let anchor = readingAnchor ?? currentLocator() else { return }
        relayoutDepth += 1
        defer { relayoutDepth -= 1 }
        await load(spineIndex: anchor.spineIndex, restoring: anchor)
    }

    private func load(spineIndex: Int, restoring locator: ReadingLocator?, pageFromEnd: Bool = false) async {
        isLoading = true
        errorMessage = nil
        highlight = nil
        do {
            let loaded = try await service.chapter(at: spineIndex)
            chapter = loaded
            position.spineIndex = spineIndex
            recomputeChapterHighlights()

            if let locator, locator.characterOffset > 0 {
                let index = loaded.typeset.index(forPlainOffset: locator.characterOffset)
                position.pageIndex = max(0, Paginator.pageIndex(for: index, in: loaded.pages))
                if relayoutDepth == 0 {
                    readingAnchor = ReadingLocator(
                        spineIndex: spineIndex,
                        characterOffset: locator.characterOffset,
                        elementID: locator.elementID
                    )
                }
            } else {
                position.pageIndex = pageFromEnd ? max(0, loaded.pages.count - 1) : 0
            }
            updateProgress()
            interlinear.chapterShown(spineIndex)
            wordWise.chapterShown(spineIndex)
            realia.chapterShown(spineIndex, text: realia.isActive ? loaded.typeset.plainString : nil)
        } catch is CancellationError {
            // Макет сменился, пока главу верстали (например, окно iPad тянут за
            // угол): эту главу уже загружает следующий вызов, ошибки тут нет.
            return
        } catch BookError.drmProtected {
            errorMessage = String(localized: "Книга защищена DRM — открыть её нельзя")
        } catch {
            errorMessage = error.localizedDescription
        }
        isLoading = false
        Task.detached(priority: .utility) { [service, spineIndex] in
            await service.prefetch(around: spineIndex)
        }
    }

    // MARK: - Навигация

    /// Соседняя страница без перехода к ней: её рисуют под пальцем, пока страницу
    /// тянут. Глава соседа обычно уже прогрета предзагрузкой.
    public func neighbour(forward: Bool) async -> (chapter: TypesetService.Chapter, pageIndex: Int)? {
        guard let chapter else { return nil }
        // По маршруту соседняя страница — начало следующего куска или конец предыдущего (ADR-108).
        switch routeTurn(forward: forward) {
        case .end, .start: return nil
        case .jump(_, let spine, let offset, _):
            guard let loaded = try? await service.chapter(at: spine), !loaded.pages.isEmpty else { return nil }
            let page = max(0, Paginator.pageIndex(for: loaded.typeset.index(forPlainOffset: offset), in: loaded.pages))
            return (loaded, Self.spreadStart(page, columns: columns))
        case .normal: break
        }
        let start = spreadStart
        if forward {
            if start + columns < chapter.pages.count { return (chapter, start + columns) }
            guard let next = nextReadingSpine(after: position.spineIndex),
                  let loaded = try? await service.chapter(at: next), !loaded.pages.isEmpty else { return nil }
            return (loaded, 0)
        } else {
            if start > 0 { return (chapter, start - columns) }
            guard let previous = previousReadingSpine(before: position.spineIndex),
                  let loaded = try? await service.chapter(at: previous), !loaded.pages.isEmpty else { return nil }
            return (loaded, Self.spreadStart(loaded.pages.count - 1, columns: columns))
        }
    }

    @discardableResult
    public func goToNextPage() async -> Bool {
        guard let chapter else { return false }
        // Экран, который дочитали, — до перехода: его символы идут в темп.
        let finished = visibleRange.map { chapter.typeset.plainOffset(for: $0.location + $0.length)
            - chapter.typeset.plainOffset(for: $0.location) } ?? 0
        switch routeTurn(forward: true) {
        case .end:
            routes.didReachEnd()
            // Маршрут через всю книгу (второе прочтение Кортасара) кончился — книга дочитана.
            if routes.active?.coversBook == true { reachedEnd = true }
            return false
        case .jump(let cursor, let spine, let offset, let fromEnd):
            await routeJump(cursor, spine: spine, offset: offset, fromEnd: fromEnd, forward: true, characters: finished)
            return true
        case .start, .normal: break
        }
        if spreadStart + columns < chapter.pages.count {
            position.pageIndex = spreadStart + columns
            highlight = nil
            updateProgress()
            notePageTurn(forward: true, characters: finished)
            placeRuler(forward: true)
            return true
        }
        guard let next = nextReadingSpine(after: position.spineIndex) else {
            reachedEnd = true
            return false
        }
        await load(spineIndex: next, restoring: nil)
        notePageTurn(forward: true, characters: finished)
            placeRuler(forward: true)
        return true
    }

    @discardableResult
    public func goToPreviousPage() async -> Bool {
        switch routeTurn(forward: false) {
        case .start: return false
        case .jump(let cursor, let spine, let offset, let fromEnd):
            await routeJump(cursor, spine: spine, offset: offset, fromEnd: fromEnd, forward: false, characters: 0)
            return true
        case .end, .normal: break
        }
        if spreadStart > 0 {
            position.pageIndex = spreadStart - columns
            highlight = nil
            updateProgress()
            notePageTurn(forward: false, characters: 0)
            placeRuler(forward: false)
            return true
        }
        guard let previous = previousReadingSpine(before: position.spineIndex) else { return false }
        await load(spineIndex: previous, restoring: nil, pageFromEnd: true)
        notePageTurn(forward: false, characters: 0)
            placeRuler(forward: false)
        return true
    }

    /// Перелистывание за край куска маршрута (ADR-108): к следующему куску — как к
    /// следующей странице, знаки дочитанного экрана — в темп, без записи в «Назад».
    private func routeJump(_ cursor: RouteCursor, spine: Int, offset: Int, fromEnd: Bool, forward: Bool, characters: Int) async {
        routes.willJump(to: cursor)
        routeJumping = true
        await load(spineIndex: spine, restoring: offset > 0 ? ReadingLocator(spineIndex: spine, characterOffset: offset) : nil,
                   pageFromEnd: fromEnd && offset == 0)
        routeJumping = false
        notePageTurn(forward: forward, characters: characters)
        placeRuler(forward: forward)
    }

    public func go(to entry: TOCEntry) async {
        rememberPosition()
        let locator = entry.anchor.map { anchor -> ReadingLocator in
            ReadingLocator(spineIndex: entry.spineIndex, characterOffset: 0, elementID: anchor)
        }
        await load(spineIndex: entry.spineIndex, restoring: nil)
        if let anchor = locator?.elementID, let chapter, let offset = chapter.typeset.anchors[anchor] {
            position.pageIndex = max(0, Paginator.pageIndex(for: offset, in: chapter.pages))
            updateProgress()
        }
    }

    /// Перемотка слайдером: ищем главу по накопленным весам, а внутри главы
    /// переходим по доле. Вес — не всегда символы (у EPUB до индексации это размер
    /// файла), поэтому остаток в символы напрямую переводить нельзя.
    public func go(toProgression value: Double) async {
        rememberPosition()
        await move(toProgression: value)
    }

    private func move(toProgression value: Double) async {
        let target = Double(totalCharacters) * min(max(value, 0), 1)
        var spineIndex = 0
        for (index, start) in characterTotals.enumerated() where Double(start) <= target { spineIndex = index }
        let weight = Double(max(document.spine[spineIndex].characterCount, 1))
        let fraction = min(max((target - Double(characterTotals[spineIndex])) / weight, 0), 1)

        await load(spineIndex: spineIndex, restoring: nil)
        guard let chapter, !chapter.pages.isEmpty else { return }
        // Доля — от текста оригинала: вставленный перевод её не сдвигает.
        let offset = chapter.typeset.index(forPlainOffset: Int(Double(chapter.typeset.plainLength) * fraction))
        position.pageIndex = max(0, Paginator.pageIndex(for: offset, in: chapter.pages))
        updateProgress()
    }

    // MARK: - Поиск

    /// Запуск поиска. Предыдущий отменяется: пока человек допечатывает запрос,
    /// старый проход по книге уже не нужен.
    public func runSearch(_ query: String) {
        searchTask?.cancel()
        searchQuery = query
        let trimmed = query.trimmed
        guard trimmed.count >= 2 else {
            searchHits = []
            isSearching = false
            searchProgress = 0
            return
        }

        isSearching = true
        searchProgress = 0
        searchHits = []
        currentHitIndex = nil
        searchTask = Task { [search] in
            for await progress in await search.search(trimmed) {
                guard !Task.isCancelled else { return }
                searchHits = progress.hits
                searchIsTruncated = progress.isTruncated
                searchProgress = progress.totalChapters == 0
                    ? 1
                    : Double(progress.scannedChapters) / Double(progress.totalChapters)
                if progress.isFinished { break }
            }
            isSearching = false
        }
    }

    public func cancelSearch() {
        searchTask?.cancel()
        searchTask = nil
        isSearching = false
    }

    public func clearSearch() {
        cancelSearch()
        searchQuery = ""
        searchHits = []
        searchProgress = 0
        currentHitIndex = nil
        highlight = nil
    }

    /// Переход к найденному: страница выбирается по смещению, совпадение подсвечивается.
    public func go(to hit: SearchHit) async {
        // «‹ ›» по совпадениям — одна серия: место запоминаем только перед первым прыжком.
        if currentHitIndex == nil { rememberPosition() }
        currentHitIndex = searchHits.firstIndex(of: hit)
        await load(spineIndex: hit.spineIndex, restoring: hit.locator)
        guard let chapter else { return }
        let start = chapter.typeset.index(forPlainOffset: hit.characterOffset)
        let end = chapter.typeset.index(forPlainOffset: hit.characterOffset + hit.length)
        position.pageIndex = max(0, Paginator.pageIndex(for: start, in: chapter.pages))
        highlight = NSRange(location: start, length: max(end - start, 1))
        updateProgress()
    }

    public func goToAdjacentHit(forward: Bool) async {
        guard let current = currentHitIndex, !searchHits.isEmpty else { return }
        let next = forward ? current + 1 : current - 1
        guard searchHits.indices.contains(next) else { return }
        await go(to: searchHits[next])
    }

    /// Содержимое сноски: у FB2 оно уже в памяти, у EPUB файл сносок разбирается по требованию.
    public func footnote(_ id: String) async -> DocumentNode? {
        await document.footnote(id)
    }

    /// Пункт оглавления главы — самый первый, что в неё ведёт (у толстой FB2 это
    /// глава, а не том, ADR-061); у главы без пункта — ближайший перед ней.
    public func title(forSpineIndex index: Int) -> String {
        func flatten(_ entries: [TOCEntry]) -> [TOCEntry] { entries.flatMap { [$0] + flatten($0.children) } }
        let entries = flatten(toc)
        if let own = entries.first(where: { $0.spineIndex == index }) { return own.title }
        return entries.last { $0.spineIndex < index }?.title ?? record.title
    }

    // MARK: - Прогресс

    private func updateProgress() {
        guard let chapter, let page = currentPage else { return }
        defer { onPageMoved?() }
        let inChapter = chapter.typeset.plainOffset(for: page.range.location)
        wordWise.focus(plainOffset: inChapter)
        let chapterLength = max(chapter.typeset.plainLength, 1)
        let chapterChars = max(document.spine[position.spineIndex].characterCount, 1)
        let consumed = Double(characterTotals[position.spineIndex])
            + Double(chapterChars) * Double(inChapter) / Double(chapterLength)
        progression = min(max(consumed / Double(totalCharacters), 0), 1)

        // Пересборка не двигает место чтения — ни якорь, ни сохранённую позицию.
        guard relayoutDepth == 0 else { return }
        updateRereadOffer()
        // Время до сдвига — прежнему месту: переходы по оглавлению и цитатам не
        // листание, а участок книги у времени должен быть свой (ADR-060).
        if routeJumping { tracker?.jumped(to: progression, at: Date()) } else { tracker?.moved(to: progression, at: Date()) }
        // Якорь остаётся, пока он на видимой странице: так переход к закладке или
        // цитате держится за саму цель, а листание переносит якорь на новую страницу.
        let screenEnd = visibleRange.map { $0.location + $0.length } ?? (page.range.location + page.range.length)
        let pageEnd = chapter.typeset.plainOffset(for: screenEnd)
        // Экран показан — граница дочитанного для пометок друзей (ADR-098).
        club.shown(start: ReadPoint(spineIndex: position.spineIndex, offset: inChapter),
                   end: ReadPoint(spineIndex: position.spineIndex, offset: pageEnd))
        if let anchor = readingAnchor, anchor.spineIndex == position.spineIndex,
           anchor.characterOffset >= inChapter, anchor.characterOffset < pageEnd {
            // якорь на странице — не трогаем
        } else {
            readingAnchor = ReadingLocator(
                spineIndex: position.spineIndex,
                characterOffset: inChapter,
                elementID: chapter.typeset.anchor(before: page.range.location)
            )
        }
        routeScreenChanged()
        guard var locator = readingAnchor else { return }
        // По маршруту доля в записи книги — прочитанный по нему текст, а не место в порядке книги.
        locator.progression = routes.bookFraction ?? progression
        scheduleSave(locator)
    }

    /// Позицию пишем не на каждое листание: страницы мелькают быстрее, чем нужно диску.
    private func scheduleSave(_ locator: ReadingLocator) {
        saveTask?.cancel()
        guard isMoved(locator) else { return }
        let store = store
        let id = record.id
        let key = record.layoutKey
        saveTask = Task {
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            self.savedPosition = (locator.spineIndex, locator.characterOffset)
            await store.updateProgress(bookID: id, locator: locator, layoutKey: key)
        }
    }

    public func saveNow() async {
        saveTask?.cancel()
        // Место чтения — якорь, как и у отложенной записи: иначе закрытие книги
        // записывало бы начало страницы вместо цели перехода.
        let anchored = readingAnchor.map { anchor -> ReadingLocator in
            var locator = anchor
            locator.progression = progression
            return locator
        }
        guard let locator = anchored ?? currentLocator(), isMoved(locator) else { return }
        savedPosition = (locator.spineIndex, locator.characterOffset)
        await store.updateProgress(bookID: record.id, locator: locator, layoutKey: record.layoutKey)
    }

    private func isMoved(_ locator: ReadingLocator) -> Bool {
        guard let saved = savedPosition else { return true }
        return saved.spineIndex != locator.spineIndex || saved.offset != locator.characterOffset
    }

    // MARK: - Синхронизация

    private func observeSync() {
        guard syncObserver == nil else { return }
        let id = record.id
        syncObserver = NotificationCenter.default.addObserver(forName: .syncDidUpdateBook, object: nil, queue: .main) { [weak self] note in
            guard note.userInfo?["bookID"] as? UUID == id else { return }
            Task { @MainActor in await self?.applySync() }
        }
    }

    /// С другого устройства пришли цитаты или место: цитаты — сразу на страницу,
    /// место — предложением перейти, а не прыжком из-под пальца.
    func applySync() async {
        let merged = BookAnnotations.merged(annotations, await store.annotations(for: record.id))
        if merged.inks != annotations.inks { inksRevision += 1 }
        annotations = merged
        // Перечитывание могли начать на другом устройстве (ADR-099).
        let synced = await store.readingPasses(for: record.id)
        if synced != passes {
            if synced.count > passes.count, let fresh = await store.book(id: record.id) { record = fresh }
            await preparePasses()
        }
        recomputeChapterHighlights()
        await routes.reloadSaved()
        guard let fresh = await store.book(id: record.id), let device = fresh.syncedFrom,
              let locator = fresh.locator, isMoved(locator) else { return }
        let here = readingAnchor ?? currentLocator()
        if let here, here.spineIndex == locator.spineIndex, abs(here.characterOffset - locator.characterOffset) < 400 { return }
        remoteIsExternal = false
        remoteProgress = (locator, device)
    }

    public func acceptRemoteProgress() async {
        guard let remote = remoteProgress else { return }
        remoteProgress = nil
        if remoteIsExternal {
            remoteIsExternal = false
            await go(toSpine: remote.locator.spineIndex, bookProgression: remote.locator.progression)
            return
        }
        rememberPosition()
        await load(spineIndex: remote.locator.spineIndex, restoring: remote.locator)
    }

    public func dismissRemoteProgress() {
        remoteProgress = nil
        remoteIsExternal = false
    }

    /// Место из другой читалки (KOReader): там нет наших смещений в знаках,
    /// есть доля книги и, у EPUB, глава. Предлагаем той же плашкой, что и место
    /// с другого устройства MBook.
    private var remoteIsExternal = false

    public func offerExternalProgress(spineIndex: Int?, progression: Double, device: String) {
        let spine = spineIndex.flatMap { $0 >= 0 && $0 < document.spine.count ? $0 : nil }
        remoteIsExternal = true
        let locator = ReadingLocator(spineIndex: spine ?? chapterIndex(atProgression: progression), characterOffset: 0, progression: progression)
        remoteProgress = (locator, device)
    }

    /// Глава и доля книги → страница: главу берём как есть (если известна),
    /// а долю внутри неё — из доли книги по нашим весам глав. Доля за пределами
    /// главы (веса у читалок разные) прижимается к её началу или концу.
    public func go(toSpine spine: Int?, bookProgression value: Double) async {
        guard let spine, spine >= 0, spine < document.spine.count else {
            await go(toProgression: value)
            return
        }
        rememberPosition()
        let target = Double(totalCharacters) * min(max(value, 0), 1)
        let weight = Double(max(document.spine[spine].characterCount, 1))
        let fraction = min(max((target - Double(characterTotals[spine])) / weight, 0), 1)
        await load(spineIndex: spine, restoring: nil)
        guard let chapter, !chapter.pages.isEmpty else { return }
        // Доля — от текста оригинала: вставленный перевод её не сдвигает.
        let offset = chapter.typeset.index(forPlainOffset: Int(Double(chapter.typeset.plainLength) * fraction))
        position.pageIndex = max(0, Paginator.pageIndex(for: offset, in: chapter.pages))
        updateProgress()
    }

    /// Глава, на которую приходится доля книги, — по накопленным весам.
    private func chapterIndex(atProgression value: Double) -> Int {
        let target = Double(totalCharacters) * min(max(value, 0), 1)
        var spine = 0
        for (index, start) in characterTotals.enumerated() where Double(start) <= target { spine = index }
        return spine
    }

    /// Прямо к месту — из Handoff: книга уже открыта, а на другом устройстве
    /// читают дальше (или раньше). Прежнее место — в «Назад».
    public func go(to locator: ReadingLocator) async {
        let here = readingAnchor ?? currentLocator()
        if let here, here.spineIndex == locator.spineIndex, here.characterOffset == locator.characterOffset { return }
        rememberPosition()
        await load(spineIndex: locator.spineIndex, restoring: locator)
    }

    /// Показать знак `offset` главы `spine` — без записи в «Назад»: так за звуком
    /// аудиокниги идёт «читать и слушать» (ADR-049). Место чтения — само это знак,
    /// а не начало страницы: на паузе книга запоминает звучавшее предложение.
    public func reveal(spine: Int, plainOffset offset: Int) async {
        let target = ReadingLocator(spineIndex: spine, characterOffset: max(offset, 0))
        guard let chapter, position.spineIndex == spine, chapter.typeset.spineIndex == spine else {
            await load(spineIndex: spine, restoring: target)
            return
        }
        let index = chapter.typeset.index(forPlainOffset: offset)
        let page = max(0, Paginator.pageIndex(for: index, in: chapter.pages))
        if Self.spreadStart(page, columns: columns) != spreadStart {
            position.pageIndex = page
            highlight = nil
        }
        if relayoutDepth == 0 { readingAnchor = target }
        updateProgress()
    }

    /// Конец текущего экрана — для «Я уже прочитал(а) до этого места» (ADR-098).
    public var screenEndPoint: ReadPoint? {
        guard let chapter, let page = currentPage else { return nil }
        let end = visibleRange.map { $0.location + $0.length } ?? (page.range.location + page.range.length)
        return ReadPoint(spineIndex: position.spineIndex, offset: chapter.typeset.plainOffset(for: end))
    }

    /// К пометке друга — с возвратом «Назад».
    public func go(toFriendNote note: FriendNote) async {
        rememberPosition()
        await reveal(spine: note.spineIndex, plainOffset: note.startOffset)
    }

    /// Текущее место чтения — для Handoff: якорь, а не начало страницы.
    public var handoffLocator: ReadingLocator? {
        guard var locator = readingAnchor ?? currentLocator() else { return nil }
        locator.progression = progression
        return locator
    }

    private func currentLocator() -> ReadingLocator? {
        guard let chapter, let page = currentPage else { return nil }
        return ReadingLocator(
            spineIndex: position.spineIndex,
            characterOffset: chapter.typeset.plainOffset(for: page.range.location),
            elementID: chapter.typeset.anchor(before: page.range.location),
            progression: progression
        )
    }

    // MARK: - Закладки

    public var isCurrentPageBookmarked: Bool { !bookmarksOnCurrentPage.isEmpty }

    private var bookmarksOnCurrentPage: [Bookmark] {
        guard let chapter, let range = visibleRange else { return [] }
        let start = chapter.typeset.plainOffset(for: range.location)
        let end = chapter.typeset.plainOffset(for: range.location + range.length)
        return annotations.bookmarks.filter {
            $0.spineIndex == position.spineIndex && $0.characterOffset >= start && $0.characterOffset < end
        }
    }

    /// Закладка ставится на начало страницы; повторное нажатие снимает все закладки
    /// этой страницы — после смены кегля их может оказаться несколько.
    public func toggleBookmark() {
        let existing = bookmarksOnCurrentPage
        if !existing.isEmpty {
            annotations.removeBookmarks(Set(existing.map(\.id)))
        } else {
            guard let chapter, let page = currentPage else { return }
            let preview = TextNormalizer.normalize(chapter.typeset.plainText(in: page.range)).trimmed
            annotations.bookmarks.append(Bookmark(
                spineIndex: position.spineIndex,
                characterOffset: chapter.typeset.plainOffset(for: page.range.location),
                elementID: chapter.typeset.anchor(before: page.range.location),
                preview: Self.preview(preview, limit: 120)
            ))
        }
        persistAnnotations()
    }

    /// Начало страницы для списка закладок: обрезаем по слову, а не посреди.
    public static func preview(_ text: String, limit: Int) -> String {
        guard text.count > limit else { return text }
        let cut = text.prefix(limit)
        let trimmed = cut.lastIndex(of: " ").map { cut[..<$0] } ?? cut
        return trimmed.trimmingCharacters(in: .punctuationCharacters.union(.whitespaces)) + "…"
    }

    public func deleteBookmark(_ id: UUID) {
        // Записи голоса (ADR-117) уходят вместе с закладкой.
        if let bookmark = annotations.bookmarks.first(where: { $0.id == id }), bookmark.voice?.recordings != nil {
            let store = store, bookID = record.id
            Task { await store.removeVoiceRecordings(of: bookmark, bookID: bookID) }
        }
        annotations.removeBookmarks([id])
        persistAnnotations()
    }

    public func go(to bookmark: Bookmark) async {
        rememberPosition()
        await load(spineIndex: bookmark.spineIndex, restoring: bookmark.locator)
    }

    // MARK: - Отметить момент (ADR-117)

    /// Отметка момента: закладка на предложении, а не на странице. То же место уже
    /// отмечено — возвращается прежняя закладка, к ней и допишется голос.
    func addMoment(_ bookmark: Bookmark) -> Bookmark {
        let stored = MomentNotes.insert(bookmark, into: &annotations)
        if stored.id == bookmark.id { persistAnnotations() }
        return stored
    }

    /// Надиктованное (или готовый текст из «Команд») — к заметке закладки.
    @discardableResult
    func attachVoice(text: String, voice: VoiceNote?, toBookmark id: UUID, at date: Date = Date()) -> Bookmark? {
        guard let index = annotations.bookmarks.firstIndex(where: { $0.id == id }) else { return nil }
        MomentNotes.attach(text: text, voice: voice, to: &annotations.bookmarks[index], at: date)
        persistAnnotations()
        return annotations.bookmarks[index]
    }

    // MARK: - Словарик

    /// Длиннее — уже фраза: её переводят, но в словарик не кладут.
    public static let vocabularyMaxWords = 4

    /// Слово из выделения (диапазон в строке вёрстки) — в словарик, с предложением
    /// вокруг, местом в книге и языком книги. Уже есть в этой книге — вернёт его.
    @discardableResult
    public func addWord(range: NSRange, at date: Date = Date()) -> VocabularyWord? {
        guard let chapter, range.length > 0, !chapter.typeset.isTranslation(range) else { return nil }
        let typeset = chapter.typeset
        let string = typeset.attributed.string as NSString
        let safe = NSIntersectionRange(range, NSRange(location: 0, length: string.length))
        guard let raw = selectedText(safe)?.replacingOccurrences(of: "\n", with: " ") else { return nil }
        let edges = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)
        let term = raw.trimmingCharacters(in: edges)
        guard !term.isEmpty, term.split(whereSeparator: \.isWhitespace).count <= Self.vocabularyMaxWords else { return nil }

        let paragraph = string.paragraphRange(for: safe)
        let paragraphStart = typeset.plainOffset(for: paragraph.location)
        let start = typeset.plainOffset(for: safe.location)
        let end = typeset.plainOffset(for: safe.location + safe.length)
        let context = VocabularyContext.sentence(
            in: typeset.plainText(in: paragraph),
            around: NSRange(location: start - paragraphStart, length: end - start)
        )
        let lead = raw.prefix { $0.unicodeScalars.allSatisfy(edges.contains) }.utf16.count
        let word = VocabularyWord(
            term: term,
            context: context.text,
            contextOffset: context.termRange.location + lead,
            spineIndex: position.spineIndex,
            characterOffset: start + lead,
            language: record.language ?? bookLanguage,
            createdAt: date
        )
        let result = annotations.addWord(word)
        if result.isNew { persistAnnotations() }
        return result.word
    }

    public func deleteWord(_ id: UUID) {
        annotations.removeWords([id])
        persistAnnotations()
    }

    public func setTranslation(_ text: String?, forWord id: UUID) {
        annotations.setTranslation(text, for: id)
        persistAnnotations()
    }

    /// К слову в тексте — и подсветить его, как совпадение поиска.
    public func go(to word: VocabularyWord) async {
        rememberPosition()
        await load(spineIndex: word.spineIndex, restoring: word.locator)
        guard let chapter, chapter.typeset.spineIndex == word.spineIndex else { return }
        let start = chapter.typeset.index(forPlainOffset: word.characterOffset)
        let end = chapter.typeset.index(forPlainOffset: word.characterOffset + (word.term as NSString).length)
        highlight = NSRange(location: start, length: max(end - start, 1))
    }

    // MARK: - Кто это?

    /// Упоминания имени в книге: первое и сколько всего.
    public struct Mentions: Sendable, Equatable {
        public let name: String
        /// По чему искали: основа имени.
        public let query: String
        public let first: SearchHit?
        public let count: Int
        public let isTruncated: Bool
    }

    /// Где имя встретилось впервые — «кто это?» посреди третьей части романа.
    /// Ищем основу с начала слова по всей книге.
    public func mentions(of name: String) async -> Mentions {
        let query = BookSearch.stem(name)
        var hits: [SearchHit] = []
        var truncated = false
        for await progress in await search.search(query, limit: 2000) {
            hits = progress.hits
            truncated = progress.isTruncated
            if progress.isFinished { break }
        }
        var words = hits.filter(BookSearch.startsWord)
        // По маршруту — только прочитанное по нему, первое — в его порядке (ADR-108).
        if let read = routeMentions(words) { words = read }
        return Mentions(name: name, query: query, first: words.first, count: words.count, isTruncated: truncated)
    }

    /// Имена книги: персонажи и места, по частоте.
    public func names() async -> [NameIndex.Entry] {
        await search.names()
    }

    /// Первое упоминание имени из списка.
    public func go(toFirstMentionOf entry: NameIndex.Entry) async {
        let length = (entry.name as NSString).length
        let hit = SearchHit(spineIndex: entry.firstSpine, characterOffset: entry.firstOffset, length: length,
                            snippet: entry.name, highlight: NSRange(location: 0, length: length))
        await go(to: hit)
    }

    /// Все упоминания — обычным поиском по основе.
    public func showAllMentions(_ mentions: Mentions) {
        runSearch(mentions.query)
    }

    // MARK: - Выделение

    /// Выделение живёт в пределах видимого: за край не тянем, пробелы по краям
    /// отрезаем, края прилипают к границам слов — цитата не обрывается на «быт».
    /// Общее для пальца на iPhone и мыши на Mac.
    public func normalizedSelection(_ range: NSRange, within visible: NSRange?) -> NSRange? {
        guard let text = chapter?.typeset.attributed.string as NSString? else { return nil }
        var range = NSIntersectionRange(range, NSRange(location: 0, length: text.length))
        if range.length > 0 {
            var start = range.location
            var end = range.location + range.length
            while start > 0, start < text.length, PageLayout.isWordCharacter(text.character(at: start - 1)),
                  PageLayout.isWordCharacter(text.character(at: start)) {
                start -= 1
            }
            while end < text.length, end > 0, PageLayout.isWordCharacter(text.character(at: end)),
                  PageLayout.isWordCharacter(text.character(at: end - 1)) {
                end += 1
            }
            range = NSRange(location: start, length: end - start)
        }
        if let visible { range = NSIntersectionRange(range, visible) }
        func isSpace(_ index: Int) -> Bool {
            CharacterSet.whitespacesAndNewlines.contains(Unicode.Scalar(text.character(at: index)) ?? " ")
        }
        while range.length > 0, isSpace(range.location) {
            range = NSRange(location: range.location + 1, length: range.length - 1)
        }
        while range.length > 0, isSpace(range.location + range.length - 1) {
            range.length -= 1
        }
        return range.length > 0 ? range : nil
    }

    /// Выделенный текст так, как его видит читатель: без мягких переносов,
    /// с обычными переводами строк.
    public func selectedText(_ range: NSRange) -> String? {
        guard let chapter else { return nil }
        // Выделение в переводе копируется как нарисовано; в остальном — только оригинал.
        let text = (chapter.typeset.isTranslation(range)
            ? chapter.typeset.displayText(in: range)
            : chapter.typeset.plainText(in: range))
            .replacingOccurrences(of: "\u{2028}", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    // MARK: - Подсказки над словами (ADR-065)

    /// Подсказки экрана: слова, которые начинаются в диапазоне строки вёрстки.
    public func wordHints(in typeset: TypesetChapter, range: NSRange) -> [WordHint] {
        wordWise.hints(in: typeset, range: range)
    }

    /// Что показать в карточке слова, на подсказку которого нажали.
    public struct WordHintCard: Identifiable, Sendable {
        public let id = UUID()
        public let hint: WordHint
        /// Предложение вокруг слова и место слова в нём (UTF-16).
        public let context: String
        public let contextRange: NSRange
        /// Слово уже в словарике этой книги.
        public let isInVocabulary: Bool
    }

    /// Карточка слова под подсказкой: слово, перевод, предложение вокруг.
    public func wordHintCard(for hint: WordHint) -> WordHintCard? {
        guard let chapter, hint.range.location + hint.range.length <= chapter.typeset.length else { return nil }
        let typeset = chapter.typeset
        let string = typeset.attributed.string as NSString
        let paragraph = string.paragraphRange(for: hint.range)
        let paragraphStart = typeset.plainOffset(for: paragraph.location)
        let start = typeset.plainOffset(for: hint.range.location)
        let end = typeset.plainOffset(for: hint.range.location + hint.range.length)
        let context = VocabularyContext.sentence(
            in: typeset.plainText(in: paragraph),
            around: NSRange(location: start - paragraphStart, length: end - start)
        )
        let key = VocabularyWord.key(hint.surface)
        return WordHintCard(
            hint: hint, context: context.text, contextRange: context.termRange,
            isInVocabulary: annotations.words.contains { $0.key == key }
        )
    }

    /// Слово с подсказки — в словарик, с подсказкой как переводом (если своего нет).
    @discardableResult
    public func addWord(from hint: WordHint) -> VocabularyWord? {
        guard let word = addWord(range: hint.range) else { return nil }
        if word.translation == nil { setTranslation(hint.text, forWord: word.id) }
        return word
    }

    // MARK: - Перевод под абзацем

    /// Выделение целиком во вставленном переводе (ADR-050): его можно только
    /// скопировать — цитаты, словарик и поиск работают по оригиналу.
    public func isTranslation(_ range: NSRange) -> Bool {
        chapter?.typeset.isTranslation(range) ?? false
    }

    /// Скрыть перевод под позицией строки вёрстки или показать скрытый (значок «⋯»).
    public func toggleTranslation(atTypesetIndex index: Int) async {
        guard let chapter, let source = chapter.typeset.translationSource(at: index) else { return }
        await interlinear.toggleHidden(source, spine: position.spineIndex)
    }

    // MARK: - Разметка глав (ADR-085)

    /// Книгу можно размечать: вёрстка, а не макет, и формат с текстом.
    public var canMarkChapters: Bool {
        LibraryStore.canMarkChapters(record) && document.layout == .reflowable && !document.spine.isEmpty
    }

    /// Выделение — в первой строке главы, у которой есть строка в оглавлении: тогда
    /// в меню «Убрать начало главы», иначе «Начать здесь главу». nil — меню не нужно.
    public func chapterStart(at range: NSRange) -> Bool? {
        guard canMarkChapters, let chapter else { return nil }
        let spine = position.spineIndex
        func titled(_ entries: [TOCEntry]) -> Bool {
            entries.contains { $0.spineIndex == spine || titled($0.children) }
        }
        let before = chapter.typeset.plainText(in: NSRange(location: 0, length: min(range.location, chapter.typeset.length)))
        let firstLine = !before.contains("\n")
        // Первая строка книги — всегда начало: снять её нельзя.
        if spine == 0, firstLine { return nil }
        return titled(toc) && firstLine
    }

    /// Отметить строку выделения заголовком главы или снять отметку. Место чтения
    /// сначала записывается — оно переедет в новую нарезку вместе с заметками;
    /// книга откроется заново по `libraryChaptersChanged`.
    public func setChapterHeading(at range: NSRange, isHeading: Bool) async throws {
        guard let chapter else { return }
        let offset = chapter.typeset.plainOffset(for: range.location)
        await saveNow()
        await annotationsSave?.value
        try await store.setChapterHeading(bookID: record.id, spine: position.spineIndex, offset: offset, isHeading: isHeading)
    }

    // MARK: - Цитаты

    /// Новая цитата из выделения (диапазон в строке вёрстки). Пересекающиеся цитаты
    /// сливаются в одну — два наложенных цвета на одном слове ничего не значат.
    @discardableResult
    public func addHighlight(range: NSRange, color: HighlightColor) -> Highlight? {
        guard let chapter, range.length > 0 else { return nil }
        return addHighlight(
            plainStart: chapter.typeset.plainOffset(for: range.location),
            end: chapter.typeset.plainOffset(for: range.location + range.length),
            color: color
        )
    }

    /// Цитата по смещениям текста текущей главы — так «Сохранить себе» берёт общее
    /// выделение сессии (ADR-100).
    public func addHighlight(plainStart: Int, end plainEnd: Int, color: HighlightColor) -> Highlight? {
        guard let chapter, plainEnd > plainStart else { return nil }
        var start = plainStart
        var end = plainEnd
        // Цитаты прошлого прочтения не сливаются с новыми (ADR-099): тогда и сейчас —
        // две цитаты, иначе сравнение прочтений потеряло бы прошлую.
        let overlapping = annotations.highlights.filter {
            $0.overlaps(spineIndex: position.spineIndex, start: start, end: end) && !isPast($0)
        }
        for old in overlapping {
            start = min(start, old.startOffset)
            end = max(end, old.endOffset)
        }
        let notes = overlapping.compactMap(\.note).filter { !$0.trimmed.isEmpty }
        // Теги перекрытых цитат переходят к новой — как и заметки.
        let tags = overlapping.flatMap(\.tags)
        let bounds = chapter.typeset.indices(forPlainOffsets: [start, end])
        let text = TextNormalizer.normalize(
            chapter.typeset.plainText(in: NSRange(location: bounds[0], length: bounds[1] - bounds[0]))
                .replacingOccurrences(of: "\n", with: " ")
        ).trimmed
        guard !text.isEmpty else { return nil }

        let ids = Set(overlapping.map(\.id))
        annotations.removeHighlights(ids)
        var highlight = Highlight(
            spineIndex: position.spineIndex,
            startOffset: start,
            endOffset: end,
            text: text,
            color: color,
            note: notes.isEmpty ? nil : notes.joined(separator: "\n")
        )
        if !tags.isEmpty { highlight.setTags(tags) }
        annotations.highlights.append(highlight)
        lastHighlightColor = color
        recomputeChapterHighlights()
        persistAnnotations()
        return highlight
    }

    /// Последний выбранный цвет — им и выделяем следующую цитату. Помнится между
    /// запусками: у каждого своя система цветов, и начинать её заново каждый раз незачем.
    public private(set) var lastHighlightColor: HighlightColor =
        HighlightColor(rawValue: UserDefaults.standard.integer(forKey: "reader.highlightColor")) ?? .yellow {
        didSet { UserDefaults.standard.set(lastHighlightColor.rawValue, forKey: "reader.highlightColor") }
    }

    public func setColor(_ color: HighlightColor, for id: UUID) {
        guard let index = annotations.highlights.firstIndex(where: { $0.id == id }) else { return }
        annotations.highlights[index].color = color
        annotations.highlights[index].modifiedAt = Date()
        lastHighlightColor = color
        recomputeChapterHighlights()
        persistAnnotations()
    }

    public func setNote(_ note: String?, for id: UUID) {
        let cleaned = note?.trimmed
        if let index = annotations.highlights.firstIndex(where: { $0.id == id }) {
            annotations.highlights[index].note = (cleaned?.isEmpty ?? true) ? nil : cleaned
            annotations.highlights[index].modifiedAt = Date()
            recomputeChapterHighlights()
        } else if let index = annotations.bookmarks.firstIndex(where: { $0.id == id }) {
            annotations.bookmarks[index].note = (cleaned?.isEmpty ?? true) ? nil : cleaned
            annotations.bookmarks[index].modifiedAt = Date()
        }
        persistAnnotations()
    }

    /// Теги цитаты (ADR-072): новый набор целиком — так проще и редактору, и слиянию.
    public func setTags(_ tags: [String], for id: UUID) {
        guard let index = annotations.highlights.firstIndex(where: { $0.id == id }) else { return }
        annotations.highlights[index].setTags(tags)
        recomputeChapterHighlights()
        persistAnnotations()
    }

    /// Теги цитат этой книги с числом цитат — для фильтра в списке.
    public var highlightTagCounts: [HighlightTags.Count] { HighlightTags.counts(annotations.highlights) }

    public func deleteHighlight(_ id: UUID) {
        annotations.removeHighlights([id])
        recomputeChapterHighlights()
        persistAnnotations()
    }

    /// Цитата под позицией строки вёрстки текущей главы.
    public func highlight(atTypesetIndex index: Int) -> (highlight: Highlight, range: NSRange)? {
        chapterHighlights.first { NSLocationInRange(index, $0.range) }
    }

    public func go(to highlight: Highlight) async {
        rememberPosition()
        await load(spineIndex: highlight.spineIndex, restoring: highlight.locator)
    }

    /// Заметки книги для экспорта: свежая запись (оценка, отзыв) и названия
    /// глав, в которых есть цитаты или закладки.
    public func notesDocument() async -> NotesDocument {
        let fresh = await store.book(id: record.id) ?? record
        // Вопросы и карта аргументов (ADR-110) — разделом в тех же заметках.
        let active = await store.activeReading(for: record.id)
        let chapters = Set(annotations.highlights.map(\.spineIndex) + annotations.bookmarks.map(\.spineIndex))
            .union(active.chapters.map(\.spine)).union(active.maps.map(\.spine))
        return NotesDocument(
            record: fresh, annotations: annotations,
            chapterTitles: Dictionary(uniqueKeysWithValues: chapters.map { ($0, title(forSpineIndex: $0)) }),
            activeReading: active.isEmpty ? nil : active
        )
    }

    public func exportMarkdown() -> String {
        AnnotationExporter.markdown(
            title: record.title,
            authors: record.authors,
            annotations: annotations,
            chapterTitle: { self.title(forSpineIndex: $0) }
        )
    }

    /// Слои изменились (скрыли, удалили, пришли новые): перечитать и перерисовать.
    public func reloadLayers() async {
        layers = await store.layers(for: record.id)
        recomputeChapterHighlights()
    }

    /// Скрыть или показать слой прямо из читалки.
    public func setLayer(_ id: UUID, hidden: Bool) {
        guard let index = layers.firstIndex(where: { $0.id == id }) else { return }
        layers[index].isHidden = hidden
        recomputeChapterHighlights()
        let store = store, book = record.id
        Task { try? await store.setLayer(id, hidden: hidden, for: book) }
    }

    private func recomputeChapterHighlights() {
        guard let chapter else {
            chapterHighlights = []
            layerRanges = []
            clubMarks = []
            pastRanges = []
            pastMarks = []
            recomputeVersionBars(nil)
            return
        }
        recomputePastLayer(chapter.typeset)
        recomputeVersionBars(chapter.typeset)
        let foreign = visibleLayers.flatMap(\.highlights).filter { $0.spineIndex == position.spineIndex }
        let foreignIndices = chapter.typeset.indices(forPlainOffsets: foreign.flatMap { [$0.startOffset, $0.endOffset] })
        layerRanges = foreign.indices.compactMap { number in
            let start = foreignIndices[number * 2], end = foreignIndices[number * 2 + 1]
            return end > start ? NSRange(location: start, length: end - start) : nil
        }
        let marks = club.marks(inSpine: position.spineIndex)
        let markIndices = chapter.typeset.indices(forPlainOffsets: marks.flatMap { [$0.startOffset, $0.endOffset] })
        clubMarks = marks.enumerated().map { number, mark in
            let start = markIndices[number * 2], end = markIndices[number * 2 + 1]
            return ClubMarkRange(mark: mark, range: NSRange(location: start, length: max(end - start, 0)))
        }
        let inChapter = annotations.highlights.filter { $0.spineIndex == position.spineIndex }
        // Цитаты прошлых прочтений (ADR-099) — отдельно: приглушённые, без меню, а при
        // выключенном слое их на странице нет вовсе.
        let own = inChapter.filter { !isPast($0) }
        let past = showsPastReading ? inChapter.filter(isPast) : []
        func ranges(_ list: [Highlight]) -> [(highlight: Highlight, range: NSRange)] {
            let indices = chapter.typeset.indices(forPlainOffsets: list.flatMap { [$0.startOffset, $0.endOffset] })
            return list.enumerated().compactMap { number, highlight in
                let start = indices[number * 2]
                let end = indices[number * 2 + 1]
                guard end > start else { return nil }
                return (highlight, NSRange(location: start, length: end - start))
            }
        }
        chapterHighlights = ranges(own)
        pastRanges = ranges(past)
    }

    // MARK: - Рукописные заметки

    /// Идёт рисование Apple Pencil (iPad, ADR-054): шапка показывает «Готово».
    public var isInking = false
    /// Растёт, когда заметки поменялись не на этом холсте — пришли с другого
    /// устройства: холст берёт их заново.
    public private(set) var inksRevision = 0

    /// Заметки главы — для её страниц.
    public func inks(inSpine index: Int) -> [InkNote] {
        annotations.inks.filter { $0.spineIndex == index }
    }

    /// Новая заметка или правка старой: дорисовали, стёрли часть, привязали заново.
    public func saveInk(_ note: InkNote) {
        annotations.upsertInk(note)
        persistAnnotations()
    }

    /// Стёрли заметку целиком — метка удаления, чтобы она не вернулась с другого устройства.
    public func deleteInks(_ ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        annotations.removeInks(ids)
        persistAnnotations()
    }

    public func go(to ink: InkNote) async {
        rememberPosition()
        await load(spineIndex: ink.spineIndex, restoring: ink.locator)
    }

    /// Записи идут цепочкой: иначе старый снимок, записанный позже нового,
    /// молча откатил бы правку.
    private func persistAnnotations() {
        let snapshot = annotations
        let store = store
        let id = record.id
        let key = record.layoutKey
        let previous = annotationsSave
        annotationsSave = Task {
            await previous?.value
            // Разметку глав сменили, пока книга открыта (ADR-085): места этой
            // читалки — в старых главах, хранилище их не примет.
            try? await store.save(snapshot, for: id, layoutKey: key)
        }
        // Цитаты и заметки уходят в клуб одним проходом чуть позже (ADR-098).
        club.publishSoon()
    }

    private var annotationsSave: Task<Void, Never>?

    // MARK: - Внутренние ссылки

    /// Переход по внутренней ссылке. Место, откуда ушли, запоминается — вернуться
    /// из примечаний или приложения к тексту должно быть так же просто, как уйти.
    /// Возвращает false, если цель вне книги (например, файл, которого нет в spine).
    @discardableResult
    public func follow(link target: String) async -> Bool {
        guard let location = document.resolveLink(target),
              document.spine.indices.contains(location.spineIndex) else { return false }
        rememberPosition()

        await load(spineIndex: location.spineIndex, restoring: nil)
        if let anchor = location.anchor, let chapter, let offset = chapter.typeset.anchors[anchor] {
            position.pageIndex = max(0, Paginator.pageIndex(for: offset, in: chapter.pages))
            updateProgress()
        }
        return true
    }

    /// Запомнить текущее место перед прыжком: ссылка, оглавление, поиск, ползунок.
    private func rememberPosition() {
        guard let origin = currentLocator() else { return }
        let entry = BackEntry(locator: origin, chapterTitle: chapterTitle, page: spreadStart + 1)
        // Два прыжка подряд с одного места — одна запись.
        if backStack.last?.locator == entry.locator { return }
        backStack.append(entry)
        if backStack.count > backStackLimit { backStack.removeFirst() }
    }

    public func goBack() async {
        guard let entry = backStack.popLast() else { return }
        await load(spineIndex: entry.locator.spineIndex, restoring: entry.locator)
    }

    public func dismissBack() {
        backStack.removeAll()
    }
}

// MARK: - Прочтения: «Я при прошлом чтении» (ADR-099)

extension ReaderViewModel {
    static func pastHiddenKey(_ id: UUID) -> String { "pastReading.hidden.\(id.uuidString)" }
    static func declinedKey(_ id: UUID) -> String { "pastReading.declined.\(id.uuidString)" }

    /// Цитата из прошлого прочтения (по дате создания).
    func isPast(_ highlight: Highlight) -> Bool {
        passes.count > 1 && ReadingPasses.index(of: highlight.createdAt, in: passes) < passes.count - 1
    }

    /// Сессии нынешнего прочтения: у книги, которую не перечитывали, — все.
    func currentPassSessions(_ sessions: [ReadingSession]) -> [ReadingSession] {
        passes.count > 1 ? ReadingPasses.sessions(sessions, pass: passes.count - 1, in: passes) : sessions
    }

    /// Прочтения и слой — при открытии книги и когда прочтения поменялись.
    func preparePasses() async {
        passes = await store.readingPasses(for: record.id)
        let fresh = await store.book(id: record.id) ?? record
        currentPassFinished = ReadingPasses.finishDate(
            of: passes.count - 1, in: passes, sessions: bookSessions, recordFinishedAt: fresh.finishedAt
        ) != nil
        pastLayer = PastReading.layer(
            passes: passes, sessions: bookSessions, annotations: annotations, outline: outline,
            usualPace: ReadingStats.charactersPerSecond(allSessions)
        )
        recomputeChapterHighlights()
        updateRereadOffer()
    }

    /// Номер нынешнего прочтения — для подписей «Прочтение 2».
    public var passNumber: Int { max(passes.count, 1) }

    /// Есть что показать из прошлого прочтения: переключатель в меню виден только тогда.
    public var hasPastReading: Bool { passes.count > 1 }

    /// Нынешнее прочтение дочитано — можно начать новое (пункт меню).
    public var canStartRereading: Bool { currentPassFinished && !passes.isEmpty }

    /// Отметки на полях текущей главы — из слоя, в позиции строки вёрстки.
    func recomputePastLayer(_ typeset: TypesetChapter) {
        guard showsPastReading, let layer = pastLayer else {
            pastMarks = []
            return
        }
        let inChapter = layer.marks.filter { $0.spineIndex == position.spineIndex }
        let indices = typeset.indices(forPlainOffsets: inChapter.map(\.offset))
        pastMarks = inChapter.enumerated().map { number, mark in
            PastMark(id: mark.id, index: indices[number], glyph: mark.glyph)
        }
    }

    /// Что стоит за знаками на поле — для поповера.
    public func pastReadingMarks(_ marks: [PastMark]) -> [PastReadingMark] {
        let ids = Set(marks.map(\.id))
        return pastLayer?.marks.filter { ids.contains($0.id) } ?? []
    }

    /// Подпись слоя: «Прочтение 1».
    public var pastReadingTitle: String? {
        pastLayer.map { ReadingPasses.title($0.passNumber) }
    }

    func updateRereadOffer() {
        let declined = UserDefaults.standard.object(forKey: Self.declinedKey(record.id)) as? Int
        let offer = ReadingPasses.shouldOffer(
            currentFinished: currentPassFinished, progression: progression, passCount: passes.count, declinedPass: declined
        )
        if offer != offersReread { offersReread = offer }
    }

    /// «Начать перечитывание»: сессия до этого момента остаётся прошлому прочтению,
    /// дальше время идёт новому; слой прошлого прочтения включается.
    public func startRereading() async {
        offersReread = false
        let now = Date()
        tracker?.pause(at: now)
        saveSession()
        passes = await store.startRereading(bookID: record.id, at: now, now: now)
        if let fresh = await store.book(id: record.id) { record = fresh }
        bookSessions = await store.readingSessions().filter { $0.bookID == record.id }
        // Начали из меню посреди книги — перечитывание с первой страницы.
        if progression >= ReadingPasses.restartLimit {
            rememberPosition()
            await load(spineIndex: 0, restoring: nil)
        }
        tracker = ReadingTracker(bookID: record.id, progression: progression, furthest: progression, now: now)
        UserDefaults.standard.removeObject(forKey: Self.pastHiddenKey(record.id))
        showsPastReading = true
        await preparePasses()
        // Место — где читатель сейчас: хранилище перенесло его в начало книги.
        if var locator = readingAnchor ?? currentLocator() {
            locator.progression = progression
            savedPosition = nil
            scheduleSave(locator)
        }
    }

    /// «Не сейчас»: для этого прочтения больше не предлагаем, а прочтения, какие есть,
    /// записываются — чтение с начала без согласия новым прочтением не станет.
    public func declineRereading() {
        offersReread = false
        UserDefaults.standard.set(passes.count, forKey: Self.declinedKey(record.id))
        let store = store, id = record.id
        Task { await store.keepReadingPasses(bookID: id) }
    }
}
