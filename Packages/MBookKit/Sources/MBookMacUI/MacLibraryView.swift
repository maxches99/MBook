#if os(macOS)
import AppKit
import CoreSpotlight
import MBookAudio
import MBookDomain
import MBookFormatEPUB
import MBookFormats
import MBookLibrary
import MBookOPDS
import MBookReader
import MBookSharedUI
import MBookTypeset
import Observation
import SwiftUI
import UniformTypeIdentifiers

/// Полка на Mac: та же библиотека, что на iPhone, — порядок, отбор, поиск,
/// коллекции; книга открывается в своём окне.
@MainActor
@Observable
public final class MacLibraryModel {
    public private(set) var books: [BookRecord] = []
    /// Обложки полки: читаются, когда ячейка попала на экран, лежат в кэше с потолком (ADR-068).
    @ObservationIgnored public let covers = CoverCache()
    /// Растёт, когда обложки изменились: ячейки перечитывают их.
    public private(set) var coverRevision = 0
    public private(set) var collections: [BookCollection] = []
    public private(set) var smartCollections: [SmartCollection] = []
    /// Сколько книг ждёт в «Хочу прочитать».
    public private(set) var wishlistCount = 0
    /// Бумажные книги (ADR-119): число в боковой панели и блок «На бумаге» в умной полке.
    public private(set) var paperBooks: [PaperBook] = []
    public var paperCount: Int { paperBooks.count }
    public var sort: Shelf.Sort = Shelf.Sort(rawValue: UserDefaults.standard.string(forKey: "library.sort") ?? "") ?? .recent {
        didSet { UserDefaults.standard.set(sort.rawValue, forKey: "library.sort") }
    }
    public var filter: Shelf.Filter = .all
    public var query = ""
    public var errorMessage: String?
    public private(set) var isImporting = false

    public let store: LibraryStore

    /// Сведения для умных полок: цитаты, темп, слова в тексте (ADR-082).
    @ObservationIgnored let smartSource = SmartShelfSource()

    public init(store: LibraryStore) {
        self.store = store
        smartSource.onChange = { [weak self] in self?.dataRevision += 1 }
    }

    /// Считается один раз на изменение данных, а не на каждое обращение к `body` (ADR-068).
    var visibleBooks: [BookRecord] {
        arrangement.books(books, revision: dataRevision, sort: sort, filter: filter, query: query,
                          collections: collections, smart: smartCollections, context: smartSource.context)
    }

    /// Ячейки полки: серии стопками (ADR-115).
    var visibleItems: [ShelfItem] {
        arrangement.items(books, revision: dataRevision, sort: sort, filter: filter, query: query,
                          collections: collections, smart: smartCollections, context: smartSource.context, stacking: stacking)
    }

    var stacking: SeriesStacking = SeriesStacking.current {
        didSet { SeriesStacking.current = stacking }
    }

    /// Открытая серия со всей полки — для полосы серии над выпусками.
    var currentSeries: SeriesStack? {
        guard case .series(let name) = filter else { return nil }
        return Shelf.stack(named: name, in: books)
    }

    /// Бумажные книги под открытой умной полкой — блок под обложками (ADR-119).
    var smartPaper: [PaperBook] {
        guard case .smart(let id) = filter, let smart = smartCollections.first(where: { $0.id == id }) else { return [] }
        let found = smart.paperBooks(paperBooks)
        let query = query.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return found }
        return found.filter { ([$0.title, $0.series ?? ""] + $0.authors).contains { $0.localizedStandardContains(query) } }
    }

    @ObservationIgnored private var arrangement = Shelf.Arrangement()
    private var dataRevision = 0
    /// Растёт, когда на полке появилась, исчезла или сменила файл книга: индекс поиска по тексту догоняет.
    public private(set) var contentRevision = 0
    @ObservationIgnored private var contentKeys: [String] = []

    func save(_ smart: SmartCollection) async {
        try? await store.saveSmartCollection(smart)
        await refresh()
    }

    func deleteSmart(_ id: UUID) async {
        try? await store.deleteSmartCollection(id)
        if filter == .smart(id) { filter = .all }
        await refresh()
    }

    /// Открытая умная полка, если выбрана.
    var currentSmart: SmartCollection? {
        guard case .smart(let id) = filter else { return nil }
        return smartCollections.first { $0.id == id }
    }

    /// Порядок в меню полки: у умной полки со своим порядком меняется её порядок (ADR-082).
    var shelfSort: Shelf.Sort {
        get { currentSmart?.sort ?? sort }
        set {
            if var smart = currentSmart, smart.sort != nil {
                smart.sort = newValue
                Task { await save(smart) }
            } else {
                sort = newValue
            }
        }
    }

    /// Пересчитать сведения умных полок, не перечитывая полку: индекс поиска дорос.
    func reloadSmart() {
        guard smartCollections.contains(where: { !$0.fullTextQueries.isEmpty }) else { return }
        smartSource.reload(store: store, books: books, collections: collections, shelves: smartCollections)
    }

    /// «Подходит N книг» в редакторе умной полки.
    func previewCount(_ smart: SmartCollection) async -> Int {
        await smartSource.count(smart, books: books, store: store)
    }

    public func refresh() async {
        books = await store.books()
        collections = await store.collections()
        smartCollections = await store.smartCollections()
        dataRevision += 1
        let keys = books.map { "\($0.id)\($0.contentHash)" }
        if keys != contentKeys {
            contentKeys = keys
            contentRevision += 1
        }
        wishlistCount = Wishlist.pending(await store.wishlist()).count
        paperBooks = await store.paperBooks()
        smartSource.setPaper(paperBooks)
        smartSource.reload(store: store, books: books, collections: collections, shelves: smartCollections)
    }

    /// Обложка книги для `body`: только из кэша, без чтения с диска.
    func coverImage(_ id: UUID) -> NSImage? {
        covers.cached(id).map { NSImage(cgImage: $0, size: .zero) }
    }

    /// Обложка книги: из кэша или с диска, вне главного потока.
    func loadCover(_ record: BookRecord) async -> NSImage? {
        await covers.image(for: record, store: store).map { NSImage(cgImage: $0, size: .zero) }
    }

    private func coversChanged(_ ids: [UUID]) {
        for id in ids { covers.remove(id) }
        coverRevision += 1
    }

    /// `series` — дозагрузка в открытую серию (ADR-115).
    func importBooks(_ urls: [URL], intoSeries series: String? = nil) async {
        isImporting = true
        defer { isImporting = false }
        var failures: [String] = []
        var added: [UUID] = []
        // Словари StarDict и DSL — не на полку, а в словари (ADR-086); итог — алертом.
        let urls = await DictionaryCenter.shared.receive(urls)
        for url in urls {
            // Свои файлы MBook — не на полку, а своему обработчику: книга с заметками —
            // в окно с вопросом (ADR-063), правила источников — в предпросмотр (ADR-075), профиль — в слияние (ADR-074).
            if MBookFileType.receive(url) { continue }
            do {
                switch try await store.importBook(from: url) {
                case .imported(let record), .duplicate(let record): added.append(record.id)
                }
            } catch {
                failures.append("\(url.lastPathComponent): \(error.localizedDescription)")
            }
        }
        // Пачка комиксов без ComicInfo — серия по именам файлов; дозагрузка — в свою серию (ADR-115).
        if let series {
            await store.addToSeries(added, name: series)
        } else if added.count > 1 {
            await store.guessSeries(for: added)
        }
        await refresh()
        if !failures.isEmpty { errorMessage = failures.joined(separator: "\n") }
    }

    func delete(_ record: BookRecord) async {
        await store.delete(record)
        PaginationCache().removeAll(book: record.contentHash)
        coversChanged([record.id])
        await refresh()
    }

    func delete(_ records: [BookRecord]) async {
        for record in records {
            await store.delete(record)
            PaginationCache().removeAll(book: record.contentHash)
        }
        coversChanged(records.map(\.id))
        await refresh()
    }

    /// Выбранные выпуски серии — прочитанными (ADR-115). Оценка и отзыв не трогаются.
    func markFinished(_ records: [BookRecord]) async {
        for record in records where !record.isFinished {
            await store.setFinished(bookID: record.id, rating: record.rating, review: record.review)
        }
        await refresh()
    }

    func reveal(_ record: BookRecord) async {
        let url = await store.fileURL(for: record)
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    func setBook(_ record: BookRecord, in collection: BookCollection, member: Bool) async {
        try? await store.setBook(record.id, in: collection.id, member: member)
        await refresh()
    }

    func pair(_ record: BookRecord, with other: UUID?) async {
        await store.pair(bookID: record.id, with: other)
        await refresh()
    }

    func linkAudiobook(text: UUID, audio: UUID?) async {
        await store.linkAudiobook(bookID: text, audiobookID: audio)
        await refresh()
    }

    func apply(_ edit: BookEdit) async {
        do {
            try await store.update(edit.record)
            if let cover = edit.cover {
                try await store.setCover(bookID: edit.record.id, data: cover)
                coversChanged([edit.record.id])
            }
        } catch {
            errorMessage = error.localizedDescription
        }
        await refresh()
    }

    /// Сведения из FantLab или Open Library легли в книги (ADR-059): обложки перечитать.
    func metadataChanged(_ ids: [UUID]) async {
        coversChanged(ids)
        await refresh()
    }

    func createCollection(_ name: String) async {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        try? await store.createCollection(named: name)
        await refresh()
    }
}

