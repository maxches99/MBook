#if canImport(UIKit)
import CoreSpotlight
import MBookReader
import MBookDomain
import MBookLibrary
import MBookOPDS
import MBookSharedUI
import SwiftUI
import UniformTypeIdentifiers

/// Полка. В MVP — сетка обложек, импорт и переход в читалку.
public struct LibraryScene: View {
    @State private var model: LibraryViewModel
    @State private var isImporterPresented = false
    /// «Склеить файлы в одну книгу» (ADR-085).
    @State private var showsMergeFiles = false
    @State private var opening: OpenedBook?
    @State private var isOpening = false
    @State private var showsStats = false
    @State private var showsDigest = false
    /// «Что почитать» (ADR-121).
    @State private var showsReadNext = false
    @State private var showsVocabulary = false
    @State private var showsCatalogs = false
    /// Центр загрузок из меню «+».
    @State private var showsDownloads = false
    @State private var showsSettings = false
    /// Книга по ссылке: что вставить в поле и качать ли сразу.
    @State private var linkImport: LinkRequest?
    @State private var showsDuplicates = false
    /// Книга и место по бумажной странице (ADR-097).
    @State private var showsPaperFinder = false
    @State private var showsCalibre = false
    @State private var showsFicbook = false
    @State private var showsComics = false
    @State private var showsBubble = false
    @State private var showsArticleDigest = false
    @State private var showsArticleFeeds = false
    @State private var showsReadingImport = false
    /// Передача по Wi-Fi: книги с компьютера через браузер (ADR-057).
    @State private var showsWiFiTransfer = false
    /// «Новое для вас» листом — на iPhone (ADR-116).
    @State private var showsReleases = false
    /// «Дополнить сведения» (ADR-059): книги полки, какие видны сейчас.
    @State private var metadataBatch: MetadataBatch?
    /// «Найти сведения» из меню книги на полке.
    @State private var lookingUp: BookRecord?
    @State private var openedSeries: SeriesRef?

    struct MetadataBatch: Identifiable {
        let id = UUID()
        var books: [BookRecord]
    }
    /// Список литературы файлом .bib или .ris (ADR-118): полка, коллекция или книга.
    @State private var bibliographyExport: BibliographyRequest?

    struct BibliographyRequest: Identifiable {
        let id = UUID()
        var books: [BookRecord]
        var name: String
    }
    /// «Хочу прочитать» из «Поделиться»: черновик карточки со сведениями со страницы.
    @State private var wishDraft: WishlistItem?
    /// Бумажная книга (ADR-119): снимок шкафа, штрихкод или вручную.
    @State private var paperAdding: PaperAddKind?
    /// Умная полка в редакторе (ADR-082): новая (nil внутри) или существующая.
    @State private var editingSmart: SmartEdit?

    struct SmartEdit: Identifiable {
        let id = UUID()
        var collection: SmartCollection?
    }
    @Environment(\.scenePhase) private var scenePhase
    @Environment(UpdateCenter.self) private var updates: UpdateCenter?
    @Environment(BookVersionCenter.self) private var versions: BookVersionCenter?
    /// Пришла книга с заметками (ADR-063): спросить, что с ней делать.
    @Environment(SharedNotesCenter.self) private var sharedNotes: SharedNotesCenter?
    /// Пришёл файл профиля (ADR-074): показать, что добавилось.
    @Environment(ProfileCenter.self) private var profileCenter: ProfileCenter?
    /// Резервная копия: присланный файл — экран восстановления (ADR-095).
    @Environment(BackupCenter.self) private var backupCenter: BackupCenter?
    /// Поиск по тексту всех книг (ADR-051) — общий на приложение.
    @Environment(LibrarySearchCenter.self) private var librarySearch: LibrarySearchCenter?
    /// Общая семейная полка (ADR-081).
    @Environment(FamilyShelfController.self) private var family: FamilyShelfController?
    /// «Читать вместе» (ADR-100): нет книги сессии — лист здесь, на полке.
    @Environment(ReadTogetherCenter.self) private var together: ReadTogetherCenter?
    /// Что ищет поле полки: названия или текст книг.
    @State private var searchScope = SearchScope.titles