public struct MacLibraryView: View {
    /// Что открыто справа: полка с отбором, каталоги или статистика.
    /// Все отборы полки — один раздел (меняется только отбор), остальные — каждый свой.
    private var paneIdentity: String {
        if case .shelf = pane { return "shelf" }
        return String(describing: pane)
    }

    enum Pane: Hashable {
        case shelf(Shelf.Filter)
        /// Поиск по тексту всех книг, цитатам и заметкам (ADR-051).
        case textSearch
        case catalogs
        /// Поиск сразу по всем каталогам (ADR-114): поле — в боковой панели.
        case catalogSearch
        case stats
        case digest, vocabulary
        case wishlist
        /// Бумажные книги (ADR-119).
        case paper
        /// Общая семейная полка (ADR-081).
        case family
        /// «Новое для вас» (ADR-116).
        case releases
    }

    @State private var model: MacLibraryModel
    @State private var pane = Pane.shelf(.all)
    @State private var isImporterPresented = false
    @State private var selection: Set<UUID> = []
    @State private var newCollection: String?
    @State private var showsLinkImport = false
    /// mbook://import?url=… — ссылка, DOI или arXiv сразу в «Книгу по ссылке» (ADR-118).
    @State private var linkImportRequest: LinkImportRequest?
    /// Список литературы файлом .bib или .ris (ADR-118).
    @State private var bibliographyExport: BibliographyRequest?
    @State private var editing: BookRecord?
    @State private var showsDuplicates = false
    /// Книга и место по бумажной странице (ADR-097).
    @State private var showsPaperFinder = false
    @State private var showsCalibre = false
    @State private var showsFicbook = false
    @State private var showsComics = false
    @State private var showsBubble = false
    /// Поле общего поиска по каталогам в боковой панели и отправленный запрос.
    @State private var catalogSearchText = ""
    @State private var catalogQuery = ""
    @State private var showsDigest = false
    /// «Что почитать» (ADR-121).
    @State private var showsReadNext = false
    @State private var showsReadingImport = false
    @State private var editingSmart: SmartEdit?
    /// «Дополнить сведения» и «Найти сведения» (ADR-059).
    @State private var metadataBatch: MetadataBatch?
    @State private var lookingUp: BookRecord?
    /// Разметка глав и склейка файлов (ADR-085).
    @State private var markingChapters: BookRecord?
    @State private var correctingText: BookRecord?
    @State private var showsMergeFiles = false
    /// Слои чужих заметок книги (ADR-063).
    @State private var layersFor: BookRecord?
    /// Сложность книги для читателя (ADR-087): на Mac у книги нет карточки — свой лист.
    @State private var difficultyFor: BookRecord?
    /// Срок «дочитать к» (ADR-088).
    @State private var deadlineFor: BookRecord?
    /// Прочтения книги и сравнение (ADR-099).
    @State private var passesFor: BookRecord?
    /// «Что изменилось в новой версии» (ADR-111): у каких книг есть сводка и лист.
    @State private var versionChangesFor: BookRecord?
    @State private var versionChangeIDs: Set<UUID> = []

    struct MetadataBatch: Identifiable {
        let id = UUID()
        var books: [BookRecord]
    }

    struct LinkImportRequest: Identifiable {
        let id = UUID()
        var text: String
    }

    struct BibliographyRequest: Identifiable {
        let id = UUID()
        var books: [BookRecord]
        var name: String
    }

    struct SmartEdit: Identifiable {
        let id = UUID()
        var collection: SmartCollection?
    }
    @Environment(\.openWindow) private var openWindow
    @Environment(BookVersionCenter.self) private var versions: BookVersionCenter?
    @Environment(ReadTogetherCenter.self) private var together: ReadTogetherCenter?
    /// Пришла книга с заметками (ADR-063): спросить, что с ней делать.
    @Environment(SharedNotesCenter.self) private var sharedNotes: SharedNotesCenter?
    /// Пришёл файл профиля (ADR-074): показать, что добавилось.
    @Environment(ProfileCenter.self) private var profileCenter: ProfileCenter?
    /// Резервная копия: присланный файл — экран восстановления (ADR-095).
    @Environment(BackupCenter.self) private var backupCenter: BackupCenter?
    @Environment(LibrarySearchCenter.self) private var librarySearch: LibrarySearchCenter?
    /// Общая семейная полка (ADR-081).
    @Environment(FamilyShelfController.self) private var family: FamilyShelfController?
    /// Новинки авторов и продолжения циклов (ADR-116) — у центра обновлений.
    @Environment(UpdateCenter.self) private var updates: UpdateCenter?
    private let sampleBookURL: URL?
    private let downloads: DownloadCenter?