    enum SearchScope: Hashable {
        case titles, text
    }
    /// Входящие «Поделиться» уже разбираются.
    @State private var isTakingInbox = false
    @State private var section: Section? = .shelf
    /// Карточка книги, подтверждение удаления, имя новой коллекции.
    @State private var details: BookRef?
    @State private var deleting: BookRecord?
    @State private var newCollection: NewCollection?
    @State private var renaming: BookCollection?
    @State private var renameText = ""
    /// Открытая книга окна: iPadOS восстанавливает её, когда возвращает окно.
    @SceneStorage("library.openBook") private var openBookID = ""
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.openWindow) private var openWindow
    @Environment(\.supportsMultipleWindows) private var supportsMultipleWindows
    /// Загрузки живут дольше окна и даже процесса — они общие на приложение.
    private let downloads: DownloadCenter
    private var catalogStore: CatalogStore { downloads.catalogStore }

    private let settingsStore: ReaderSettingsStore
    private let sampleBookURL: URL?
    private let sync: SyncController?

    struct BookRef: Identifiable { let id: UUID }

    struct LinkRequest: Identifiable {
        let id = UUID()
        var text = ""
        var autoStart = false
    }

    /// Новая коллекция — пустая или сразу с книгой, из меню которой её создали.
    struct NewCollection { var name = ""; var book: BookRecord? }
    /// Серия, открытая из стопки на полке (ADR-115).
    struct SeriesRef: Identifiable, Hashable { var id: String { name }; let name: String }

    struct OpenedBook: Identifiable {
        let record: BookRecord
        let document: any BookDocument
        var id: UUID { record.id }
    }

    public init(
        store: LibraryStore,
        settingsStore: ReaderSettingsStore,
        downloads: DownloadCenter,
        sync: SyncController? = nil,
        sampleBookURL: URL? = nil
    ) {
        _model = State(wrappedValue: LibraryViewModel(store: store))
        self.downloads = downloads
        self.sync = sync
        self.settingsStore = settingsStore
        self.sampleBookURL = sampleBookURL
    }

    private static let columns = [GridItem(.adaptive(minimum: 116, maximum: 180), spacing: 18)]

    /// Разделы боковой панели на iPad. На iPhone каталоги и статистика — листы,
    /// коллекции — в меню отбора.
    enum Section: Hashable {
        case shelf, catalogs, stats, settings
        case digest, vocabulary
        case wishlist
        /// Бумажные книги (ADR-119).
        case paper
        /// Общая семейная полка (ADR-081) — в боковой панели, когда папка выбрана.
        case family
        /// «Новое для вас» (ADR-116) — когда поиск новинок включён.
        case releases
        case collection(UUID)
        case smart(UUID)

        static let main: [Section] = [.shelf, .wishlist, .paper, .catalogs, .stats, .digest, .vocabulary, .settings]

        var title: String {
            switch self {
            case .shelf: String(localized: "Полка")
            case .catalogs: String(localized: "Каталоги")
            case .stats: String(localized: "Статистика")
            case .settings: String(localized: "Настройки")
            case .digest: String(localized: "Подборка дня")
            case .vocabulary: String(localized: "Словарик")
            case .wishlist: String(localized: "Хочу прочитать")
            case .paper: String(localized: "На бумаге")
            case .family: String(localized: "Общая полка")
            case .releases: String(localized: "Новое для вас")
            case .collection, .smart: ""
            }
        }

        var icon: String {
            switch self {
            case .shelf: "books.vertical"
            case .catalogs: "globe"
            case .stats: "chart.bar"
            case .settings: "gearshape"
            case .digest: "quote.bubble"
            case .vocabulary: "character.book.closed"
            case .wishlist: "bookmark"
            case .paper: "book.closed"
            case .family: "person.2"
            case .releases: "sparkles"
            case .collection: "rectangle.stack"
            case .smart: SmartCollection.defaultIcon
            }
        }
    }

    public var body: some View {
        // Тело разбито на части: одной цепочкой компилятор не успевает вывести тип.
        offers(presentedSheets(content))
            .sheet(item: $linkImport) { request in
                LinkImportView(store: model.store, text: request.text, autoStart: request.autoStart) {
                    Task { await model.refresh() }
                }
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active {
                    Task { await takeInbox() }
                    updates?.checkIfDue()
                }
                if phase == .background {
                    let store = model.store
                    Task {
                        await WidgetPublisher.publish(store)
                        await SpotlightIndexer.reindex(store)
                    }
                }
            }
            // Команда «Открыть книгу» или «Читать вслух» пришла, когда полка уже на экране.
            .onChange(of: IntentRouter.shared.openBook) { _, id in
                if id != nil { Task { await model.refresh(); takeIntent() } }
            }
            .modifier(ReadTogetherPrompts(center: together, place: .library))
            // Синхронизация сдвинула место или принесла цитаты — прогресс на обложках.
            .onReceive(NotificationCenter.default.publisher(for: .syncDidUpdateBook)) { _ in
                Task { await model.refresh() }
            }
            // Из папки «Входящие» пришли книги.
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
            .sheet(item: $details) { ref in
                BookDetailView(bookID: ref.id, model: model) { record in open(record) }
            }
            .fullScreenCover(item: $opening) { opened in
                BookReader(record: opened.record, document: opened.document, store: model.store, settingsStore: settingsStore,
                           onOpenBook: { next in
                               // Следующая книга серии: закрыть эту и открыть ту, когда лист уехал.
                               opening = nil
                               Task {
                                   try? await Task.sleep(for: .milliseconds(450))
                                   open(next)
                               }
                           })
            }
            .alert(
                String(localized: "Не получилось"),
                isPresented: Binding(get: { model.errorMessage != nil }, set: { if !$0 { model.errorMessage = nil } })
            ) {
                Button("Ладно", role: .cancel) { model.errorMessage = nil }
            } message: {
                Text(model.errorMessage ?? "")
            }
            .alert("Новая коллекция", isPresented: Binding(get: { newCollection != nil }, set: { if !$0 { newCollection = nil } })) {
                TextField("Название", text: Binding(get: { newCollection?.name ?? "" }, set: { newCollection?.name = $0 }))
                Button("Отмена", role: .cancel) { newCollection = nil }
                Button("Создать") {
                    guard let request = newCollection else { return }
                    newCollection = nil
                    Task { await model.createCollection(named: request.name, with: request.book) }
                }
            } message: {
                if let book = newCollection?.book { Text("В неё сразу попадёт «\(book.title)».") }
            }
            .alert("Переименовать коллекцию", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
                TextField("Название", text: $renameText)
                Button("Отмена", role: .cancel) { renaming = nil }
                Button("Сохранить") {
                    guard let collection = renaming else { return }
                    renaming = nil
                    Task { await model.renameCollection(collection, to: renameText) }
                }
            }
            .confirmationDialog(
                String(localized: "Удалить «\(deleting?.title ?? "")»?"),
                isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                titleVisibility: .visible
            ) {
                Button("Удалить книгу, закладки и цитаты", role: .destructive) {
                    guard let record = deleting else { return }
                    deleting = nil
                    Task { await model.delete(record) }
                }
            } message: {
                Text("Файл книги удалится с устройства. Это не отменить.")
            }
            .task {
                await model.refresh()
                await takeInbox()
                takeIntent()
                takeSmartShelf()
                takeShowDigest()
                takeShowNewReleases()
                if let query = Benchmark.bookQuery,
                   let record = model.books.first(where: { $0.title.localizedCaseInsensitiveContains(query) }) {
                    open(record)
                } else if opening == nil, let id = UUID(uuidString: openBookID),
                   let record = model.books.first(where: { $0.id == id }) {
                    open(record)
                }
                // Виджеты и Spotlight — после того, как книга уже открывается: раньше читатель
                // ждал их, а у большой полки это секунды (ADR-068).
                await WidgetPublisher.publish(model.store)
                await SpotlightIndexer.reindex(model.store)
            }
            // Книга из каталога легла на полку — в любом окне, даже скачанная в фоне.
            .onChange(of: downloads.importedCount) { Task { await model.refresh() } }
            // Книги добавили, удалили или заменили файл — индекс поиска по тексту догоняет.
            .onChange(of: model.contentRevision) { librarySearch?.libraryChanged() }
            .onOpenURL(perform: handleURL)
            .dictionaryImportAlert()
            // Найденное в Spotlight: книга или цитата.
            .onContinueUserActivity(CSSearchableItemActionType) { activity in
                guard let id = activity.userInfo?[CSSearchableItemActivityIdentifier] as? String,
                      let target = SpotlightIndexer.target(from: id) else { return }
                IntentRouter.shared.open(target)
                takeIntent()
            }
            // Handoff: эту книгу читают на другом устройстве — продолжить здесь.
            .onContinueUserActivity(ReadingHandoff.activityType) { activity in
                guard let payload = ReadingHandoff.payload(from: activity.userInfo) else { return }
                Task { await continueReading(payload) }
            }
            .onChange(of: opening == nil) { _, closed in
                if closed {
                    openBookID = ""
                    Task { await model.refresh() }
                }
            }
            // Коллекция в боковой панели iPad — та же полка с отбором.
            .onChange(of: section) { _, selected in
                switch selected {
                case .collection(let id): model.filter = .collection(id)
                case .smart(let id): model.filter = .smart(id)
                case .shelf:
                    switch model.filter {
                    case .collection, .smart, .wishlist, .familyShelf, .paper: model.filter = .all
                    default: break
                    }
                default: break
                }
            }
    }

    private var content: some View {
        Group {
            if sizeClass == .regular {
                splitView
            } else {
                compactStack
            }
        }
        .fileImporter(
            isPresented: $isImporterPresented,
            allowedContentTypes: Self.importTypes,
            allowsMultipleSelection: true
        ) { result in
            switch result {
            case .success(let urls): Task { await model.importBooks(at: urls) }
            case .failure(let error): model.errorMessage = error.localizedDescription
            }
        }
    }

    private func presentedSheets(_ view: some View) -> some View {
        view
        .sheet(isPresented: $showsCatalogs) { catalogsView(embedded: false) }
        .sheet(isPresented: $showsDownloads) { DownloadsListView(downloads: downloads) }
        // «Что почитать» (ADR-121): книга открывается, когда лист уехал.
        .sheet(isPresented: $showsReadNext) {
            ReadNextSheet(store: model.store) { record in
                showsReadNext = false
                Task {
                    try? await Task.sleep(for: .milliseconds(450))
                    open(record)
                }
            }
        }
        // Siri или Команды: «Что почитать» с открытием приложения.
        .onChange(of: ReadNextRouter.shared.showSheet) { _, show in
            if show { takeReadNext() }
        }
        .task { takeReadNext() }
        .sheet(isPresented: $showsMergeFiles) {
            MergeFilesView(store: model.store) { _ in Task { await model.refresh() } }
        }
        .sheet(isPresented: $showsStats) {
            StatsView(store: model.store, books: model.books) { id, locator in openInBook(id, at: locator) }
        }
        .sheet(isPresented: $showsDigest) {
            QuoteDigestView(store: model.store) { item in openInBook(item.book.id, highlight: item.id) }
        }
        .sheet(isPresented: $showsVocabulary) {
            VocabularyScreen(store: model.store) { entry in openInBook(entry.book.id, word: entry.id) }
        }
        // Нажали на уведомление «Подборка дня».
        .onChange(of: IntentRouter.shared.showDigest) { _, show in
            if show { takeShowDigest() }
        }
        // Нажали на уведомление о новинках (ADR-116).
        .onChange(of: IntentRouter.shared.showNewReleases) { _, show in
            if show { takeShowNewReleases() }
        }
        .sheet(isPresented: $showsReleases) {
            if let updates { NavigationStack { NewReleasesView(center: updates.releases) } }
        }
        .sheet(item: $editingSmart) { edit in
            SmartCollectionEditor(
                collection: edit.collection,
                preview: { await model.previewCount($0) },
                onSave: { smart in Task { await model.save(smart) } },
                onDelete: edit.collection.map { smart in { Task { await model.deleteSmart(smart.id) } } }
            )
        }
        .fullScreenCover(isPresented: $showsFicbook) {
            FicbookBrowser(store: model.store) { Task { await model.refresh() } }
        }
        .fullScreenCover(isPresented: $showsComics) {
            PublicDomainComicsBrowser(store: model.store) { Task { await model.refresh() } }
        }
        .fullScreenCover(isPresented: $showsBubble) {
            BubbleBrowser(store: model.store) { Task { await model.refresh() } }
        }
        .sheet(isPresented: $showsCalibre) {
            CalibreImportView(store: model.store) { Task { await model.refresh() } }
        }
        .sheet(isPresented: $showsArticleDigest) {
            ArticleDigestView(store: model.store) { Task { await model.refresh() } }
        }
        .articleFeedsSheet(isPresented: $showsArticleFeeds, updates: updates) { Task { await model.refresh() } }
        .sheet(isPresented: $showsReadingImport) {
            ReadingImportView(store: model.store) { Task { await model.refresh() } }
        }
        .sheet(isPresented: $showsWiFiTransfer, onDismiss: { Task { await model.refresh() } }) {
            WiFiTransferView(store: model.store) { Task { await model.refresh() } }
        }
        .sheet(item: $wishDraft) { draft in
            WishlistItemEditor(item: draft, isNew: true) { item in
                Task {
                    await WishlistLink.save(item, to: model.store)
                    await model.refresh()
                    showWishlist()
                }
            }
        }
        // Список «Хочу прочитать» изменился — число в боковой панели тоже.
        .onReceive(NotificationCenter.default.publisher(for: .wishlistChanged)) { _ in
            Task { await model.refresh() }
        }
        // Бумажные книги (ADR-119): добавили — открыть бумажную полку; изменились — число в боковой панели.
        .paperAddSheet($paperAdding, store: model.store) {
            Task { await model.refresh() }
            showPaper()
        }
        .onReceive(NotificationCenter.default.publisher(for: .paperBooksChanged)) { _ in
            Task { await model.refresh() }
        }
        .sheet(isPresented: $showsPaperFinder) {
            LibraryPaperFinder(books: model.books) { record in open(record) }
        }
        .sheet(isPresented: $showsDuplicates) {
            DuplicatesView(store: model.store) { Task { await model.refresh() } }
        }
        .sheet(item: $metadataBatch) { batch in
            MetadataBatchView(store: model.store, books: batch.books, covers: { model.covers.cached($0) }) { ids in
                Task { await model.metadataChanged(ids) }
            }
        }
        .sheet(item: $lookingUp) { record in
            MetadataLookupView(record: record, store: model.store, currentCover: model.covers.cached(record.id)) { id in
                Task { await model.metadataChanged([id]) }
            }
        }
        .sheet(isPresented: $showsSettings) { AppSettingsView(sync: sync, updates: updates) }
        .sheet(item: $bibliographyExport) { request in
            BibliographyExportView(records: request.books, name: request.name)
        }
        // Добавили книгу, которая уже есть на полке в другой версии, — спросить,
        // когда читатель вернётся на полку (лист поверх листа не показать).
    }

    /// Вопросы после импорта: новая версия книги (ADR-048) и присланная книга с заметками (ADR-063).
    private func offers(_ view: some View) -> some View {
        view
            .bookVersionOffers(versions, suspended: isPresentingOther)
            .onChange(of: versions?.revision) { Task { await model.refresh() } }
            .sharedNotesOffer(sharedNotes, suspended: isPresentingOther || (versions?.isPresenting ?? false))
            .ruleImportOffer(
                suspended: isPresentingOther || (versions?.isPresenting ?? false) || (sharedNotes?.isPresenting ?? false)
            )
            .profileImportReport(profileCenter)
            .backupRestoreSheet(backupCenter)
            .onChange(of: sharedNotes?.revision) { Task { await model.refresh() } }
            // Умные полки (ADR-082): найденные обновления и поиск по тексту — их условия.
            .onChange(of: updatedBookIDs, initial: true) { model.smartSource.setUpdated(updatedBookIDs) }
            .task { model.smartSource.textSearch = librarySearch }
            // Индекс дорос — условия «Слова в тексте» спрашиваются заново.
            .onChange(of: librarySearch?.revision) { model.reloadSmart() }
            // Команда «Открыть умную полку».
            .onChange(of: IntentRouter.shared.openSmartShelf) { _, id in
                if id != nil { Task { await model.refresh(); takeSmartShelf() } }
            }
    }

    private var updatedBookIDs: Set<UUID> { updates.map { Set($0.bookUpdates.keys) } ?? [] }

    /// Умная полка из команды: отбор полки, на iPad — раздел боковой панели.
    private func takeSmartShelf() {
        // Полки ещё не прочитаны — команда подождёт `refresh`.
        guard let id = IntentRouter.shared.openSmartShelf,
              model.smartCollections.contains(where: { $0.id == id }) else { return }
        _ = IntentRouter.shared.takeOpenSmartShelf()
        opening = nil
        if sizeClass == .regular { section = .smart(id) }
        model.filter = .smart(id)
    }

    /// На экране уже что-то поверх полки.
    private var isPresentingOther: Bool {
        isImporterPresented || opening != nil || showsStats || showsDigest || showsReadNext || showsVocabulary || showsCatalogs
            || showsSettings || linkImport != nil || showsDuplicates || showsCalibre || showsFicbook || showsComics
            || showsBubble || showsArticleDigest || showsMergeFiles || showsArticleFeeds || showsWiFiTransfer || showsReleases || editingSmart != nil || details != nil || deleting != nil
            || newCollection != nil || renaming != nil || model.errorMessage != nil || model.isBusy
    }

    // MARK: - Разметка

    /// iPhone и узкое окно iPad: полка, остальное — листами из панели инструментов.
    private var compactStack: some View {
        NavigationStack {
            shelf
                // Кнопки подписаны текстом, а не одной картинкой: в панели видна иконка,
                // а не поместившиеся уходят в меню «…» — там без текста строка пустая.
                // Каталоги OPDS — в меню «Добавить»: семь кнопок на iPhone не помещались.
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("Статистика чтения", systemImage: "chart.bar") { showsStats = true }
                    }
                    ToolbarItem(placement: .topBarLeading) {
                        Button("Настройки", systemImage: "gearshape") { showsSettings = true }
                    }
                    ToolbarItem(placement: .topBarLeading) {
                        Menu("Цитаты и слова", systemImage: "quote.bubble") {
                            Button("Подборка дня", systemImage: "quote.bubble") { showsDigest = true }
                            Button("Словарик", systemImage: "character.book.closed") { showsVocabulary = true }
                        }
                    }
                    ToolbarItem(placement: .primaryAction) { readNextButton }
                    ToolbarItem(placement: .primaryAction) { arrangeMenu }
                    ToolbarItem(placement: .primaryAction) { addButton }
                }
        }
    }

    /// iPad: разделы в боковой панели, как в «Книгах» и «Файлах».
    private var splitView: some View {
        NavigationSplitView {
            List(selection: $section) {
                ForEach(sidebarSections, id: \.self) { item in
                    Label(item.title, systemImage: item.icon)
                        .badge(badge(for: item))
                        .tag(item)
                }
                SwiftUI.Section("Коллекции") {
                    ForEach(model.collections) { collection in
                        Label(collection.name, systemImage: "rectangle.stack")
                            .badge(collection.bookIDs.count)
                            .tag(Section.collection(collection.id))
                            .contextMenu { collectionActions(collection) }
                    }
                    Button { newCollection = NewCollection() } label: {
                        Label("Новая коллекция", systemImage: "plus")
                    }
                }
                SwiftUI.Section("Умные полки") {
                    ForEach(model.smartCollections) { smart in
                        Label(smart.name, systemImage: smart.symbol)
                            .tag(Section.smart(smart.id))
                            .contextMenu {
                                Button("Изменить…", systemImage: "slider.horizontal.3") { editingSmart = SmartEdit(collection: smart) }
                                Button("Удалить полку", systemImage: "trash", role: .destructive) {
                                    if section == .smart(smart.id) { section = .shelf }
                                    Task { await model.deleteSmart(smart.id) }
                                }
                            }
                    }
                    Button { editingSmart = SmartEdit() } label: {
                        Label("Умная полка", systemImage: "plus")
                    }
                }
            }
            .navigationTitle("MBook")
        } detail: {
            // Своя идентичность у каждого раздела — см. MacLibraryView: иначе SwiftUI
            // переиспользует стек колонки и падает на путях разных типов.
            Group {
            switch section ?? .shelf {
            case .shelf, .collection, .smart:
                NavigationStack {
                    shelf.toolbar {
                        ToolbarItem(placement: .primaryAction) { readNextButton }
                        ToolbarItem(placement: .primaryAction) { arrangeMenu }
                        ToolbarItem(placement: .primaryAction) { addButton }
                    }
                }
            case .catalogs:
                catalogsView(embedded: true)
            case .stats:
                StatsView(store: model.store, books: model.books, isEmbedded: true) { id, locator in
                    openInBook(id, at: locator)
                }
            case .digest:
                QuoteDigestView(store: model.store, isEmbedded: true) { item in openInBook(item.book.id, highlight: item.id) }
            case .vocabulary:
                VocabularyScreen(store: model.store, isEmbedded: true) { entry in openInBook(entry.book.id, word: entry.id) }
            case .wishlist:
                NavigationStack { wishlist(query: "") }
            case .paper:
                NavigationStack { paperShelf(query: "") }
            case .family:
                NavigationStack { familyShelf(query: "") }
            case .releases:
                if let updates { NavigationStack { NewReleasesView(center: updates.releases, isEmbedded: true) } }
            case .settings:
                AppSettingsView(sync: sync, updates: updates, isEmbedded: true)
            }
            }
            .id(detailIdentity)
        }
    }

    /// Полка, коллекции и умные коллекции — один стек (меняется только отбор),
    /// остальные разделы — каждый свой.
    private var detailIdentity: String {
        switch section ?? .shelf {
        case .shelf, .collection, .smart: "shelf"
        default: String(describing: section ?? .shelf)
        }
    }

    private func badge(for section: Section) -> Int {
        switch section {
        case .shelf: model.books.count
        case .catalogs: downloads.activeCount
        case .wishlist: model.wishlistCount
        case .paper: model.paperCount
        case .family: family?.newCount ?? 0
        case .releases: updates?.releases.newCount ?? 0
        case .stats, .settings, .digest, .vocabulary, .collection, .smart: 0
        }
    }

    /// Разделы боковой панели: «Общая полка» — после «Хочу прочитать», если папка выбрана.
    private var sidebarSections: [Section] {
        var list = Section.main
        if family?.isConfigured == true { list.insert(.family, at: (list.firstIndex(of: .wishlist) ?? 0) + 1) }
        // «Новое для вас» — после «Хочу прочитать» и общей полки.
        if updates?.releases.isEnabled == true {
            list.insert(.releases, at: (list.firstIndex(of: .family) ?? list.firstIndex(of: .wishlist) ?? 0) + 1)
        }
        return list
    }

    @ViewBuilder
    private func collectionActions(_ collection: BookCollection) -> some View {
        Button("Переименовать", systemImage: "pencil") {
            renameText = collection.name
            renaming = collection
        }
        Button("Список литературы…", systemImage: "text.book.closed") {
            let members = Set(collection.bookIDs)
            bibliographyExport = BibliographyRequest(books: model.books.filter { members.contains($0.id) }, name: collection.name)
        }
        Button("Удалить коллекцию", systemImage: "trash", role: .destructive) {
            if section == .collection(collection.id) { section = .shelf }
            if model.filter == .collection(collection.id) { model.filter = .all }
            Task { await model.deleteCollection(collection) }
        }
    }

    private var shelf: some View {
        Group {
            if model.filter == .wishlist {
                // iPhone: «Хочу прочитать» — отбор полки, поиск — по списку.
                wishlist(query: model.query)
            } else if model.filter == .paper {
                paperShelf(query: model.query)
            } else if model.filter == .familyShelf {
                familyShelf(query: model.query)
            } else if model.books.isEmpty {
                emptyState
            } else if searchScope == .text, !model.query.isEmpty, let librarySearch {
                LibraryTextSearchView(center: librarySearch, query: model.query, books: model.books) { record in
                    open(record)
                }
            } else if model.visibleBooks.isEmpty && model.smartPaper.isEmpty {
                if model.query.isEmpty {
                    ContentUnavailableView(
                        String(localized: "Здесь пусто"),
                        systemImage: "books.vertical",
                        description: Text(emptyFilterHint)
                    )
                } else {
                    ContentUnavailableView.search(text: model.query)
                }
            } else {
                grid
            }
        }
        .navigationTitle(model.filterTitle)
        .navigationDestination(item: $openedSeries) { ref in
            SeriesShelfView(name: ref.name, model: model, downloads: downloads, open: open) { record in
                bookActions(record)
            }
        }
        .searchable(text: $model.query, prompt: searchScope == .text ? Text("Слова или «фраза» в тексте книг") : Text("Название, автор, серия"))
        .searchScopes($searchScope) {
            Text("Названия").tag(SearchScope.titles)
            Text("Текст книг").tag(SearchScope.text)
        }
        // Книги можно бросить на полку прямо из «Файлов» (iPad, Split View).
        .dropDestination(for: URL.self) { urls, _ in
            let books = urls.filter { Self.isBookFile($0) }
            guard !books.isEmpty else { return false }
            Task { await model.importBooks(at: books) }
            return true
        }
        .overlay { if isOpening || (model.isBusy && model.importProgress == nil) { ProgressView().controlSize(.large) } }
        .safeAreaInset(edge: .bottom) { importBar }
        // Идёт таймер бумажного чтения — полоса с переходом к нему (на бумажной полке он в списке).
        .paperTimerInset(store: model.store, hidden: model.filter == .paper)
    }

    private var emptyFilterHint: String {
        switch model.filter {
        case .collection: String(localized: "Добавьте книги в коллекцию из меню обложки или из карточки книги.")
        case .smart: String(localized: "Пока ни одна книга не подходит под условия полки.")
        case .reading: String(localized: "Начатые книги появятся здесь.")
        case .finished: String(localized: "Дочитанные книги появятся здесь.")
        default: String(localized: "Под отбор не попала ни одна книга.")
        }
    }

    /// Пакетный импорт идёт с прогрессом и отменой: сотня книг из папки — это минуты.
    @ViewBuilder
    private var importBar: some View {
        if let progress = model.importProgress {
            HStack(spacing: 12) {
                ProgressView(value: Double(progress.done), total: Double(progress.total))
                    .frame(maxWidth: 160)
                Text("Добавлено \(progress.done) из \(progress.total)")
                    .font(.footnote.monospacedDigit())
                Button("Отменить") { model.cancelImport() }
                    .font(.footnote.weight(.semibold))
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.regularMaterial, in: Capsule())
            .padding(.bottom, 8)
        }
    }

    /// Порядок и отбор полки: одно меню, как «Вид» в «Файлах».
    private var arrangeMenu: some View {
        Menu {
            Picker("Порядок", selection: $model.shelfSort) {
                ForEach(Shelf.Sort.allCases) { sort in Text(sort.title).tag(sort) }
            }
            Picker("Серии стопкой", selection: $model.stacking) {
                ForEach(SeriesStacking.allCases) { mode in Text(mode.title).tag(mode) }
            }
            .pickerStyle(.menu)
            Picker("Показать", selection: $model.filter) {
                Text("Все книги").tag(Shelf.Filter.all)
                Text("Читаю").tag(Shelf.Filter.reading)
                Text("Не начатые").tag(Shelf.Filter.unread)
                Text("Прочитанные").tag(Shelf.Filter.finished)
                if sizeClass != .regular {
                    Label("Хочу прочитать", systemImage: "bookmark").tag(Shelf.Filter.wishlist)
                    Label("На бумаге", systemImage: "book.closed").tag(Shelf.Filter.paper)
                    if family?.isConfigured == true {
                        Label(family?.newCount ?? 0 > 0 ? String(localized: "Общая полка (\(family?.newCount ?? 0) новых)") : String(localized: "Общая полка"),
                              systemImage: "person.2").tag(Shelf.Filter.familyShelf)
                    }
                }
            }
            if !model.collections.isEmpty {
                Picker("Коллекции", selection: $model.filter) {
                    ForEach(model.collections) { collection in
                        Text(collection.name).tag(Shelf.Filter.collection(collection.id))
                    }
                }
                .pickerStyle(.menu)
            }
            if !model.series.isEmpty {
                Picker("Серии", selection: $model.filter) {
                    ForEach(model.series, id: \.self) { name in Text(name).tag(Shelf.Filter.series(name)) }
                }
                .pickerStyle(.menu)
            }
            Button("Новая коллекция…", systemImage: "plus") { newCollection = NewCollection() }
            if !model.smartCollections.isEmpty {
                Picker("Умные полки", selection: $model.filter) {
                    ForEach(model.smartCollections) { smart in
                        Label(smart.name, systemImage: smart.symbol).tag(Shelf.Filter.smart(smart.id))
                    }
                }
                .pickerStyle(.menu)
            }
            Button("Умная полка…", systemImage: SmartCollection.defaultIcon) { editingSmart = SmartEdit() }
            if case .smart(let id) = model.filter, let smart = model.smartCollections.first(where: { $0.id == id }) {
                Button("Изменить «\(smart.name)»…", systemImage: "slider.horizontal.3") { editingSmart = SmartEdit(collection: smart) }
            }
            Button("Дубликаты…", systemImage: "square.on.square") { showsDuplicates = true }
            Button("Найти по бумажной странице…", systemImage: "text.viewfinder") { showsPaperFinder = true }
                .disabled(model.books.isEmpty)
            Button("Дополнить сведения…", systemImage: "text.magnifyingglass") {
                metadataBatch = MetadataBatch(books: model.visibleBooks)
            }
            .disabled(model.visibleBooks.isEmpty)
            Button("Список литературы…", systemImage: "text.book.closed") {
                bibliographyExport = BibliographyRequest(books: model.visibleBooks, name: model.filterTitle)
            }
            .disabled(model.visibleBooks.isEmpty)
            // Открытой коллекцией можно управлять прямо отсюда — на iPhone боковой панели нет.
            if case .collection(let id) = model.filter, let collection = model.collections.first(where: { $0.id == id }) {
                SwiftUI.Section(collection.name) { collectionActions(collection) }
            }
        } label: {
            Label("Порядок и отбор",
                  systemImage: model.filter == .all
                      ? "line.3.horizontal.decrease.circle"
                      : "line.3.horizontal.decrease.circle.fill")
        }
    }

    private var addButton: some View {
        Menu {
            Button("Из файлов", systemImage: "folder") { isImporterPresented = true }
                .keyboardShortcut("o", modifiers: .command)
            Button("По ссылке…", systemImage: "link") { linkImport = LinkRequest() }
                .keyboardShortcut("l", modifiers: .command)
            Button("Передача по Wi-Fi…", systemImage: "wifi") { showsWiFiTransfer = true }
            Button("Из Calibre…", systemImage: "books.vertical") { showsCalibre = true }
            Button("С Книги фанфиков…", systemImage: "globe") { showsFicbook = true }
            Button("Комиксы из общественного достояния…", systemImage: "books.vertical.circle") { showsComics = true }
            Button("Мои комиксы Bubble…", systemImage: "bubble.left.and.bubble.right") { showsBubble = true }
            Button("Сборник статей…", systemImage: "newspaper") { showsArticleDigest = true }
            Button("Склеить файлы в одну книгу…", systemImage: "doc.on.doc") { showsMergeFiles = true }
            if updates != nil {
                Button("Ленты статей…", systemImage: "dot.radiowaves.up.forward") { showsArticleFeeds = true }
                Button("Новое для вас…", systemImage: "sparkles") { showReleases() }
            }
            Button("История из других сервисов…", systemImage: "clock.arrow.circlepath") { showsReadingImport = true }
            downloadsButton(downloads) { showsDownloads = true }
            // На iPad каталоги — раздел боковой панели, на iPhone — отсюда.
            if sizeClass != .regular {
                Button("Каталоги OPDS…", systemImage: "network") { showsCatalogs = true }
            }
            SwiftUI.Section { PaperAddButtons(adding: $paperAdding) }
        } label: {
            Label("Добавить книгу", systemImage: "plus")
        }
    }

    /// Ссылки в приложение: mbook://open, mbook://import, mbook://rules, mbook://vocabulary,
    /// mbook://digest, файлы из «Открыть в…».
    private func handleURL(_ url: URL) {
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        // mbook://rules?url=https://… — правила источников комиксов: предпросмотр, потом добавить (ADR-075).
        if RuleImportCenter.isRulesLink(url) {
            RuleImportCenter.shared.receive(link: url)
            return
        }
        // mbook://open?book=… — из виджета и Live Activity: тем же путём, что Команды.
        if url.scheme == "mbook", url.host() == "open" {
            IntentRouter.shared.openBook = query.first { $0.name == "book" }?.value.flatMap(UUID.init)
            takeIntent()
            return
        }
        // mbook://vocabulary и mbook://digest — из виджетов «Слово дня» и «Цитата дня» (ADR-080).
        if url.scheme == "mbook", url.host() == "vocabulary" {
            IntentRouter.shared.showVocabulary = true
            takeShowVocabulary()
            return
        }
        if url.scheme == "mbook", url.host() == "digest" {
            IntentRouter.shared.showDigest = true
            takeShowDigest()
            return
        }
        // mbook://import?url=… — из Команд и закладок Safari.
        if url.scheme == "mbook" {
            let target = query.first { $0.name == "url" }?.value ?? ""
            linkImport = LinkRequest(text: target, autoStart: !target.isEmpty)
            return
        }
        // «Открыть в…» из «Файлов» и других приложений.
        Task { await model.importBooks(at: [url]) }
    }

    /// Книга из Handoff: найти по хешу файла, записать место и открыть. Если
    /// она уже открыта — читалка сама перейдёт к месту.
    private func continueReading(_ payload: ReadingHandoff.Payload) async {
        await model.refresh()
        guard let record = ReadingHandoff.book(for: payload, in: model.books) else {
            model.errorMessage = ReadingHandoff.missingMessage(payload)
            return
        }
        IntentRouter.shared.handoff = HandoffJump(bookID: record.id, locator: payload.locator)
        guard opening?.record.id != record.id else { return }
        await model.store.updateProgress(bookID: record.id, locator: payload.locator)
        await model.refresh()
        IntentRouter.shared.openBook = record.id
        takeIntent()
    }

    /// Книга из Команд: открыть (закрыв текущую, если это другая).
    /// Из подборки или словарика — в книгу, к цитате или слову. Лист успевает
    /// уехать, прежде чем откроется книга.
    private func openInBook(_ bookID: UUID, highlight: UUID? = nil, word: UUID? = nil) {
        showsDigest = false
        showsVocabulary = false
        Task {
            try? await Task.sleep(for: .milliseconds(450))
            IntentRouter.shared.highlight = highlight
            IntentRouter.shared.word = word
            IntentRouter.shared.openBook = bookID
        }
    }

    /// Место из тепловой карты книги в статистике (ADR-060): лист уезжает, книга
    /// открывается и переходит туда, как по Handoff.
    private func openInBook(_ bookID: UUID, at locator: ReadingLocator) {
        showsStats = false
        Task {
            try? await Task.sleep(for: .milliseconds(450))
            IntentRouter.shared.handoff = HandoffJump(bookID: bookID, locator: locator)
            IntentRouter.shared.openBook = bookID
        }
    }

    /// «Что почитать» (ADR-121): 3–5 книг с полки под время и настроение.
    private var readNextButton: some View {
        Button("Что почитать", systemImage: "sparkles") { showsReadNext = true }
            .disabled(model.books.isEmpty)
    }

    private func takeReadNext() {
        guard ReadNextRouter.shared.takeShowSheet() else { return }
        guard opening != nil else {
            showsReadNext = true
            return
        }
        // Открыта книга: сначала закрыть её, лист — когда обложка уехала.
        opening = nil
        Task {
            try? await Task.sleep(for: .milliseconds(450))
            showsReadNext = true
        }
    }

    private func takeShowDigest() {
        guard IntentRouter.shared.takeShowDigest() else { return }
        if sizeClass == .regular { section = .digest } else { showsDigest = true }
    }

    private func takeShowNewReleases() {
        guard IntentRouter.shared.takeShowNewReleases() else { return }
        showReleases()
    }

    /// «Новое для вас»: на iPad — раздел боковой панели, на iPhone — лист.
    private func showReleases() {
        opening = nil
        if sizeClass == .regular { section = .releases } else { showsReleases = true }
    }

    private func takeShowVocabulary() {
        guard IntentRouter.shared.takeShowVocabulary() else { return }
        if sizeClass == .regular { section = .vocabulary } else { showsVocabulary = true }
    }

    private func takeIntent() {
        guard let id = IntentRouter.shared.takeOpenBook(),
              let record = model.books.first(where: { $0.id == id }) else { return }
        guard opening?.record.id != id else { return }
        if opening != nil {
            opening = nil
            Task {
                try? await Task.sleep(for: .milliseconds(450))
                open(record)
            }
        } else {
            open(record)
        }
    }

    /// Входящие расширения «Поделиться»: файлы — на полку, ссылки — скачать;
    /// если на странице несколько книг — спросить, какую.
    private func takeInbox() async {
        // Идёт другой импорт — входящие подождут следующего раза: иначе файл
        // удалился бы из входящих, не попав на полку.
        guard !model.isBusy, !isTakingInbox else { return }
        // Запуск зовёт сюда дважды — из `.task` и при переходе в `.active`; флаг
        // ставится до первого `await`, иначе второй вызов возьмёт те же файлы.
        isTakingInbox = true
        defer { isTakingInbox = false }
        let items = SharedInbox.pending()
        let files = items.compactMap { item -> URL? in if case .file(let url) = item { return url } else { return nil } }
        if !files.isEmpty {
            await model.importBooks(at: files)
            for item in items { if case .file = item { SharedInbox.remove(item) } }
        }
        // «Хочу прочитать» из «Поделиться»: сведения со страницы — в карточку на проверку.
        for item in items {
            guard case .wish(let url) = item else { continue }
            SharedInbox.remove(item)
            wishDraft = await WishlistLink.draft(for: url)
            return
        }
        for item in items {
            guard case .link(let url) = item else { continue }
            SharedInbox.remove(item)
            // AO3: серия качается долго, а закрытой работе нужен вход — это в окне ссылки.
            if AO3.link(url) != nil {
                linkImport = LinkRequest(text: url.absoluteString, autoStart: true)
                return
            }
            do {
                switch try await LinkImporter().inspect(url) {
                case .page(let data, let pageURL):
                    // Обычная страница — статьёй «прочитать позже».
                    _ = try await ArticleImporter().save(page: data, url: pageURL, to: model.store)
                    await model.refresh()
                case .book(.file(let file, let source)):
                    if case .imported(let record)? = try? await model.store.importBook(from: file) {
                        await model.store.setSource(bookID: record.id, url: source)
                    }
                    try? FileManager.default.removeItem(at: file.deletingLastPathComponent())
                    await model.refresh()
                case .book(.choices):
                    linkImport = LinkRequest(text: url.absoluteString, autoStart: true)
                    return
                }
            } catch {
                model.errorMessage = "\(url.host() ?? url.absoluteString): \(error.localizedDescription)"
            }
        }
    }

    private func catalogsView(embedded: Bool) -> some View {
        CatalogsView(
            catalogStore: catalogStore,
            downloads: downloads,
            libraryTitles: Set(model.books.map { $0.title.lowercased() }),
            isEmbedded: embedded
        )
    }

    /// «Хочу прочитать»: книга из «Уже на полке» открывается по хешу файла.
    private func wishlist(query: String) -> some View {
        WishlistView(store: model.store, downloads: downloads, query: query) { hash in
            guard let record = model.books.first(where: { $0.contentHash == hash }) else { return }
            open(record)
        }
    }

    /// Общая полка: книга открывается из общей папки и ложится в библиотеку.
    @ViewBuilder
    private func familyShelf(query: String) -> some View {
        if let family {
            FamilyShelfView(family: family, query: query) { record in
                Task {
                    await model.refresh()
                    open(record)
                }
            }
        }
    }

    private func showWishlist() {
        if sizeClass == .regular { section = .wishlist } else { model.filter = .wishlist }
    }

    /// Бумажная полка (ADR-119): электронная копия открывается по хешу файла.
    private func paperShelf(query: String) -> some View {
        PaperShelfView(store: model.store, query: query) { hash in
            guard let record = model.books.first(where: { $0.contentHash == hash }) else { return }
            open(record)
        }
    }

    private func showPaper() {
        if sizeClass == .regular { section = .paper } else { model.filter = .paper }
    }

    static var importTypes: [UTType] { BookFileTypes.importTypes }

    static func isBookFile(_ url: URL) -> Bool { BookFileTypes.isBookFile(url) }

    private var grid: some View {
        ScrollView {
            UpdatesBanner { Task { await model.refresh() } }
                .padding(.horizontal, 18)
                .padding(.top, 8)
            // Нашлись новинки авторов и продолжения циклов (ADR-116).
            if let updates {
                NewReleasesBanner(center: updates.releases) { showReleases() }
                    .padding(.horizontal, 18)
                    .padding(.top, 8)
            }
            // В декабре и январе — «Итоги года готовы» (ADR-083).
            YearRecapBanner(store: model.store, insets: EdgeInsets(top: 8, leading: 18, bottom: 0, trailing: 18))
            // Книги со сроком «дочитать к» — сколько ещё читать сегодня (ADR-088).
            DeadlineTodayBanner(store: model.store, insets: EdgeInsets(top: 8, leading: 18, bottom: 0, trailing: 18)) { open($0) }
            // Уснули под книгу — «Вернуть» (ADR-096).
            SleepReturnBanner(store: model.store, insets: EdgeInsets(top: 8, leading: 18, bottom: 0, trailing: 18)) { open($0) }
            // Книга в реальном времени — что пришло сегодня (ADR-102).
            RealTimeTodayBanner(store: model.store, insets: EdgeInsets(top: 8, leading: 18, bottom: 0, trailing: 18)) { open($0) }
            LazyVGrid(columns: Self.columns, spacing: 22) {
                ForEach(model.visibleItems) { item in
                    switch item {
                    case .book(let record):
                        Button { open(record) } label: {
                            ShelfBookCover(record: record, model: model)
                        }
                        .buttonStyle(.plain)
                        .contextMenu { bookActions(record) }
                    case .series(let stack):
                        Button { openedSeries = SeriesRef(name: stack.name) } label: {
                            ShelfSeriesCover(stack: stack, model: model)
                        }
                        .buttonStyle(.plain)
                        .contextMenu { seriesActions(stack) }
                    }
                }
            }
            .padding(18)
            // Умная полка: бумажные книги под её условиями (ADR-119).
            if !model.smartPaper.isEmpty {
                SmartPaperBlock(store: model.store, books: model.smartPaper) { hash in
                    if let record = model.books.first(where: { $0.contentHash == hash }) { open(record) }
                }
                .padding(.horizontal, 18)
                .padding(.bottom, 18)
            }
        }
    }

    @ViewBuilder
    private func seriesActions(_ stack: SeriesStack) -> some View {
        if let next = stack.next {
            Button("Продолжить", systemImage: "book") { open(next) }
        }
        Button("Открыть серию", systemImage: "square.stack") { openedSeries = SeriesRef(name: stack.name) }
        Button("Показать выпуски на полке", systemImage: "line.3.horizontal.decrease.circle") {
            model.filter = .series(stack.books[0].series?.trimmingCharacters(in: .whitespaces) ?? stack.name)
        }
    }

    @ViewBuilder
    private func bookActions(_ record: BookRecord) -> some View {
        Button("О книге", systemImage: "info.circle") { details = BookRef(id: record.id) }
        Button("Найти сведения…", systemImage: "text.magnifyingglass") { lookingUp = record }
        if BibliographyExport.eligible(record) {
            Button("В BibTeX или RIS…", systemImage: "text.book.closed") {
                bibliographyExport = BibliographyRequest(books: [record], name: record.title)
            }
        }
        Menu {
            let member = model.collections(containing: record)
            ForEach(model.collections) { collection in
                Toggle(collection.name, isOn: Binding(
                    get: { member.contains(collection.id) },
                    set: { value in Task { await model.setBook(record, in: collection, member: value) } }
                ))
            }
            Button("Новая коллекция…", systemImage: "plus") { newCollection = NewCollection(book: record) }
        } label: {
            Label("Коллекции", systemImage: "rectangle.stack")
        }
        if supportsMultipleWindows {
            Button("Открыть в новом окне", systemImage: "macwindow.badge.plus") {
                openWindow(value: record.id)
            }
        }
        Button("Удалить", systemImage: "trash", role: .destructive) { deleting = record }
    }

    private var emptyState: some View {
        ContentUnavailableView {
            Label("Книг пока нет", systemImage: "books.vertical")
        } description: {
            Text("Добавьте EPUB или FB2 — из «Файлов», через «Открыть в…» или перетаскиванием.")
        } actions: {
            Button("Добавить книгу") { isImporterPresented = true }
                .buttonStyle(.borderedProminent)
            if let sampleBookURL {
                Button("Открыть пример") {
                    Task { await model.importBooks(at: [sampleBookURL]) }
                }
            }
        }
    }

    private func open(_ record: BookRecord) {
        isOpening = true
        Task {
            defer { isOpening = false }
            guard let document = await model.document(for: record) else { return }
            opening = OpenedBook(record: record, document: document)
            openBookID = record.id.uuidString
        }
    }
}

/// Обложка в ячейке полки: грузится, когда ячейка попала на экран, и только из-за неё;
/// тысяча книг на полке не держит тысячу картинок (ADR-068).
struct ShelfBookCover: View {
    let record: BookRecord
    let model: LibraryViewModel
    @State private var loaded: UIImage?

    private struct Key: Equatable {
        let id: UUID
        let hasCover: Bool
        let revision: Int
    }

    var body: some View {
        BookCoverView(record: record, image: loaded ?? model.coverImage(record.id))
            // Сложность для читателя (ADR-087), если метка включена в настройках.
            .overlay(alignment: .topLeading) { BookDifficultyBadge(record: record) }
            .task(id: Key(id: record.id, hasCover: record.hasCover, revision: model.coverRevision)) {
                loaded = await model.loadCover(record)
            }
    }
}

struct BookCoverView: View {
    let record: BookRecord
    let image: UIImage?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Cover(record: record, image: image)
                .frame(height: 190)
                .frame(maxWidth: .infinity)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.quaternary))
                .overlay(alignment: .bottom) { progressBar }
                .overlay(alignment: .topTrailing) { finishedBadge }
                .overlay(alignment: .bottomLeading) {
                    if record.format.isAudio {
                        AudioBadge()
                    } else if record.hasMediaOverlay == true {
                        AudioBadge(systemImage: "waveform", label: "Книга с озвучкой")
                    }
                }

            Text(record.title)
                .font(.footnote.weight(.medium))
                .lineLimit(2)
                .multilineTextAlignment(.leading)
            Text(record.authorLine)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .accessibilityElement(children: .combine)
        .accessibilityValue(accessibilityProgress)
    }

    /// Картинка обложки или обложка из названия — полка не должна быть серой.
    struct Cover: View {
        let record: BookRecord
        let image: UIImage?

        var body: some View {
            ZStack {
                if let image {
                    // Размер задаёт ячейка, картинка её только заполняет: широкая
                    // обложка (разворот комикса) иначе распирает ячейку вбок.
                    Color.clear.overlay {
                        Image(uiImage: image)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                    }
                } else {
                    LinearGradient(
                        colors: [Color(.systemIndigo).opacity(0.85), Color(.systemTeal).opacity(0.75)],
                        startPoint: .topLeading, endPoint: .bottomTrailing
                    )
                    .overlay(
                        VStack(spacing: 6) {
                            Text(record.title)
                                .font(.caption.weight(.semibold))
                                .multilineTextAlignment(.center)
                                .lineLimit(4)
                            Text(record.authorLine)
                                .font(.caption2)
                                .opacity(0.85)
                                .lineLimit(2)
                        }
                        .foregroundStyle(.white)
                        .padding(10)
                    )
                }
            }
        }
    }

    private var isFinished: Bool { record.isFinished }

    private var accessibilityProgress: String {
        if isFinished { return String(localized: "Прочитана") }
        if record.progression > 0.001 { return String(localized: "Прочитано \(Int((record.progression * 100).rounded())) процентов") }
        return ""
    }

    /// Дочитанной — галочка вместо полной полосы прогресса.
    @ViewBuilder
    private var finishedBadge: some View {
        if isFinished {
            Image(systemName: "checkmark.circle.fill")
                .symbolRenderingMode(.palette)
                .foregroundStyle(.white, .green)
                .font(.title3)
                .padding(6)
                .shadow(radius: 2)
        }
    }

    @ViewBuilder
    private var progressBar: some View {
        if record.progression > 0.001, !isFinished {
            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Rectangle().fill(.ultraThinMaterial)
                    Rectangle()
                        .fill(Color.accentColor)
                        .frame(width: proxy.size.width * record.progression)
                }
            }
            .frame(height: 4)
        }
    }
}
/// Метка аудиокниги на обложке: наушники в углу. У EPUB со встроенной озвучкой
/// (ADR-078) — волна: книга читается глазами, но умеет и говорить.
struct AudioBadge: View {
    var systemImage = "headphones"
    var label: LocalizedStringKey = "Аудиокнига"

    var body: some View {
        Image(systemName: systemImage)
            .font(.caption2.weight(.bold))
            .foregroundStyle(.white)
            .padding(5)
            .background(.black.opacity(0.55), in: Circle())
            .padding(6)
            .padding(.bottom, 4)
            .accessibilityLabel(label)
    }
}
#endif