    /// В окне полки уже открыт лист или вопрос.
    private var isPresentingOther: Bool {
        isImporterPresented || newCollection != nil || showsLinkImport || editing != nil || showsDuplicates
            || showsCalibre || showsFicbook || showsComics || showsBubble || showsDigest || editingSmart != nil
            || metadataBatch != nil || lookingUp != nil || difficultyFor != nil || deadlineFor != nil
            || passesFor != nil || versionChangesFor != nil || model.errorMessage != nil || model.isImporting || isMarkingChapters
            || linkImportRequest != nil || bibliographyExport != nil
            || showsReadNext
    }

    /// Разметка глав или склейка файлов (ADR-085).
    private var isMarkingChapters: Bool { markingChapters != nil || showsMergeFiles || correctingText != nil }

    public init(store: LibraryStore, downloads: DownloadCenter? = nil, sampleBookURL: URL? = nil) {
        _model = State(wrappedValue: MacLibraryModel(store: store))
        self.downloads = downloads
        self.sampleBookURL = sampleBookURL
    }

    private static let columns = [GridItem(.adaptive(minimum: 140, maximum: 190), spacing: 22)]

    public var body: some View {
        // Тело разбито на части: одной цепочкой компилятор не успевает вывести тип.
        presentedSheets(content)
            .bookVersionOffers(versions, suspended: isPresentingOther)
            .onChange(of: versions?.revision) { _, _ in Task { await model.refresh() } }
            .sharedNotesOffer(sharedNotes, suspended: isPresentingOther || (versions?.isPresenting ?? false))
            .ruleImportOffer(
                suspended: isPresentingOther || (versions?.isPresenting ?? false) || (sharedNotes?.isPresenting ?? false)
            )
            .profileImportReport(profileCenter)
            .backupRestoreSheet(backupCenter)
            .onChange(of: sharedNotes?.revision) { _, _ in Task { await model.refresh() } }
            .task {
                await model.refresh()
                if IntentRouter.shared.takeShowDigest() { pane = .digest }
                if IntentRouter.shared.takeShowTextSearch() { pane = .textSearch }
                if IntentRouter.shared.takeShowNewReleases() { pane = .releases }
                if let id = IntentRouter.shared.takeOpenBook() { openWindow(value: id) }
                // Подборка дня на неделю вперёд и уведомления о ней.
                await WidgetPublisher.publish(model.store)
                await SpotlightIndexer.reindex(model.store)
            }
            // Нажали на напоминание о сроке (ADR-088): книга — своим окном.
            .onChange(of: IntentRouter.shared.openBook) { _, id in
                if id != nil, let book = IntentRouter.shared.takeOpenBook() { openWindow(value: book) }
            }
            // Нажали на уведомление «Подборка дня».
            // «Читать вместе» (ADR-100): нет книги сессии — лист здесь, если читалка закрыта.
            .modifier(ReadTogetherPrompts(center: together, place: .library))
            .onChange(of: IntentRouter.shared.showDigest) { _, show in
                if show, IntentRouter.shared.takeShowDigest() { pane = .digest }
            }
            // Нажали на уведомление о новинках (ADR-116).
            .onChange(of: IntentRouter.shared.showNewReleases) { _, show in
                if show, IntentRouter.shared.takeShowNewReleases() { pane = .releases }
            }
            // Нажали на уведомление «Давно не читали…» (ADR-089) — окно книги.
            .onChange(of: IntentRouter.shared.openBook) { _, id in
                if id != nil, let id = IntentRouter.shared.takeOpenBook() { openWindow(value: id) }
            }
            .onContinueUserActivity(CSSearchableItemActionType) { activity in
                guard let id = activity.userInfo?[CSSearchableItemActivityIdentifier] as? String,
                      let target = SpotlightIndexer.target(from: id) else { return }
                IntentRouter.shared.highlight = target.highlightID
                openWindow(value: target.bookID)
            }
            // Handoff: книгу читают на iPhone или iPad — продолжить здесь с того же места.
            .onContinueUserActivity(ReadingHandoff.activityType) { activity in
                guard let payload = ReadingHandoff.payload(from: activity.userInfo) else { return }
                Task {
                    await model.refresh()
                    guard let record = ReadingHandoff.book(for: payload, in: model.books) else {
                        model.errorMessage = ReadingHandoff.missingMessage(payload)
                        return
                    }
                    // Место — в библиотеку (с него откроется новое окно) и читалке,
                    // если окно книги уже открыто.
                    await model.store.updateProgress(bookID: record.id, locator: payload.locator)
                    IntentRouter.shared.handoff = HandoffJump(bookID: record.id, locator: payload.locator)
                    openWindow(value: record.id)
                }
            }
            // Окно книги могло сдвинуть прогресс — полка обновляется, когда к ней вернулись.
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
                Task { await model.refresh() }
            }
            // Из папки «Входящие» пришли книги (ADR-058).
            .onReceive(NotificationCenter.default.publisher(for: .inboxFolderDidImport)) { _ in
                Task { await model.refresh() }
            }
            // Дубликаты слиты в одну книгу — из «Хранилища» в настройках (ADR-077).
            .onReceive(NotificationCenter.default.publisher(for: .libraryDuplicatesResolved)) { _ in
                Task { await model.refresh() }
            }
            // Библиотеку восстановили из резервной копии (ADR-095).
            .onReceive(NotificationCenter.default.publisher(for: .libraryDidRestore)) { _ in
                Task { await model.refresh() }
            }
    }

    private var content: some View {
        NavigationSplitView {
            List(selection: Binding(get: { pane }, set: { pane = $0 ?? .shelf(.all) })) {
                Section("Полка") {
                    if librarySearch != nil {
                        Label("Поиск по книгам", systemImage: "text.magnifyingglass").tag(Pane.textSearch)
                            .help("Текст всех книг, цитаты и заметки (⌘⇧F)")
                    }
                    Label("Все книги", systemImage: "books.vertical").tag(Pane.shelf(.all))
                    Label("Читаю", systemImage: "book").tag(Pane.shelf(.reading))
                    Label("Не начатые", systemImage: "book.closed").tag(Pane.shelf(.unread))
                    Label("Прочитанные", systemImage: "checkmark.circle").tag(Pane.shelf(.finished))
                    Label("Хочу прочитать", systemImage: "bookmark")
                        .badge(model.wishlistCount)
                        .tag(Pane.wishlist)
                    Label("На бумаге", systemImage: "book.closed.fill")
                        .badge(model.paperCount)
                        .tag(Pane.paper)
                    if let family, family.isConfigured {
                        Label("Общая полка", systemImage: "person.2")
                            .badge(family.newCount)
                            .tag(Pane.family)
                    }
                    // «Что почитать» (ADR-121) — лист, а не раздел: подбор, а не полка.
                    Button { showsReadNext = true } label: { Label("Что почитать…", systemImage: "sparkles") }
                        .buttonStyle(.plain)
                        .help("3–5 книг с полки под время и настроение (⌥⌘R)")
                }
                Section("Коллекции") {
                    ForEach(model.collections) { collection in
                        Label(collection.name, systemImage: "rectangle.stack")
                            .badge(collection.bookIDs.count)
                            .tag(Pane.shelf(.collection(collection.id)))
                            .contextMenu {
                                Button("Список литературы…") {
                                    let members = Set(collection.bookIDs)
                                    bibliographyExport = BibliographyRequest(books: model.books.filter { members.contains($0.id) },
                                                                             name: collection.name)
                                }
                            }
                    }
                    Button { newCollection = "" } label: { Label("Новая коллекция", systemImage: "plus") }
                        .buttonStyle(.plain)
                }
                Section("Умные полки") {
                    ForEach(model.smartCollections) { smart in
                        Label(smart.name, systemImage: smart.symbol)
                            .tag(Pane.shelf(.smart(smart.id)))
                            .help(smart.summary)
                            .contextMenu {
                                Button("Изменить…") { editingSmart = SmartEdit(collection: smart) }
                                Button("Удалить", role: .destructive) {
                                    if pane == .shelf(.smart(smart.id)) { pane = .shelf(.all) }
                                    Task { await model.deleteSmart(smart.id) }
                                }
                            }
                    }
                    Button { editingSmart = SmartEdit() } label: { Label("Умная полка", systemImage: "plus") }
                        .buttonStyle(.plain)
                }
                let series = Shelf.series(in: model.books)
                if !series.isEmpty {
                    Section("Серии") {
                        ForEach(series, id: \.self) { name in
                            Label(name, systemImage: "square.stack").tag(Pane.shelf(.series(name)))
                        }
                    }
                }
                Section("Ещё") {
                    if downloads != nil {
                        Label("Каталоги", systemImage: "globe")
                            .badge(downloads?.activeCount ?? 0)
                            .tag(Pane.catalogs)
                        TextField("Искать во всех каталогах", text: $catalogSearchText)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit {
                                catalogQuery = catalogSearchText.trimmingCharacters(in: .whitespacesAndNewlines)
                                pane = .catalogSearch
                            }
                            .help("Один запрос — во все каталоги OPDS, где есть поиск")
                            .tag(Pane.catalogSearch)
                    }
                    if let updates, updates.releases.isEnabled {
                        Label("Новое для вас", systemImage: "sparkles")
                            .badge(updates.releases.newCount)
                            .tag(Pane.releases)
                            .help("Новинки любимых авторов и продолжения циклов в ваших каталогах")
                    }
                    Label("Статистика", systemImage: "chart.bar").tag(Pane.stats)
                    Label("Подборка дня", systemImage: "quote.bubble").tag(Pane.digest)
                    Label("Словарик", systemImage: "character.book.closed").tag(Pane.vocabulary)
                }
            }
            .navigationSplitViewColumnWidth(min: 180, ideal: 210)
        } detail: {
            // Своя идентичность у каждого раздела: стеки навигации разделов разные
            // (у каталогов путь из FeedRoute), и SwiftUI, переиспользуя один стек
            // колонки, падает на сравнении путей разных типов.
            Group {
            switch pane {
            case .shelf: shelf.paperTimerInset(store: model.store)
            case .textSearch:
                if let librarySearch {
                    LibraryTextSearchView(center: librarySearch, query: model.query, books: model.books) { record in
                        openWindow(value: record.id)
                    }
                }
            case .catalogs:
                if let downloads {
                    CatalogsView(
                        catalogStore: downloads.catalogStore, downloads: downloads,
                        libraryTitles: Set(model.books.map { $0.title.lowercased() }), isEmbedded: true
                    )
                }
            case .catalogSearch:
                if let downloads {
                    AllCatalogsSearchView(downloads: downloads, query: catalogQuery)
                }
            case .stats:
                StatsView(store: model.store, books: model.books, isEmbedded: true) { id, locator in
                    // Место из тепловой карты книги: окно книги откроется и перейдёт туда.
                    IntentRouter.shared.handoff = HandoffJump(bookID: id, locator: locator)
                    openWindow(value: id)
                }
            case .digest:
                QuoteDigestView(store: model.store, isEmbedded: true) { item in
                    IntentRouter.shared.highlight = item.id
                    openWindow(value: item.book.id)
                }
            case .vocabulary:
                VocabularyScreen(store: model.store, isEmbedded: true) { entry in
                    IntentRouter.shared.word = entry.id
                    openWindow(value: entry.book.id)
                }
            case .family:
                if let family {
                    NavigationStack {
                        FamilyShelfView(family: family, query: model.query) { record in
                            Task {
                                await model.refresh()
                                openWindow(value: record.id)
                            }
                        }
                    }
                }
            case .releases:
                if let updates {
                    NavigationStack { NewReleasesView(center: updates.releases, isEmbedded: true) }
                }
            case .wishlist:
                NavigationStack {
                    WishlistView(store: model.store, downloads: downloads) { hash in
                        if let record = model.books.first(where: { $0.contentHash == hash }) { openWindow(value: record.id) }
                    }
                }
            case .paper:
                NavigationStack {
                    PaperShelfView(store: model.store, query: model.query) { hash in
                        if let record = model.books.first(where: { $0.contentHash == hash }) { openWindow(value: record.id) }
                    }
                }
            }
            }
            .id(paneIdentity)
        }
        .onChange(of: pane) { _, pane in
            if case .shelf(let filter) = pane { model.filter = filter }
        }
        // Книга из каталога легла на полку — показать её.
        .onChange(of: downloads?.importedCount) { _, _ in Task { await model.refresh() } }
        .searchable(text: $model.query, placement: .toolbar,
                    prompt: pane == .textSearch ? Text("Слова или «фраза» в тексте книг") : Text("Название, автор, серия"))
        // ⌘⇧F из меню «Правка» — сюда, к поиску по тексту книг.
        .onChange(of: IntentRouter.shared.showTextSearch) { _, show in
            if show, IntentRouter.shared.takeShowTextSearch() { pane = .textSearch }
        }
        // Книги добавили, удалили или заменили файл — индекс поиска по тексту догоняет.
        .onChange(of: model.contentRevision) { librarySearch?.libraryChanged() }
        // Умные полки (ADR-082): условие «Слова в тексте» — по этому индексу; дорос — спросить заново.
        .task { model.smartSource.textSearch = librarySearch }
        .onChange(of: librarySearch?.revision) { model.reloadSmart() }
        .toolbar {
            ToolbarItem {
                // Одно меню: в построителе панели не больше десяти элементов.
                Menu {
                    Picker("Порядок", selection: $model.shelfSort) {
                        ForEach(Shelf.Sort.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.inline)
                    Picker("Серии стопкой", selection: $model.stacking) {
                        ForEach(SeriesStacking.allCases) { Text($0.title).tag($0) }
                    }
                } label: {
                    Label("Порядок", systemImage: "arrow.up.arrow.down")
                }
                .help("Порядок и серии стопкой")
            }
            ToolbarItem {
                Button { showsFicbook = true } label: { Label("Книга фанфиков", systemImage: "globe") }
                    .help("Фанфики с ficbook.net")
            }
            ToolbarItem {
                Button { showsComics = true } label: { Label("Комиксы", systemImage: "books.vertical.circle") }
                    .help("Комиксы из общественного достояния: Comic Book Plus и Digital Comic Museum")
            }
            ToolbarItem {
                Button { showsBubble = true } label: { Label("Bubble", systemImage: "bubble.left.and.bubble.right") }
                    .help("Купленные и бесплатные комиксы Bubble")
            }
            ToolbarItem {
                Button { showsCalibre = true } label: { Label("Из Calibre", systemImage: "books.vertical") }
                    .help("Добавить книги из библиотеки Calibre")
            }
            ToolbarItem {
                Button { showsReadingImport = true } label: { Label("История чтения", systemImage: "clock.arrow.circlepath") }
                    .help("История из других сервисов: Goodreads, StoryGraph, LiveLib")
            }
            // Одна группа: в построителе панели не больше десяти элементов.
            ToolbarItemGroup {
                Button { metadataBatch = MetadataBatch(books: model.visibleBooks) } label: {
                    Label("Дополнить сведения", systemImage: "text.magnifyingglass")
                }
                .help("Дополнить сведения книг на полке из FantLab и Open Library, комиксов — из Metron, ComicVine, MangaUpdates и AniList")
                .disabled(model.visibleBooks.isEmpty)
                Button { showsDuplicates = true } label: { Label("Дубликаты", systemImage: "square.on.square") }
                    .help("Найти дубликаты")
                Button { showsPaperFinder = true } label: { Label("По бумажной странице", systemImage: "text.viewfinder") }
                    .help("Найти книгу и место по снимку или тексту страницы бумажной книги")
                Button { exportBibliography() } label: { Label("Список литературы", systemImage: "text.book.closed") }
                    .help("Выбранные книги или вся полка — файлом BibTeX или RIS для Zotero, Mendeley и LaTeX")
                    .disabled(model.visibleBooks.isEmpty)
            }
            ToolbarItem {
                HStack(spacing: 0) {
                    Button { showsDigest = true } label: { Label("Сборник статей", systemImage: "newspaper") }
                        .help("Собрать непрочитанные статьи в одну книгу")
                    ArticleFeedsButton { Task { await model.refresh() } }
                    Button { showsMergeFiles = true } label: { Label("Склеить файлы", systemImage: "doc.on.doc") }
                        .help("Склеить файлы в одну книгу")
                }
            }
            ToolbarItem {
                Button { showsLinkImport = true } label: { Label("По ссылке", systemImage: "link") }
                    .keyboardShortcut("l", modifiers: .command)
                    .help("Книга по ссылке (⌘L)")
            }
            ToolbarItem {
                Button { isImporterPresented = true } label: { Label("Добавить книги", systemImage: "plus") }
                    .keyboardShortcut("o", modifiers: .command)
                    .help("Добавить книги")
            }
        }
        .fileImporter(isPresented: $isImporterPresented, allowedContentTypes: Self.importTypes, allowsMultipleSelection: true) { result in
            if case .success(let urls) = result { Task { await model.importBooks(urls) } }
        }
        // Файл из Finder: «Открыть с помощью → MBook»; mbook://rules?url=… — правила источников (ADR-075).
        .dictionaryImportAlert()
        .onOpenURL(perform: handleOpenURL)
        .dropDestination(for: URL.self) { urls, _ in
            let books = urls.filter(Self.isBookFile)
            guard !books.isEmpty else { return false }
            Task { await model.importBooks(books) }
            return true
        }
        .alert("Не получилось", isPresented: Binding(get: { model.errorMessage != nil }, set: { if !$0 { model.errorMessage = nil } })) {
            Button("Ладно", role: .cancel) {}
        } message: { Text(model.errorMessage ?? "") }
        .alert("Новая коллекция", isPresented: Binding(get: { newCollection != nil }, set: { if !$0 { newCollection = nil } })) {
            TextField("Название", text: Binding(get: { newCollection ?? "" }, set: { newCollection = $0 }))
            Button("Отмена", role: .cancel) { newCollection = nil }
            Button("Создать") {
                let name = newCollection ?? ""
                newCollection = nil
                Task { await model.createCollection(name) }
            }
        }
    }

    private func presentedSheets(_ view: some View) -> some View {
        view
        // «Что почитать» (ADR-121): книга — своим окном, лист закрывается.
        .sheet(isPresented: $showsReadNext) {
            ReadNextSheet(store: model.store) { record in
                showsReadNext = false
                openWindow(value: record.id)
            }
        }
        // Меню «Файл» → «Что почитать…», Siri или Команды.
        .onChange(of: ReadNextRouter.shared.showSheet) { _, show in
            if show, ReadNextRouter.shared.takeShowSheet() { showsReadNext = true }
        }
        .task { if ReadNextRouter.shared.takeShowSheet() { showsReadNext = true } }
        .sheet(item: $editing) { record in
            BookMetadataEditor(record: record, currentCover: model.covers.cached(record.id)) { edit in
                Task { await model.apply(edit) }
            }
        }
        .sheet(item: $metadataBatch) { batch in
            MetadataBatchView(store: model.store, books: batch.books, covers: { model.covers.cached($0) }) { ids in
                Task { await model.metadataChanged(ids) }
            }
        }
        .sheet(item: $layersFor) { record in
            NavigationStack {
                NotesLayersView(record: record, store: model.store)
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Готово") { layersFor = nil } } }
            }
            .frame(minWidth: 480, minHeight: 420)
        }
        .sheet(item: $difficultyFor) { record in
            BookDifficultySheet(record: record, store: model.store)
        }
        .sheet(item: $deadlineFor) { record in
            DeadlineEditor(store: model.store, book: record) { _ in Task { await model.refresh() } }
        }
        .sheet(item: $versionChangesFor) { record in
            VersionChangesBookSheet(record: record, store: model.store) { locator in
                IntentRouter.shared.handoff = HandoffJump(bookID: record.id, locator: locator)
                openWindow(value: record.id)
            }
        }
        .task(id: model.books.count) { versionChangeIDs = await model.store.booksWithVersionChanges() }
        .onReceive(NotificationCenter.default.publisher(for: .bookVersionChangesUpdated)) { _ in
            Task { versionChangeIDs = await model.store.booksWithVersionChanges() }
        }
        .sheet(item: $passesFor) { record in
            ReadingPassesView(record: record, store: model.store) { Task { await model.refresh() } }
                .frame(minWidth: 520, minHeight: 520)
        }
        .sheet(item: $markingChapters) { record in
            ChapterMarkupView(store: model.store, bookID: record.id, title: record.title)
        }
        .sheet(item: $correctingText) { record in
            TextCorrectorView(store: model.store, bookID: record.id, title: record.title)
        }
        .sheet(isPresented: $showsMergeFiles) {
            MergeFilesView(store: model.store) { _ in Task { await model.refresh() } }
        }
        .sheet(item: $lookingUp) { record in
            MetadataLookupView(record: record, store: model.store, currentCover: model.covers.cached(record.id)) { id in
                Task { await model.metadataChanged([id]) }
            }
        }
        .sheet(item: $editingSmart) { edit in
            SmartCollectionEditor(
                collection: edit.collection,
                preview: { await model.previewCount($0) },
                onSave: { smart in Task { await model.save(smart) } },
                onDelete: edit.collection.map { smart in { Task { await model.deleteSmart(smart.id) } } }
            )
        }
        .sheet(isPresented: $showsFicbook) {
            FicbookBrowser(store: model.store) { Task { await model.refresh() } }
        }
        .sheet(isPresented: $showsComics) {
            PublicDomainComicsBrowser(store: model.store) { Task { await model.refresh() } }
        }
        .sheet(isPresented: $showsBubble) {
            BubbleBrowser(store: model.store) { Task { await model.refresh() } }
        }
        .sheet(isPresented: $showsCalibre) {
            CalibreImportView(store: model.store) { Task { await model.refresh() } }
        }
        .sheet(isPresented: $showsReadingImport) {
            ReadingImportView(store: model.store) { Task { await model.refresh() } }
        }
        .onReceive(NotificationCenter.default.publisher(for: .wishlistChanged)) { _ in
            Task { await model.refresh() }
        }
        // Бумажные книги (ADR-119) — число в боковой панели.
        .onReceive(NotificationCenter.default.publisher(for: .paperBooksChanged)) { _ in
            Task { await model.refresh() }
        }
        .sheet(isPresented: $showsPaperFinder) {
            LibraryPaperFinder(books: model.books) { record in openWindow(value: record.id) }
        }
        .sheet(isPresented: $showsDuplicates) {
            DuplicatesView(store: model.store) { Task { await model.refresh() } }
        }
        .sheet(isPresented: $showsDigest) {
            ArticleDigestView(store: model.store) { Task { await model.refresh() } }
        }
        .sheet(isPresented: $showsLinkImport) {
            LinkImportView(store: model.store) { Task { await model.refresh() } }
        }
        .sheet(item: $linkImportRequest) { request in
            LinkImportView(store: model.store, text: request.text, autoStart: true) { Task { await model.refresh() } }
        }
        .sheet(item: $bibliographyExport) { request in
            BibliographyExportView(records: request.books, name: request.name)
        }
        // Добавили книгу, которая уже есть на полке в другой версии (ADR-048).
    }

    @ViewBuilder
    private var shelf: some View {
        if model.books.isEmpty {
            ContentUnavailableView {
                Label("Книг пока нет", systemImage: "books.vertical")
            } description: {
                Text("Перетащите EPUB или FB2 в это окно или нажмите ⌘O.")
            } actions: {
                Button("Добавить книги") { isImporterPresented = true }
                if let sampleBookURL {
                    Button("Открыть пример") { Task { await model.importBooks([sampleBookURL]) } }
                }
            }
        } else if model.visibleBooks.isEmpty && model.smartPaper.isEmpty {
            ContentUnavailableView.search(text: model.query)
        } else {
            ScrollView {
                // Открытая серия (ADR-115): продолжить, дозагрузить, выбрать с № по №.
                if let stack = model.currentSeries {
                    MacSeriesBar(stack: stack, model: model, downloads: downloads, selection: $selection) {
                        openWindow(value: $0.id)
                    }
                    .padding(.horizontal, 24)
                    .padding(.top, 12)
                }
                UpdatesBanner { Task { await model.refresh() } }
                    .padding(.horizontal, 24)
                    .padding(.top, 12)
                // Нашлись новинки авторов и продолжения циклов (ADR-116).
                if let updates {
                    NewReleasesBanner(center: updates.releases) { pane = .releases }
                        .padding(.horizontal, 24)
                        .padding(.top, 12)
                }
                // В декабре и январе — «Итоги года готовы» (ADR-083).
                YearRecapBanner(store: model.store, insets: EdgeInsets(top: 12, leading: 24, bottom: 0, trailing: 24))
                // Книги со сроком «дочитать к» — сколько ещё читать сегодня (ADR-088).
                DeadlineTodayBanner(store: model.store, insets: EdgeInsets(top: 12, leading: 24, bottom: 0, trailing: 24)) {
                    openWindow(value: $0.id)
                }
                // Уснули под книгу — «Вернуть» (ADR-096).
                SleepReturnBanner(store: model.store, insets: EdgeInsets(top: 12, leading: 24, bottom: 0, trailing: 24)) {
                    openWindow(value: $0.id)
                }
                // Книга в реальном времени — что пришло сегодня (ADR-102).
                RealTimeTodayBanner(store: model.store, insets: EdgeInsets(top: 12, leading: 24, bottom: 0, trailing: 24)) {
                    openWindow(value: $0.id)
                }
                LazyVGrid(columns: Self.columns, spacing: 26) {
                    ForEach(model.visibleItems) { item in
                        switch item {
                        case .book(let record): shelfCell(record)
                        case .series(let stack):
                            MacSeriesCover(stack: stack, model: model)
                                // Серия открывается как раздел «Серии» боковой панели.
                                .onTapGesture { pane = .shelf(.series(stack.books[0].series?.trimmingCharacters(in: .whitespaces) ?? stack.name)) }
                                .contextMenu {
                                    if let next = stack.next {
                                        Button("Продолжить: \(next.title)") { openWindow(value: next.id) }
                                    }
                                    Button("Открыть серию") {
                                        pane = .shelf(.series(stack.books[0].series?.trimmingCharacters(in: .whitespaces) ?? stack.name))
                                    }
                                }
                        }
                    }
                }
                .padding(24)
                // Умная полка: бумажные книги под её условиями (ADR-119).
                if !model.smartPaper.isEmpty {
                    SmartPaperBlock(store: model.store, books: model.smartPaper) { hash in
                        if let record = model.books.first(where: { $0.contentHash == hash }) { openWindow(value: record.id) }
                    }
                    .padding(.horizontal, 24)
                    .padding(.bottom, 24)
                }
            }
            .overlay(alignment: .bottom) {
                if model.isImporting { ProgressView("Добавляю…").padding().background(.regularMaterial, in: Capsule()).padding() }
            }
        }
    }

    private func shelfCell(_ record: BookRecord) -> some View {
        MacShelfCover(record: record, model: model, selected: selection.contains(record.id))
            .onTapGesture(count: 2) { openWindow(value: record.id) }
            // ⌘-щелчок — добавить к выбору: «Дополнить сведения» для нескольких книг.
            .gesture(TapGesture().modifiers(.command).onEnded {
                if selection.contains(record.id) { selection.remove(record.id) } else { selection.insert(record.id) }
            })
            .onTapGesture { selection = [record.id] }
            .contextMenu { actions(record) }
    }

    /// Файл из Finder, mbook://rules?url=… (ADR-075) и mbook://import?url=… — ссылка, DOI
    /// или arXiv (ADR-118), как на iPhone.
    private func handleOpenURL(_ url: URL) {
        if RuleImportCenter.isRulesLink(url) {
            RuleImportCenter.shared.receive(link: url)
            return
        }
        if url.scheme == "mbook", url.host() == "import" {
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let target: String = items.first(where: { $0.name == "url" })?.value ?? ""
            if target.isEmpty {
                showsLinkImport = true
            } else {
                linkImportRequest = LinkImportRequest(text: target)
            }
            return
        }
        guard url.isFileURL else { return }
        Task { await model.importBooks([url]) }
    }

    /// Список литературы из панели: выбранные книги, иначе вся видимая полка.
    private func exportBibliography() {
        let chosen = model.visibleBooks.filter { selection.contains($0.id) }
        let books = chosen.isEmpty ? model.visibleBooks : chosen
        var name = String(localized: "Библиотека")
        if case .shelf(.collection(let id)) = pane, let collection = model.collections.first(where: { $0.id == id }) { name = collection.name }
        bibliographyExport = BibliographyRequest(books: books, name: chosen.isEmpty ? name : String(localized: "Список литературы"))
    }

    @ViewBuilder
    private func actions(_ record: BookRecord) -> some View {
        Button("Открыть") { openWindow(value: record.id) }
        Button("Изменить…") { editing = record }
        Button("Найти сведения…") { lookingUp = record }
        if LibraryStore.canMarkChapters(record) {
            Button("Разметить главы…") { markingChapters = record }
        }
        if TextLayer.supports(record) {
            Button(record.format == .pdf ? String(localized: "Вашей вёрсткой и исправить текст…") : String(localized: "Исправить текст…")) {
                correctingText = record
            }
        }
        Button(selection.count > 1 && selection.contains(record.id)
               ? String(localized: "Дополнить сведения (\(selection.count))…") : String(localized: "Дополнить сведения…")) {
            let ids = selection.contains(record.id) ? selection : [record.id]
            metadataBatch = MetadataBatch(books: model.books.filter { ids.contains($0.id) })
        }
        if BibliographyExport.eligible(record) {
            Button(selection.count > 1 && selection.contains(record.id)
                   ? String(localized: "Список литературы (\(selection.count))…") : String(localized: "В BibTeX или RIS…")) {
                let ids = selection.contains(record.id) ? selection : [record.id]
                let books = model.books.filter { ids.contains($0.id) }
                bibliographyExport = BibliographyRequest(books: books, name: books.count == 1 ? record.title : String(localized: "Список литературы"))
            }
        }
        if !record.format.isAudio {
            Menu("Перевод или оригинал") {
                Button(record.pairedBookID == nil ? String(localized: "✓ Нет") : String(localized: "Нет")) { Task { await model.pair(record, with: nil) } }
                ForEach(model.books.filter { $0.id != record.id && !$0.format.isAudio }.sorted { $0.sortTitle < $1.sortTitle }) { book in
                    Button(book.id == record.pairedBookID ? "✓ \(book.title)" : book.title) {
                        Task { await model.pair(record, with: book.id) }
                    }
                }
            }
        }
        audioLinkMenu(record)
        if BookDifficultyCenter.shared.state(for: record) != .unavailable {
            Button("Сложность для меня…") { difficultyFor = record }
        }
        if !record.isFinished {
            Button(record.deadline == nil ? String(localized: "Дочитать к сроку…") : String(localized: "Срок…")) { deadlineFor = record }
        }
        // Прочтения (ADR-099): у перечитанной или дочитанной книги.
        if !record.format.isAudio, record.isFinished || record.progression > 0.001 {
            Button("Прочтения…") { passesFor = record }
        }
        if versionChangeIDs.contains(record.id) {
            Button("Что изменилось…") { versionChangesFor = record }
        }
        // Сканы PDF и DjVu: распознавание текста (ADR-062); у остальных книг пункта нет.
        OCRReaderMenu(record: record)
        Button("Показать в Finder") { Task { await model.reveal(record) } }
        if !record.format.isAudio {
            Menu("Поделиться") { ShareWithNotesMenu(record: record, store: model.store) }
            Button("Заметки других…") { layersFor = record }
            FamilyShelfPutButton(record: record)
        }
        Menu("Коллекции") {
            ForEach(model.collections) { collection in
                Toggle(collection.name, isOn: Binding(
                    get: { collection.bookIDs.contains(record.id) },
                    set: { value in Task { await model.setBook(record, in: collection, member: value) } }
                ))
            }
        }
        // Следить ли за новинками авторов книги (ADR-116).
        if let updates { ReleaseFollowMenu(record: record, center: updates.releases) }
        Divider()
        Button("Удалить", role: .destructive) { Task { await model.delete(record) } }
    }

    /// Книга и аудиокнига: у текста — аудиоверсия, у аудиокниги — её текст.
    @ViewBuilder
    private func audioLinkMenu(_ record: BookRecord) -> some View {
        let candidates = model.books.filter { $0.id != record.id && $0.format.isAudio != record.format.isAudio }
            .sorted { $0.sortTitle < $1.sortTitle }
        let linked = record.format.isAudio
            ? model.books.first { $0.audiobookID == record.id }?.id
            : record.audiobookID
        if !candidates.isEmpty {
            Menu(record.format.isAudio ? String(localized: "Текст книги") : String(localized: "Аудиоверсия")) {
                Button(linked == nil ? String(localized: "✓ Нет") : String(localized: "Нет")) {
                    Task {
                        if record.format.isAudio {
                            if let linked { await model.linkAudiobook(text: linked, audio: nil) }
                        } else {
                            await model.linkAudiobook(text: record.id, audio: nil)
                        }
                    }
                }
                ForEach(candidates) { book in
                    Button(book.id == linked ? "✓ \(book.title)" : book.title) {
                        Task {
                            if record.format.isAudio {
                                if let linked { await model.linkAudiobook(text: linked, audio: nil) }
                                await model.linkAudiobook(text: book.id, audio: record.id)
                            } else {
                                await model.linkAudiobook(text: record.id, audio: book.id)
                            }
                        }
                    }
                }
            }
        }
    }

    static var importTypes: [UTType] { BookFileTypes.importTypes }

    static func isBookFile(_ url: URL) -> Bool { BookFileTypes.isBookFile(url) }
}

/// Обложка в ячейке полки Mac: грузится, когда ячейка попала на экран (ADR-068).
struct MacShelfCover: View {
    let record: BookRecord
    let model: MacLibraryModel
    let selected: Bool
    @State private var loaded: NSImage?

    private struct Key: Equatable {
        let id: UUID
        let hasCover: Bool
        let revision: Int
    }

    var body: some View {
        MacCoverView(record: record, image: loaded ?? model.coverImage(record.id), selected: selected)
            .task(id: Key(id: record.id, hasCover: record.hasCover, revision: model.coverRevision)) {
                loaded = await model.loadCover(record)
            }
    }
}

struct MacCoverView: View {
    let record: BookRecord
    let image: NSImage?
    let selected: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack {
                if let image {
                    // Размер задаёт ячейка: широкая обложка (разворот комикса) не распирает её.
                    Color.clear.overlay { Image(nsImage: image).resizable().aspectRatio(contentMode: .fill) }
                } else {
                    LinearGradient(colors: [.indigo.opacity(0.85), .teal.opacity(0.75)], startPoint: .topLeading, endPoint: .bottomTrailing)
                        .overlay(
                            VStack(spacing: 6) {
                                Text(record.title).font(.callout.weight(.semibold)).multilineTextAlignment(.center).lineLimit(4)
                                Text(record.authorLine).font(.caption).opacity(0.85).lineLimit(2)
                            }
                            .foregroundStyle(.white)
                            .padding(10)
                        )
                }
            }
            .frame(height: 210)
            .frame(maxWidth: .infinity)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(selected ? Color.accentColor : Color.secondary.opacity(0.25), lineWidth: selected ? 3 : 1))
            .overlay(alignment: .bottom) {
                if record.progression > 0.001, !record.isFinished {
                    GeometryReader { proxy in
                        Rectangle().fill(Color.accentColor).frame(width: proxy.size.width * record.progression)
                    }
                    .frame(height: 4)
                }
            }
            .overlay(alignment: .bottomLeading) {
                if record.format.isAudio {
                    Image(systemName: "headphones").font(.caption.weight(.bold)).foregroundStyle(.white)
                        .padding(5).background(.black.opacity(0.55), in: Circle()).padding(6).padding(.bottom, 4)
                        .help("Аудиокнига")
                } else if record.hasMediaOverlay == true {
                    // EPUB со встроенной озвучкой (ADR-078).
                    Image(systemName: "waveform").font(.caption.weight(.bold)).foregroundStyle(.white)
                        .padding(5).background(.black.opacity(0.55), in: Circle()).padding(6).padding(.bottom, 4)
                        .help("Книга с озвучкой")
                }
            }
            .overlay(alignment: .topTrailing) {
                if record.isFinished {
                    Image(systemName: "checkmark.circle.fill").symbolRenderingMode(.palette)
                        .foregroundStyle(.white, .green).font(.title3).padding(6)
                }
            }
            // Сложность для читателя (ADR-087), если метка включена в настройках.
            .overlay(alignment: .topLeading) { BookDifficultyBadge(record: record) }
            .shadow(color: .black.opacity(0.15), radius: 4, y: 2)
            Text(record.title).font(.callout.weight(.medium)).lineLimit(2)
            Text(record.authorLine).font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
        .contentShape(Rectangle())
    }
}

/// Окно книги: грузит книгу по идентификатору и выбирает нужную читалку.
public struct MacBookWindow: View {
    let bookID: UUID?
    let store: LibraryStore
    let settingsStore: ReaderSettingsStore
    @State private var opened: (record: BookRecord, document: any BookDocument)?
    @State private var revision = 0
    @State private var failure: String?
    @Environment(\.openWindow) private var openWindow

    public init(bookID: UUID?, store: LibraryStore, settingsStore: ReaderSettingsStore) {
        self.bookID = bookID
        self.store = store
        self.settingsStore = settingsStore
    }

    public var body: some View {
        Group {
            if let opened {
                if let audiobook = opened.document as? AudiobookDocument {
                    AudiobookPlayerView(record: opened.record, document: audiobook, store: store,
                                        onOpenBook: { openWindow(value: $0.id) })
                } else if let pdf = opened.document as? PDFBookDocument {
                    PDFReaderView(record: opened.record, data: pdf.data, store: store)
                } else if let comic = opened.document as? ComicDocument {
                    MacComicView(record: opened.record, document: comic, store: store)
                } else if let djvu = opened.document as? DjVuBookDocument {
                    DjVuReaderView(record: opened.record, document: djvu, store: store)
                } else if opened.document.layout.isFixed, let epub = opened.document as? EPUBDocument {
                    MacFixedLayoutView(record: opened.record, document: epub, store: store)
                } else {
                    MacReaderView(record: opened.record, document: opened.document, store: store, settingsStore: settingsStore)
                        .id(revision)
                }
            } else if let failure {
                ContentUnavailableView("Не открывается", systemImage: "exclamationmark.triangle", description: Text(failure))
            } else {
                ProgressView()
            }
        }
        .frame(minWidth: 520, minHeight: 480)
        .task(id: bookID) {
            guard let bookID, let record = await store.book(id: bookID) else {
                failure = String(localized: "Книги больше нет в библиотеке.")
                return
            }
            do { opened = (record, try await store.open(record)) } catch { failure = error.localizedDescription }
        }
        // Разметку глав сменили (ADR-085): места уже в новых главах — книга открывается заново.
        .onReceive(NotificationCenter.default.publisher(for: .libraryChaptersChanged)) { note in
            guard let bookID, note.userInfo?["bookID"] as? UUID == bookID else { return }
            Task {
                guard let record = await store.book(id: bookID), let document = try? await store.open(record) else { return }
                opened = (record, document)
                revision += 1
            }
        }
    }
}

/// «Правка → Найти в книгах…» (⌘⇧F): окно библиотеки, раздел поиска по тексту.
public struct LibrarySearchCommands: Commands {
    @Environment(\.openWindow) private var openWindow

    public init() {}

    public var body: some Commands {
        CommandGroup(after: .textEditing) {
            Button("Найти в книгах…") {
                IntentRouter.shared.showTextSearch = true
                openWindow(id: "library")
            }
            .keyboardShortcut("f", modifiers: [.command, .shift])
        }
        // «Что почитать» (ADR-121) — к окну библиотеки, лист там.
        CommandGroup(after: .newItem) {
            Button("Что почитать…") {
                ReadNextRouter.shared.showSheet = true
                openWindow(id: "library")
            }
            .keyboardShortcut("r", modifiers: [.command, .option])
        }
    }
}

/// Настройки (⌘,): шрифт, кегль, интерлиньяж, поля, выключка, тема.
public struct MacSettingsView: View {
    @Bindable var store: ReaderSettingsStore

    public init(store: ReaderSettingsStore) {
        self.store = store
    }

    public var body: some View {
        Form {
            FontFamilyRows(settings: $store.settings)
            LabeledContent("Кегль") {
                Stepper("\(Int(store.settings.fontSize))", value: $store.settings.fontSize, in: 12...40)
            }
            LabeledContent("Интерлиньяж") {
                Stepper(store.settings.lineHeightMultiple.formatted(.number.precision(.fractionLength(1))),
                        value: $store.settings.lineHeightMultiple, in: 1.0...2.2, step: 0.1)
            }
            LabeledContent("Поля") {
                Stepper("\(Int(store.settings.horizontalMargin))", value: $store.settings.horizontalMargin, in: 8...80, step: 4)
            }
            Toggle("Выключка по формату", isOn: $store.settings.justified)
            Toggle("Переносы", isOn: $store.settings.hyphenation)
            Toggle("Уважать оформление книги", isOn: $store.settings.respectBookStyles)
            ParagraphSettingsSection(settings: $store.settings)
            TypographySettingsSection(settings: $store.settings)
            ChapterOpeningSection(settings: $store.settings)
            FootnoteSettingsSection(settings: $store.settings)
            FocusSettingsSection(settings: $store.settings)
            EasyReadingSection(settings: $store.settings)
            Picker(store.settings.autoTheme == .off ? String(localized: "Тема") : String(localized: "Тема днём"), selection: $store.settings.theme) {
                ForEach(ReaderTheme.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            ThemeScheduleSection(settings: $store.settings)
            // Именованное оформление — общее для всех устройств (ADR-074).
            ReaderPresetsSection(settings: $store.settings)
            // Подбор по замеру темпа (ADR-106).
            CalibrationSettingsSection(settings: $store.settings)
            // После перерыва — карточка «Вы не открывали книгу…» (ADR-089).
            ReturnRecapSettingsSection()
            // Уснул под книгу — вернуться к месту; на Mac — только по бездействию (ADR-096).
            SleepSettingsSection()
            // Закладка на том, что звучит, и заметка голосом; ⌘⇧D (ADR-117).
            VoiceMomentSettingsSection()
            RolePlaySettingsSection()
            // Уровень текста и новые слова на обложках книг на иностранном языке (ADR-087).
            BookDifficultyBadgeToggle()
        }
        .formStyle(.grouped)
        .frame(width: 420)
        .padding()
    }
}
#endif
