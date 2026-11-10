#if os(macOS)
import AppKit
import MBookDictionary
import MBookDomain
import MBookLibrary
import MBookReader
import MBookSharedUI
import MBookSpeech
import MBookTypeset
import SwiftUI

/// Окно книги на Mac: слева оглавление и поиск, справа страница или разворот.
public struct MacReaderView: View {
    @State private var model: ReaderViewModel
    @State private var readAloud: ReadAloudController
    @State private var autoPage: AutoPageController
    /// Быстрое чтение по слову (ADR-079).
    @State private var rapid: RapidReadingController
    @State private var showsVoices = false
    /// Персонажи и голоса чтения по ролям (ADR-104).
    @State private var showsRoles = false
    @AppStorage(RolePlaySettings.enabledKey) private var rolePlayEnabled = false
    @State private var sidebar = NavigationSplitViewVisibility.detailOnly
    @State private var sidebarTab = SidebarTab.contents
    @State private var query = ""
    @State private var viewSize = CGSize.zero
    @State private var noteTarget: Highlight?
    @State private var tagTarget: Highlight?
    /// Отбор цитат в боковой панели по тегу (ключ тега), nil — все.
    @State private var tagFilter: String?
    @State private var noteText = ""
    @State private var nextInSeries: BookRecord?
    /// Мини-карта для «Конца книги».
    @State private var endHeatmap: BookHeatmap?
    @State private var cardText: String?
    /// Работа из списка литературы — в «Книгу по ссылке» (ADR-118).
    @State private var referenceImport: ReferenceImport?
    @State private var showsParallel = false
    /// Срок «дочитать к» (ADR-088).
    @State private var showsDeadline = false
    /// «Найти по бумажной странице» (ADR-097): на Mac — снимок из файла, «Фото» или текст.
    @State private var showsPaperFinder = false
    /// Книга в реальном времени (ADR-102).
    @State private var realTime: RealTimeController
    @State private var showsRealTime = false
    @State private var parallel: ParallelReader?
    @State private var showsInterlinear = false
    @State private var showsWordWise = false
    /// Текст в системном листе перевода, пока он открыт.
    @State private var translating: String?
    @State private var recap: RecapController
    @State private var showsRecap = false
    @State private var relations: RelationsController
    @State private var showsRelations = false
    /// «Пометки друзей» (ADR-098).
    @State private var showsFriends = false
    /// «Что изменилось» в новой версии (ADR-111).
    @State private var showsVersionChanges = false
    @State private var atlas: AtlasController
    @State private var showsAtlas = false
    @State private var recapAutoStart = false
    /// Активное чтение нон-фикшна (ADR-110) и его лист.
    @State private var activeReading: ActiveReadingController
    @State private var activeReadingSheet: ActiveReadingSheet.Tab?
    /// С какой подробности начать пересказ: с карточки после перерыва — «Подробно».
    @State private var recapMode = RecapMode.brief
    @State private var question: MacQuestionSeed?
    /// «Читать и слушать»: аудиокнига играет, предложение подсвечивается (ADR-049).
    @State private var listen: ListenAlongController
    @State private var canListenAlong = false
    @State private var showsAudioSync = false
    /// Разметка глав (ADR-085).
    @State private var showsChapterMarkup = false
    @State private var showsCorrector = false
    /// Сравнение прочтений (ADR-099).
    @State private var showsPassComparison = false
    @Environment(ExportController.self) private var export: ExportController?
    @Environment(KOSyncController.self) private var kosync: KOSyncController?
    /// «Читать вместе» через SharePlay (ADR-100).
    @Environment(ReadTogetherCenter.self) private var together: ReadTogetherCenter?
    /// Доля книги, которую KOReader уже знает: отправляем, только если сдвинулись.
    @State private var kosyncSent: Double?
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openWindow) private var openWindow
    private let settingsStore: ReaderSettingsStore

    enum SidebarTab: Hashable { case contents, bookmarks, search, names, words, heatmap, arguments }

    public init(record: BookRecord, document: any BookDocument, store: LibraryStore, settingsStore: ReaderSettingsStore) {
        let model = ReaderViewModel(record: record, document: document, store: store, settings: settingsStore.effective)
        _model = State(wrappedValue: model)
        let readAloud = ReadAloudController(model: model)
        _readAloud = State(wrappedValue: readAloud)
        let autoPage = AutoPageController(model: model, readAloud: readAloud)
        let listen = ListenAlongController(model: model)
        // Автолистание и «читать и слушать» листают сами — вместе не работают.
        autoPage.onWillStart = { [weak listen] in listen?.stop() }
        listen.onWillStart = { [weak autoPage] in autoPage?.stop() }
        _autoPage = State(wrappedValue: autoPage)
        let rapid = RapidReadingController(model: model)
        // Слова идут сами — голос, «читать и слушать» и автолистание не нужны.
        rapid.onWillStart = { [weak readAloud, weak listen, weak autoPage] in
            readAloud?.stop()
            listen?.stop()
            autoPage?.stop()
        }
        _rapid = State(wrappedValue: rapid)
        _recap = State(wrappedValue: RecapController(reader: model))
        _realTime = State(wrappedValue: RealTimeController(reader: model))
        _relations = State(wrappedValue: RelationsController(reader: model))
        _activeReading = State(wrappedValue: ActiveReadingController(reader: model))
        _atlas = State(wrappedValue: AtlasController(reader: model))
        _listen = State(wrappedValue: listen)
        self.settingsStore = settingsStore
    }

    public var body: some View {
        window
            .sheet(isPresented: $showsChapterMarkup) {
                ChapterMarkupView(store: model.store, bookID: model.record.id, title: model.title) {
                    await model.saveNow()
                }
            }
            .sheet(isPresented: $showsCorrector) {
                TextCorrectorView(store: model.store, bookID: model.record.id, title: model.title) {
                    await model.saveNow()
                }
            }
            .sheet(isPresented: $showsAudioSync) {
                if let audioID = model.record.audiobookID { AudioSyncSheet(audiobookID: audioID, store: model.store) }
            }
            // Карта готова — в меню появляется «Читать и слушать».
            .task(id: model.record.audiobookID.map { AudioSyncCenter.shared.phase(for: $0) }) {
                canListenAlong = await listen.isAvailable()
            }
            // «Читать вместе» (ADR-100): сессия этой книги связывается с окном.
            .onAppear { together?.attach(model) }
            .onDisappear { together?.detach(model) }
            .modifier(ReadTogetherPrompts(center: together, place: .reader))
            .modifier(ActiveReadingHost(controller: activeReading, sheet: $activeReadingSheet,
                                        isDark: model.settings.theme.isDarkContent))
            // Комментарий к классике (ADR-120): карточка реалии, листы, предложение включить.
            .modifier(RealiaHost(controller: model.realia, isDark: model.settings.theme.isDarkContent))
    }

    private var window: some View {
        featureSheets(windowBase)
    }

    /// Листы фич читалки отдельно от основной цепочки окна: одной цепочкой
    /// компилятор не успевает проверить типы.
    private func featureSheets(_ content: some View) -> some View {
        content
            .sheet(isPresented: $showsAtlas) {
                AtlasSheet(controller: atlas, onClose: { showsAtlas = false })
            }
            .sheet(isPresented: $showsVersionChanges) {
                VersionChangesReaderSheet(model: model, onClose: { showsVersionChanges = false })
            }
            .sheet(isPresented: $showsFriends) {
                FriendLayersView(club: model.club, screenEnd: model.screenEndPoint) { note in
                    Task { await model.go(toFriendNote: note) }
                }
            }
            .sheet(isPresented: $showsPaperFinder) {
                PaperPageFinderView(
                    scope: .book(record: model.record, document: model.bookDocument, progression: model.progression),
                    edition: model.record.paperEdition,
                    onRemoveCalibration: { id in Task { await model.removePaperCalibration(id) } }
                ) { match, page in
                    Task {
                        await model.go(to: match.searchHit)
                        if let page { await model.markPaperPage(page, spine: match.spineIndex, offset: match.characterOffset) }
                    }
                }
            }
            .sheet(isPresented: $showsDeadline) {
                DeadlineEditor(store: model.store, book: model.record) { deadline in model.deadlineChanged(deadline) }
            }
            .sheet(isPresented: $showsPassComparison) {
                NavigationStack {
                    ReadingPassComparisonView(store: model.store, bookID: model.record.id, passCount: model.passNumber)
                        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Готово") { showsPassComparison = false } } }
                }
                .frame(minWidth: 560, minHeight: 600)
            }
            .sheet(isPresented: $showsRealTime) {
                RealTimeSetupView(controller: realTime, store: model.store)
            }
    }

    private var windowBase: some View {
        NavigationSplitView(columnVisibility: $sidebar) {
            sidebarContent
                .navigationSplitViewColumnWidth(min: 220, ideal: 280)
        } detail: {
            page
        }
        .navigationTitle(model.title)
        .navigationSubtitle(windowSubtitle)
        .toolbar { toolbar }
        .onChange(of: settingsStore.effective) { _, new in model.settings = new }
        .onAppear { settingsStore.startClock() }
        .onChange(of: model.chapter == nil) { _, missing in
            guard !missing else { return }
            // Сессия «Читать вместе» ждала, пока книга откроется: встать к ведущему.
            together?.attach(model)
            takeRouterTarget()
            Task { await recap.refresh() }
            // Давно не читали — карточка; уведомление о книге больше не нужно (ADR-089).
            ReturnReminder.cancel(bookID: model.record.id)
            // Брошенную книгу открыли из «Что почитать» (ADR-121) — напомнить, о чём было, в любом случае.
            let remind = ReadNextRouter.shared.takeReminder(for: model.record.id)
            Task { await recap.prepareReturn(force: remind) }
            Task { await relations.refresh() }
            Task { await realTime.load() }
            // Handoff пришёл, пока окно открывалось.
            if let jump = IntentRouter.shared.takeHandoff(for: model.record.id) {
                Task { await model.go(to: jump.locator) }
            }
            pullKOReader()
        }
        // Handoff в уже открытую книгу.
        .onChange(of: IntentRouter.shared.handoff) { _, jump in
            guard jump != nil, model.chapter != nil,
                  let jump = IntentRouter.shared.takeHandoff(for: model.record.id) else { return }
            Task { await model.go(to: jump.locator) }
        }
        .userActivity(ReadingHandoff.activityType, element: handoffPayload) { payload, activity in
            ReadingHandoff.update(activity, with: payload)
        }
        // Приложение свернули или ушли в другое — отправить место в KOReader;
        // вернулись — забрать.
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .active:
                realTime.refreshDay()
                if model.chapter != nil { pullKOReader() }
            case .background, .inactive:
                autoPage.pause()
                rapid.pause()
                pushKOReader()
            @unknown default: break
            }
        }
        // Цитата из подборки, слово из словарика или место из поиска по книгам,
        // а окно книги уже открыто.
        .onChange(of: routerTargets) { if model.chapter != nil { takeRouterTarget() } }
        .modifier(SystemTranslation(text: $translating))
        .modifier(InterlinearTranslationHost(controller: model.interlinear))
        // Время чтения вслух — с пометкой в статистике (ADR-094).
        .onChange(of: readAloud.isActive) { _, active in model.setReadingAloud(active) }
        .onChange(of: model.position) { _, position in
            readAloud.positionChanged(to: position)
            listen.positionChanged(to: position)
            autoPage.positionChanged()
            if showsParallel { followParallel() }
        }
        .onChange(of: model.position.spineIndex) { old, new in
            recap.chapterChanged(from: old, to: new)
            relations.chapterChanged(from: old, to: new)
        }
        .sheet(item: $noteTarget) { highlight in noteEditor(highlight) }
        .sheet(item: $tagTarget) { highlight in
            HighlightTagEditor(quote: highlight.text, tags: highlight.tags, store: model.store) { tags in
                model.setTags(tags, for: highlight.id)
            }
        }

        .sheet(isPresented: $showsRecap) {
            RecapSheet(controller: recap, autoStart: recapAutoStart, mode: recapMode, onAsk: {
                showsRecap = false
                question = MacQuestionSeed(text: "", send: false)
            })
        }
        .sheet(isPresented: $showsRelations) {
            RelationsSheet(controller: relations, model: model, onClose: { showsRelations = false }, onFind: { query in
                self.query = query
                sidebarTab = .search
            })
        }
        .sheet(item: $question) { seed in
            BookQuestionsView(controller: recap, question: seed.text, autoSend: seed.send)
        }
        .sheet(item: $referenceImport) { request in
            LinkImportView(store: model.store, text: request.text, autoStart: true)
        }
        .inspector(isPresented: $showsParallel) {
            if let parallel { ParallelPanel(parallel: parallel).inspectorColumnWidth(min: 280, ideal: 380, max: 600) }
        }
        .onChange(of: showsParallel) { _, shown in
            guard shown, let paired = model.record.pairedBookID else { return }
            if parallel == nil { parallel = ParallelReader(store: model.store, pairedID: paired) }
            followParallel()
        }
        .sheet(isPresented: Binding(get: { cardText != nil }, set: { if !$0 { cardText = nil } })) {
            QuoteCardSheet(text: cardText ?? "", title: model.title, author: model.record.authors.joined(separator: ", "),
                           fontFamily: model.settings.fontFamily)
        }
        .sheet(isPresented: Binding(get: { model.reachedEnd }, set: { if !$0 { model.dismissEnd() } })) {
            BookEndView(
                record: model.record, next: nextInSeries,
                onFinish: { rating, review in Task { await model.finish(rating: rating, review: review) } },
                onOpenNext: { next in
                    model.dismissEnd()
                    openWindow(value: next.id)
                },
                onClose: { model.dismissEnd() },
                heatmap: endHeatmap,
                onCompare: model.hasPastReading ? {
                    model.dismissEnd()
                    Task {
                        try? await Task.sleep(for: .milliseconds(300))
                        showsPassComparison = true
                    }
                } : nil
            )
            .task {
                nextInSeries = await model.nextInSeries()
                endHeatmap = await model.heatmap()
            }
        }
        .onDisappear {
            readAloud.stop()
            listen.stop()
            autoPage.stop()
            rapid.abandon()
            recap.stop()
            relations.stop()
            atlas.stop()
            model.close()
            var closed = model.record
            closed.progression = model.progression
            ReturnReminder.schedule(for: closed)
            if let export { Task { await export.autoExport(await model.notesDocument()) } }
            pushKOReader()
            Task { await model.saveNow() }
        }
    }

    /// Лист поверх страницы: заметка, карточка, «Что было раньше», конец книги.
    private var coversPage: Bool {
        noteTarget != nil || tagTarget != nil || cardText != nil || showsRecap || showsRelations || showsAtlas || showsFriends || showsVersionChanges || showsVoices || showsRoles || question != nil || translating != nil || model.reachedEnd || showsPassComparison
            || activeReadingSheet != nil || activeReading.card?.expanded == true
    }

    // MARK: - KOReader и Handoff

    /// Место на сервере KOReader дальше здешнего — плашка в подвале.
    private func pullKOReader() {
        guard let kosync, kosync.isActive else { return }
        if kosyncSent == nil { kosyncSent = model.progression }
        let record = model.record
        let here = model.progression
        Task {
            guard let remote = await kosync.pull(record, localProgression: here) else { return }
            model.offerExternalProgress(spineIndex: remote.target.spineIndex, progression: remote.target.percentage, device: remote.device)
        }
    }

    /// Окно закрыли или приложение свернули: отправить место, если оно сдвинулось.
    private func pushKOReader() {
        guard let kosync, kosync.isActive, model.chapter != nil else { return }
        let progression = model.progression
        guard abs(progression - (kosyncSent ?? -1)) > 0.0001 else { return }
        kosyncSent = progression
        let record = model.record
        let spine = model.position.spineIndex
        Task { await kosync.push(record, spineIndex: spine, progression: progression) }
    }

    private var handoffPayload: ReadingHandoff.Payload? {
        guard model.chapter != nil, let locator = model.handoffLocator else { return nil }
        return ReadingHandoff.Payload(bookID: model.record.id, bookHash: model.record.contentHash, title: model.title, locator: locator)
    }

    private var routerTargets: [UUID?] {
        let router = IntentRouter.shared
        return [router.highlight, router.word, router.textJump?.id]
    }

    /// Цитата (Spotlight, подборка дня), слово (словарик) или место из поиска по
    /// книгам, к которым просили перейти, — если они из этой книги: окон книг
    /// может быть несколько.
    private func takeRouterTarget() {
        let router = IntentRouter.shared
        if let id = router.highlight, let highlight = model.annotations.highlights.first(where: { $0.id == id }) {
            _ = router.takeHighlight()
            Task { await model.go(to: highlight) }
        }
        if let id = router.word, let word = model.annotations.words.first(where: { $0.id == id }) {
            _ = router.takeWord()
            Task { await model.go(to: word) }
        }
        // Место из поиска по библиотеке — с подсветкой, как у поиска в книге.
        if let jump = router.takeTextJump(for: model.record.id) {
            Task { await model.go(to: jump.hit) }
        }
    }

    private func followParallel() {
        guard let parallel, let anchor = model.parallelAnchor else { return }
        Task { await parallel.follow(spine: anchor.spine, fraction: anchor.fraction, sourceSizes: anchor.sizes) }
    }

    // MARK: - Страница

    private var page: some View {
        GeometryReader { proxy in
            VStack(spacing: 0) {
                pageView(proxy.size)
                footer
            }
            .background(Color(cgColor: model.settings.theme.background))
            .overlay { if model.settings.warmth > 0 { WarmthOverlay(warmth: model.settings.warmth) } }
            .task(id: proxy.size) {
                viewSize = proxy.size
                let layout = pageLayout(for: proxy.size)
                await model.prepare(columnSize: layout.column, columns: layout.columns)
            }
        }
        // После перерыва — «Вы не открывали книгу 12 дней» (ADR-089).
        .overlay {
            if let card = recap.returnCard, !showsRecap {
                ReturnRecapCardView(
                    card: card,
                    onMore: recap.isVisible ? {
                        recap.dismissReturn()
                        recapAutoStart = true
                        recapMode = .detailed
                        showsRecap = true
                    } : nil,
                    onContinue: { withAnimation(.easeOut(duration: 0.18)) { recap.dismissReturn() } }
                )
            }
        }
        // Чтение изменений новой версии (ADR-111): «‹ изменение 3 из 12 ›» внизу страницы.
        .overlay(alignment: .bottom) {
            if model.versionChanges.isNavigating {
                VersionChangeNavigator(model: model).padding(.bottom, 34)
            }
        }
        // Отметили момент: диктовка заметки и плашка «Закладка: …» (ADR-117).
        .overlay(alignment: .bottom) { MomentStatusOverlay().padding(.bottom, 34) }
        // Книга в реальном времени: дальше открытого — «Откроется 5 мая» (ADR-102).
        .overlay {
            if let lock = realTime.lock {
                RealTimeLockView(
                    lock: lock, today: realTime.today,
                    onOpen: { Task { await realTime.openEarly() } },
                    onBack: realTime.canGoBack ? { Task { await realTime.backToOpen() } } : nil
                )
            }
        }
        .overlay {
            if model.chapter == nil, model.errorMessage == nil { ProgressView() }
            if let message = model.errorMessage {
                ContentUnavailableView("Не открывается", systemImage: "exclamationmark.triangle", description: Text(message))
            }
        }
        // Ушли в другое приложение — автолистание ждёт, вернуться к нему — кликом.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            autoPage.pause()
            rapid.pause()
        }
        // Быстрое чтение — поверх страницы и подвала; оглавление и панель остаются.
        .overlay {
            if rapid.isActive {
                RapidReadingView(controller: rapid, settings: model.settings) {
                    Task { await rapid.stop() }
                }
            }
        }
        .onChange(of: coversPage) { _, covered in if covered { autoPage.pause() } }
        .sheet(isPresented: $showsVoices) {
            VoicePickerView(language: model.bookLanguage) { readAloud.voiceChanged() }
        }
        .sheet(isPresented: $showsRoles) {
            RolePlaySheet(roles: readAloud.roles, export: readAloud.roleExport) { showsRoles = false }
        }
    }

    private func pageView(_ size: CGSize) -> some View {
                MacPageRepresentable(
                    content: content(for: size), onClick: handle, onTurn: turn,
                    onSelect: { range, rect, view in
                        autoPage.pause()
                        showSelectionBar(range: range, rect: rect, in: view)
                    },
                    onMenu: { range, point, view in
                        autoPage.pause()
                        return contextMenu(selection: range, at: point, in: view)
                    },
                    normalizeSelection: { [model] range in model.normalizedSelection(range, within: nil) },
                    onRuler: { forward, view in
                        let count = view.lineCount
                        Task { await model.moveRuler(forward: forward, lineCount: count) }
                    }
                )
    }

    private var footer: some View {
        HStack {
            if readAloud.isActive { readAloudControls }
            if listen.isActive {
                ListenAlongControls(listen: listen)
                    .buttonStyle(.borderless)
                    .menuStyle(.borderlessButton)
                    .font(.caption)
            }
            if autoPage.isActive { autoPageControls }
            // «Без вас с 23:40 · Вернуть» (ADR-096) — пока голос и автолистание стоят.
            if !readAloud.isActive, !autoPage.isActive, let offer = SleepCenter.shared.offer(for: model.record.id) {
                SleepReturnControls(offer: offer) { locator in Task { await model.go(to: locator) } }
                    .buttonStyle(.borderless)
                    .font(.caption)
            }
            // Книга дочитана, а читатель снова в начале (ADR-099).
            if model.offersReread, model.remoteProgress == nil {
                HStack(spacing: 8) {
                    Button("Начать перечитывание?", systemImage: "arrow.counterclockwise") {
                        Task { await model.startRereading() }
                    }
                    Button { model.declineRereading() } label: { Image(systemName: "xmark") }
                        .help("Не сейчас")
                }
                .buttonStyle(.borderless)
                .font(.caption)
            }
            if let together, together.isActive(for: model) {
                ReadTogetherCapsule(center: together, model: model)
                    .buttonStyle(.borderless)
                    .menuStyle(.borderlessButton)
                    .font(.caption)
            }
            if let remote = model.remoteProgress {
                HStack(spacing: 8) {
                    Button("\(remote.device): \(remote.locator.progression.formatted(.percent.precision(.fractionLength(0)))) · Перейти",
                           systemImage: "arrow.triangle.2.circlepath") {
                        Task { await model.acceptRemoteProgress() }
                    }
                    Button { model.dismissRemoteProgress() } label: { Image(systemName: "xmark") }
                        .help("Остаться здесь")
                }
                .buttonStyle(.borderless)
                .font(.caption)
            }
            Spacer()
            Button(model.footerText) { model.cycleFooterMode() }
                .buttonStyle(.plain)
                .font(.caption.monospacedDigit())
                .foregroundStyle(Color(cgColor: model.settings.theme.foreground).opacity(0.5))
        }
        .padding(.horizontal, 16)
        .frame(height: Self.footerHeight)
        // Автолистание: тонкая полоска над подвалом — сколько странице осталось.
        .overlay(alignment: .top) {
            if autoPage.isActive {
                AutoPageProgress(autoPage: autoPage, color: Color(cgColor: model.settings.theme.foreground))
                    .padding(.horizontal, 16)
            }
        }
    }

    /// Автолистание: медленнее, пауза, быстрее, настройки, стоп.
    private var autoPageControls: some View {
        HStack(spacing: 12) {
            Button { autoPage.adjustSpeed(faster: false) } label: { Image(systemName: "tortoise") }
                .help("Медленнее")
            Button { autoPage.togglePause() } label: {
                Image(systemName: autoPage.state == .running ? "pause.fill" : "play.fill")
            }
            .help(autoPage.state == .running ? String(localized: "Пауза") : String(localized: "Продолжить"))
            Button { autoPage.adjustSpeed(faster: true) } label: { Image(systemName: "hare") }
                .help("Быстрее")
            Text(autoPage.speed.formatted(.percent.precision(.fractionLength(0))))
                .monospacedDigit()
                .help("Темп автолистания")
            Menu {
                Toggle("Остановиться в конце главы", isOn: Binding(
                    get: { autoPage.stopsAtChapterEnd }, set: { autoPage.stopsAtChapterEnd = $0 }
                ))
                Toggle("Не гасить экран", isOn: Binding(
                    get: { autoPage.keepsScreenOn }, set: { autoPage.keepsScreenOn = $0 }
                ))
            } label: {
                Image(systemName: "gearshape")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            Button { autoPage.stop() } label: { Image(systemName: "xmark") }
                .help("Выключить автолистание")
        }
        .buttonStyle(.borderless)
        .font(.caption)
    }

    private var readAloudControls: some View {
        HStack(spacing: 12) {
            Button { readAloud.skip(forward: false) } label: { Image(systemName: "backward.fill") }
            Button { readAloud.togglePause() } label: {
                Image(systemName: readAloud.state == .speaking ? "pause.fill" : "play.fill")
            }
            Button { readAloud.skip(forward: true) } label: { Image(systemName: "forward.fill") }
            Button(readAloud.rate.formatted() + "×") { readAloud.cycleRate() }.monospacedDigit()
            SleepTimerMenu(readAloud: readAloud).menuStyle(.borderlessButton).fixedSize()
            MomentButton()
            Button { if readAloud.byRoles { showsRoles = true } else { showsVoices = true } } label: {
                Image(systemName: readAloud.byRoles ? "theatermasks" : "person.wave.2")
            }
            .help(readAloud.byRoles ? String(localized: "Голоса персонажей") : String(localized: "Голос для чтения вслух"))
            Button { readAloud.stop() } label: { Image(systemName: "xmark") }
        }
        .buttonStyle(.borderless)
        .font(.caption)
    }

    static let footerHeight: CGFloat = 30
    static let verticalMargin: CGFloat = 36

    /// Разворот, когда окно шире 1000 точек и шире, чем выше; строка — не длиннее
    /// ~34 кеглей, лишнее уходит в поля.
    private func pageLayout(for size: CGSize) -> (columns: Int, gutter: CGFloat, insets: NSEdgeInsets, column: CGSize) {
        let height = size.height - Self.footerHeight
        let columns = size.width > height && size.width >= 1000 ? 2 : 1
        let gutter: CGFloat = columns > 1 ? max(56, model.settings.horizontalMargin * 2) : 0
        var side = max(model.settings.horizontalMargin, 32)
        let measure = CGFloat(model.settings.fontSize) * 34
        let available = (size.width - side * 2 - gutter * CGFloat(columns - 1)) / CGFloat(columns)
        if available > measure { side += (available - measure) * CGFloat(columns) / 2 }
        let insets = NSEdgeInsets(top: Self.verticalMargin, left: side, bottom: 12, right: side)
        let column = CGSize(
            width: max(1, (size.width - side * 2 - gutter * CGFloat(columns - 1)) / CGFloat(columns)),
            height: max(1, height - insets.top - insets.bottom)
        )
        return (columns, gutter, insets, column)
    }

    private func content(for size: CGSize) -> MacPageView.Content? {
        guard let chapter = model.chapter, !model.currentPages.isEmpty else { return nil }
        let layout = pageLayout(for: size)
        let theme = model.settings.theme
        guard let visible = model.visibleRange else { return nil }
        // Прошлое прочтение (ADR-099) — снизу и бледно, нынешние цитаты поверх.
        var highlights = model.pastRanges
            .filter { NSIntersectionRange($0.range, visible).length > 0 }
            .map { PageHighlight(range: $0.range, color: $0.highlight.color.fill(in: theme), style: .faded) }
        highlights += model.chapterHighlights
            .filter { NSIntersectionRange($0.range, visible).length > 0 }
            .map { PageHighlight(range: $0.range, color: $0.highlight.color.fill(in: theme)) }
        highlights += model.layerRanges
            .filter { NSIntersectionRange($0, visible).length > 0 }
            .map { PageHighlight(range: $0, color: NotesLayer.underline(in: theme), style: .underline) }
        if let speech = model.speechRange, speech.spineIndex == chapter.typeset.spineIndex {
            highlights.append(PageHighlight(range: speech.range, color: theme.link.copy(alpha: 0.16) ?? theme.link))
        }
        if let search = model.highlight {
            highlights.append(PageHighlight(range: search, color: theme.searchHighlight))
        }
        // Пометки друзей (ADR-098): подчёркивание их цветом и значок на полях.
        let club = model.clubMarks.filter { NSIntersectionRange($0.range, visible).length > 0 || NSLocationInRange($0.range.location, visible) }
        highlights += club.filter(\.mark.underline)
            .map { PageHighlight(range: $0.range, color: ClubPalette.color($0.mark.color, in: theme, alpha: 0.9), style: .underline) }
        let marks = club.map {
            MarginMark(id: $0.mark.threadID, range: $0.range, label: $0.mark.label, color: ClubPalette.color($0.mark.color, in: theme),
                       replies: $0.mark.replies, underline: $0.mark.underline)
        }
        // «Читать вместе» (ADR-100): общие выделения, указка, строка ведущего.
        highlights += model.togetherHighlights(in: chapter.typeset, range: visible, theme: theme)
        // Реалии (ADR-120) — точками под словом, тихим цветом текста.
        _ = model.realia.revision
        let realia = model.realia.highlights(in: chapter.typeset, range: visible,
                                             color: theme.foreground.copy(alpha: 0.55) ?? theme.foreground)
        highlights += realia
        let quotes = model.chapterHighlights.map(\.range).filter { NSIntersectionRange($0, visible).length > 0 }
        return MacPageView.Content(
            chapter: chapter.typeset, pages: model.currentPages, images: chapter.images, theme: theme,
            insets: layout.insets, gutter: layout.gutter, columns: model.columns, highlights: highlights, quotes: quotes,
            realia: realia.map(\.range),
            focusLine: model.settings.readingRuler ? model.currentRulerLine : nil,
            inks: model.inks(inSpine: chapter.typeset.spineIndex),
            hints: { _ = model.wordWise.revision; return model.wordHints(in: chapter.typeset, range: visible) }(),
            marks: marks,
            pastMarks: model.pastMarks,
            changeBars: model.versionChanges.bars,
            lineTint: model.settings.lineGradient,
            citations: model.references.ranges(in: chapter.typeset, visible: visible)
        )
    }

    private func turn(_ forward: Bool) {
        Task {
            if forward { await model.goToNextPage() } else { await model.goToPreviousPage() }
            model.pageDrawn()
        }
    }

    private func handle(_ click: MacPageView.Click, in view: NSView) {
        model.noteActivity()
        // Автолистание: клик по странице — пауза; на паузе клик по середине — дальше.
        if autoPage.state == .running {
            autoPage.pause()
            return
        }
        if autoPage.state == .paused, case .none = click {
            autoPage.resume()
            return
        }
        switch click {
        case .turn(let forward): turn(forward)
        case .link(let link):
            switch link.target {
            case .internalAnchor(let target): Task { await model.follow(link: target) }
            case .external(let url): NSWorkspace.shared.open(url)
            }
        case .footnote(let mark, let rect):
            Task {
                let text = await model.footnote(mark.id).map { TextNormalizer.normalize($0.plainText).trimmingCharacters(in: .whitespacesAndNewlines) }
                showFootnote(text ?? String(localized: "Текст сноски в книге не найден."), label: mark.label, rect: rect, in: view)
            }
        case .club(let threadID, let rect):
            showClubThread(threadID, rect: rect, in: view)
        case .pastMarks(let marks, let rect):
            showPastMarks(model.pastReadingMarks(marks), rect: rect, in: view)
        case .versionChange(let id, let rect):
            showVersionChange(id, rect: rect, in: view)
        case .citation(let range, let rect):
            showReferences(range, rect: rect, in: view)
        case .quote(let range, let rect):
            guard let highlight = model.chapterHighlights.first(where: { $0.range == range })?.highlight else { return }
            guard let page = view as? MacPageView else { return }
            showQuoteBar(highlight, rect: rect, in: page)
        case .text(let index):
            if listen.isActive {
                listen.seek(toTypesetIndex: index)
            } else if model.together.isPointing {
                model.point(atTypesetIndex: index)
            }
        case .translation(let source):
            let spine = model.position.spineIndex
            Task { await model.interlinear.toggleHidden(source, spine: spine) }
        case .hint(let hint, let rect):
            guard let page = view as? MacPageView, let card = model.wordHintCard(for: hint) else { return }
            showWordCard(card, rect: rect, in: page)
        case .realia(let range, _):
            guard let chapter = model.chapter,
                  let match = model.realia.mark(atTypesetIndex: range.location, in: chapter.typeset) else { return }
            model.realia.open(match)
        case .none: break
        }
    }

    /// Карточка слова под подсказкой (ADR-065): перевод, предложение, «в словарик» и «знаю».
    private func showWordCard(_ card: ReaderViewModel.WordHintCard, rect: CGRect, in view: MacPageView) {
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = NSHostingController(rootView: WordHintCardView(
            card: card,
            onAdd: { model.addWord(from: card.hint) },
            onKnow: { model.wordWise.markKnown(card.hint) },
            onDictionary: {
                popover.close()
                view.showDefinition(
                    for: NSAttributedString(string: card.hint.surface, attributes: [.font: NSFont.systemFont(ofSize: 15)]),
                    at: CGPoint(x: rect.minX, y: rect.minY)
                )
            },
            onClose: { popover.close() }
        ).frame(width: 340))
        popover.show(relativeTo: rect.insetBy(dx: -2, dy: -2), of: view, preferredEdge: .maxY)
    }

    // MARK: - Выделение и цитаты

    /// Панель над выделением, как в Книгах: цвета, заметка, копирование, словарь.
    private func showSelectionBar(range: NSRange, rect: CGRect, in view: MacPageView) {
        guard let text = model.selectedText(range) else { return }
        let popover = NSPopover()
        popover.behavior = .transient
        if model.isTranslation(range) {
            popover.contentViewController = NSHostingController(rootView: MacQuoteBar(
                selectedColor: nil, onColor: { _ in },
                actions: translationActions(range: range, text: text, in: view, close: { popover.close() }),
                showsColors: false
            ))
            popover.show(relativeTo: rect.insetBy(dx: -2, dy: -2), of: view, preferredEdge: .maxY)
            return
        }
        popover.contentViewController = NSHostingController(rootView: MacQuoteBar(
            selectedColor: nil,
            onColor: { color in
                popover.close()
                model.addHighlight(range: range, color: color)
                view.clearSelection()
            },
            actions: selectionActions(range: range, text: text, rect: rect, in: view, close: { popover.close() })
        ))
        popover.show(relativeTo: rect.insetBy(dx: -2, dy: -2), of: view, preferredEdge: .maxY)
    }

    private func showQuoteBar(_ highlight: Highlight, rect: CGRect, in view: MacPageView) {
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = NSHostingController(rootView: MacQuoteBar(
            selectedColor: highlight.color,
            onColor: { color in
                popover.close()
                model.setColor(color, for: highlight.id)
            },
            actions: quoteActions(highlight, rect: rect, in: view, close: { popover.close() })
        ))
        popover.show(relativeTo: rect.insetBy(dx: -2, dy: -2), of: view, preferredEdge: .maxY)
    }

    private func selectionActions(range: NSRange, text: String, rect: CGRect, in view: MacPageView, close: @escaping () -> Void) -> [MacQuoteBar.Action] {
        [
            .init(title: String(localized: "Заметка"), symbol: "square.and.pencil") {
                close()
                if let highlight = model.addHighlight(range: range, color: model.lastHighlightColor) { editNote(highlight) }
                view.clearSelection()
            },
            .init(title: String(localized: "Копировать"), symbol: "doc.on.doc") {
                close()
                copy(text)
            },
            citeAction(text, range: range) {
                close()
                view.clearSelection()
            },
            .init(title: String(localized: "Карточкой"), symbol: "photo.on.rectangle") {
                close()
                view.clearSelection()
                cardText = text
            },
        ] + lookupActions(text, range: range, rect: rect, in: view, close: close)
            + MacGlossActions.actions(model: model, range: range, rect: rect, in: view, close: close)
            + MacRealiaActions.actions(model: model, range: range, in: view, close: close)
    }

    /// Выделение во вставленном переводе (ADR-050): только скопировать или скрыть перевод.
    private func translationActions(range: NSRange, text: String, in view: MacPageView, close: @escaping () -> Void) -> [MacQuoteBar.Action] {
        [
            .init(title: String(localized: "Копировать"), symbol: "doc.on.doc") {
                close()
                copy(text)
            },
            .init(title: String(localized: "Скрыть перевод"), symbol: "eye.slash") {
                close()
                view.clearSelection()
                Task { await model.toggleTranslation(atTypesetIndex: range.location) }
            },
        ]
    }

    private func quoteActions(_ highlight: Highlight, rect: CGRect, in view: MacPageView, close: @escaping () -> Void) -> [MacQuoteBar.Action] {
        [
            .init(title: highlight.note == nil ? String(localized: "Заметка") : String(localized: "Изменить заметку"), symbol: "square.and.pencil") {
                close()
                editNote(highlight)
            },
            .init(title: String(localized: "Теги"), symbol: "tag") {
                close()
                editTags(highlight)
            },
            .init(title: String(localized: "Копировать"), symbol: "doc.on.doc") {
                close()
                copy(highlight.text)
            },
            citeAction(highlight.text, range: model.chapterRange(of: highlight), onPick: close),
            .init(title: String(localized: "Карточкой"), symbol: "photo.on.rectangle") {
                close()
                cardText = highlight.text
            },
        ] + lookupActions(highlight.text, range: model.chapterHighlights.first { $0.highlight.id == highlight.id }?.range,
                          rect: rect, in: view, close: close) + [
            .init(title: String(localized: "Удалить"), symbol: "trash", destructive: true) {
                close()
                model.deleteHighlight(highlight.id)
            },
        ]
    }

    /// Словарь — для слова или короткого оборота, поиск — для фразы до шести слов.
    /// Слово, которое посмотрели в словаре или переводе, ложится в словарик.
    private func lookupActions(_ text: String, range: NSRange?, rect: CGRect, in view: MacPageView, close: @escaping () -> Void) -> [MacQuoteBar.Action] {
        let words = text.split(whereSeparator: \.isWhitespace).count
        let isTerm = words <= ReaderViewModel.vocabularyMaxWords
        var actions: [MacQuoteBar.Action] = []
        if words <= 4 {
            actions.append(.init(title: String(localized: "Словарь"), symbol: "character.book.closed") {
                close()
                if isTerm, let range { model.addWord(range: range) }
                // Свои словари (ADR-086), если включены; иначе — системный поповер.
                if DictionaryCenter.shared.hasEnabled {
                    showOfflineDictionary(for: text, range: isTerm ? range : nil, rect: rect, in: view)
                } else {
                    view.showDefinition(for: NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: 15)]),
                                        at: CGPoint(x: rect.minX, y: rect.minY))
                }
            })
        }
        if SystemTranslation.isAvailable {
            actions.append(.init(title: String(localized: "Перевести"), symbol: "translate") {
                close()
                if isTerm, let range { model.addWord(range: range) }
                translating = text
            })
        }
        if isTerm, let range {
            actions.append(.init(title: String(localized: "В словарик"), symbol: "text.badge.plus") {
                close()
                model.addWord(range: range)
                view.clearSelection()
            })
        }
        if words <= 3 {
            actions.append(.init(title: String(localized: "Кто это?"), symbol: "person.text.rectangle") {
                close()
                showMentions(of: text, rect: rect, in: view)
            })
        }
        if recap.isVisible, words <= 12 {
            actions.append(.init(title: String(localized: "Спросить о…"), symbol: "questionmark.bubble") {
                close()
                view.clearSelection()
                let seed = RecapController.question(about: text)
                question = MacQuestionSeed(text: seed.text, send: seed.send)
            })
        }
        if words <= 6 {
            actions.append(.init(title: String(localized: "Найти в книге"), symbol: "magnifyingglass") {
                close()
                view.clearSelection()
                find(text)
            })
        }
        return actions
    }

    /// Офлайн-словари поповером у выделения. Системный словарь из него — тот же
    /// поповер определения, что и раньше; «В словарик» — с текстом статьи.
    private func showOfflineDictionary(for term: String, range: NSRange?, rect: CGRect, in view: MacPageView) {
        let popover = NSPopover()
        popover.behavior = .transient
        var onAddWord: (@MainActor (String, DictionaryArticle) -> Void)?
        if let range {
            onAddWord = { summary, _ in
                guard let word = model.addWord(range: range) else { return }
                model.setTranslation(summary, forWord: word.id)
            }
        }
        let lookup = DictionaryLookupView(
            term: term, language: model.textLanguage, onAddWord: onAddWord,
            onSystemDictionary: { word in
                popover.close()
                view.showDefinition(for: NSAttributedString(string: word, attributes: [.font: NSFont.systemFont(ofSize: 15)]),
                                    at: CGPoint(x: rect.minX, y: rect.minY))
            }
        )
        let host = NSHostingController(rootView: lookup.frame(width: 420, height: 480))
        popover.contentViewController = host
        popover.contentSize = NSSize(width: 420, height: 480)
        popover.show(relativeTo: rect.insetBy(dx: -2, dy: -2), of: view, preferredEdge: .maxY)
    }

    /// «Кто это?»: первое упоминание имени — поповером у выделения.
    private func showMentions(of name: String, rect: CGRect, in view: MacPageView) {
        Task {
            let mentions = await model.mentions(of: name)
            let popover = NSPopover()
            popover.behavior = .transient
            popover.contentViewController = NSHostingController(rootView: MentionCard(
                name: name, first: mentions.first, count: mentions.count, isTruncated: mentions.isTruncated,
                chapterTitle: mentions.first.map { model.title(forSpineIndex: $0.spineIndex) },
                onGo: {
                    popover.close()
                    view.clearSelection()
                    if let hit = mentions.first { Task { await model.go(to: hit) } }
                },
                onAll: {
                    popover.close()
                    view.clearSelection()
                    query = mentions.query
                    sidebar = .all
                    sidebarTab = .search
                    model.showAllMentions(mentions)
                }
            ))
            popover.show(relativeTo: rect.insetBy(dx: -2, dy: -2), of: view, preferredEdge: .maxY)
        }
    }

    /// Правый клик: то же, что в панели, но меню — привычнее мышью.
    private func contextMenu(selection: NSRange?, at point: CGPoint, in view: MacPageView) -> NSMenu? {
        let menu = NSMenu()
        let actions: [MacQuoteBar.Action]
        if let selection, let text = model.selectedText(selection), model.isTranslation(selection) {
            actions = translationActions(range: selection, text: text, in: view, close: {})
        } else if let selection, let text = model.selectedText(selection) {
            let rect = view.selectionRect(selection)
            for color in HighlightColor.allCases {
                menu.addItem(ClosureMenuItem(title: String(localized: "Цитата: \(color.title.lowercased())"), image: color.menuImage) {
                    model.addHighlight(range: selection, color: color)
                    view.clearSelection()
                })
            }
            menu.addItem(.separator())
            if addTogetherItems(to: menu, selection: selection, in: view) { menu.addItem(.separator()) }
            actions = selectionActions(range: selection, text: text, rect: rect, in: view, close: {})
            // Разметка глав вручную (ADR-085): строка выделения — начало главы.
            if let isStart = model.chapterStart(at: selection) {
                let title = isStart ? String(localized: "Убрать начало главы") : String(localized: "Начать здесь главу")
                menu.addItem(ClosureMenuItem(title: title, image: NSImage(systemSymbolName: "list.bullet.indent", accessibilityDescription: nil)) {
                    view.clearSelection()
                    Task { try? await model.setChapterHeading(at: selection, isHeading: !isStart) }
                })
                menu.addItem(.separator())
            }
        } else if let index = view.stringIndex(at: point), let shared = model.togetherHighlight(atTypesetIndex: index) {
            // Общее выделение сессии (ADR-100): сохранить себе или убрать у всех.
            _ = addTogetherItems(to: menu, selection: shared.range, in: view)
            return menu
        } else if let index = view.stringIndex(at: point), let quote = model.highlight(atTypesetIndex: index) {
            let rect = view.selectionRect(quote.range)
            for color in HighlightColor.allCases {
                let item = ClosureMenuItem(title: color.title, image: color.menuImage) { model.setColor(color, for: quote.highlight.id) }
                item.state = color == quote.highlight.color ? .on : .off
                menu.addItem(item)
            }
            menu.addItem(.separator())
            actions = quoteActions(quote.highlight, rect: rect, in: view, close: {})
        } else {
            menu.addItem(ClosureMenuItem(title: model.isCurrentPageBookmarked ? String(localized: "Убрать закладку") : String(localized: "Закладка"), image: nil) {
                model.toggleBookmark()
            })
            return menu
        }
        for action in actions {
            if action.destructive { menu.addItem(.separator()) }
            menu.addItem(ClosureMenuItem(title: action.title, image: NSImage(systemSymbolName: action.symbol, accessibilityDescription: nil), action: action.run))
        }
        return menu
    }

    /// «Читать вместе» (ADR-100) в контекстном меню: показать всем, «я здесь»,
    /// сохранить себе чужое общее выделение, убрать своё. Было что добавить — true.
    private func addTogetherItems(to menu: NSMenu, selection: NSRange, in view: MacPageView) -> Bool {
        guard model.together.isActive else { return false }
        let marks = model.togetherHighlights(overlapping: selection)
        let others = marks.filter { !$0.isMine }
        if !others.isEmpty {
            menu.addItem(ClosureMenuItem(title: String(localized: "Сохранить себе"), image: NSImage(systemSymbolName: "square.and.arrow.down", accessibilityDescription: nil)) {
                for mark in others { model.saveTogetherHighlight(mark) }
                view.clearSelection()
            })
        }
        let mine = marks.filter(\.isMine)
        if !mine.isEmpty {
            menu.addItem(ClosureMenuItem(title: String(localized: "Убрать у всех"), image: NSImage(systemSymbolName: "eye.slash", accessibilityDescription: nil)) {
                for mark in mine { model.together.actions?.unshare(mark.id) }
                view.clearSelection()
            })
        }
        if marks.isEmpty {
            menu.addItem(ClosureMenuItem(title: String(localized: "Показать всем"), image: NSImage(systemSymbolName: "shareplay", accessibilityDescription: nil)) {
                model.shareSelection(selection)
                view.clearSelection()
            })
        }
        menu.addItem(ClosureMenuItem(title: String(localized: "Я здесь"), image: NSImage(systemSymbolName: "hand.point.up.left", accessibilityDescription: nil)) {
            model.pointSelection(selection)
            view.clearSelection()
        })
        return true
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private func find(_ text: String) {
        query = text
        sidebar = .all
        sidebarTab = .search
        model.runSearch(text)
    }

    private func editTags(_ highlight: Highlight) {
        tagTarget = model.annotations.highlights.first { $0.id == highlight.id } ?? highlight
    }

    private func editNote(_ highlight: Highlight) {
        noteText = model.annotations.highlights.first { $0.id == highlight.id }?.note ?? ""
        noteTarget = highlight
    }

    private func noteEditor(_ highlight: Highlight) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Заметка к цитате").font(.headline)
            Text(highlight.text).font(.callout).foregroundStyle(.secondary).lineLimit(4)
            TextEditor(text: $noteText)
                .font(.body)
                .frame(minHeight: 120)
                .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(.quaternary))
            HStack {
                Spacer()
                Button("Отмена", role: .cancel) { noteTarget = nil }
                    .keyboardShortcut(.cancelAction)
                Button("Сохранить") {
                    model.setNote(noteText, for: highlight.id)
                    noteTarget = nil
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 420)
    }

    /// Сноска — поповером у маркера, как на iPhone.
    /// Ветка друзей поповером у значка: пометка, ответы, свой ответ и реакции (ADR-098).
    private func showClubThread(_ threadID: UUID, rect: CGRect, in view: NSView) {
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = NSHostingController(rootView: ClubThreadView(club: model.club, threadID: threadID))
        popover.show(relativeTo: rect.insetBy(dx: -2, dy: -2), of: view, preferredEdge: .maxX)
    }

    /// Что было на этом месте в прежней версии (ADR-111).
    private func showVersionChange(_ id: Int, rect: CGRect, in view: NSView) {
        let popover = NSPopover()
        popover.behavior = .transient
        let change = id >= 0 ? model.versionChange(id: id) : nil
        popover.contentViewController = NSHostingController(rootView:
            VersionChangePopover(change: change, onNext: { [model] in
                popover.performClose(nil)
                model.versionChanges.isNavigating = true
                Task { await model.goToAdjacentChange(forward: true) }
            })
            .frame(width: 360)
            .frame(maxHeight: 360)
        )
        popover.show(relativeTo: rect.insetBy(dx: -2, dy: -2), of: view, preferredEdge: .maxX)
    }

    /// Что было здесь в прошлый раз (ADR-099).
    private func showPastMarks(_ marks: [PastReadingMark], rect: CGRect, in view: NSView) {
        guard !marks.isEmpty else { return }
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = NSHostingController(rootView:
            PastReadingMarksView(title: model.pastReadingTitle, marks: marks)
                .frame(width: 320)
                .frame(maxHeight: 320)
        )
        popover.show(relativeTo: rect.insetBy(dx: -2, dy: -2), of: view, preferredEdge: .maxX)
    }

    // MARK: - Научный режим (ADR-118)

    /// «С источником»: щелчок — формат из настроек, меню — любой другой.
    private func citeAction(_ text: String, range: NSRange?, onPick: @escaping () -> Void) -> MacQuoteBar.Action {
        let choices = CitationStyles.ordered.map { style in
            MacQuoteBar.Choice(title: style.title) {
                onPick()
                Task { copy(await model.citationText(text, range: range, style: style)) }
            }
        }
        return .init(title: String(localized: "С источником"), symbol: "quote.opening", choices: choices) {
            onPick()
            Task { copy(await model.citationText(text, range: range)) }
        }
    }

    /// Записи списка литературы у ссылки; «Открыть» — «Книга по ссылке».
    private func showReferences(_ range: NSRange, rect: CGRect, in view: NSView) {
        guard let typeset = model.chapter?.typeset else { return }
        let entries = model.references.entries(for: range, in: typeset)
        guard !entries.isEmpty else { return }
        let locator = model.references.hit(atTypesetIndex: range.location, in: typeset)?.marker.locator
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = NSHostingController(rootView: ReferencePopoverView(entries: entries, locator: locator) { target in
            popover.close()
            referenceImport = ReferenceImport(text: target)
        })
        popover.show(relativeTo: rect.insetBy(dx: -2, dy: -2), of: view, preferredEdge: .maxY)
    }

    private func showFootnote(_ text: String, label: String, rect: CGRect, in view: NSView) {
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = NSHostingController(rootView:
            VStack(alignment: .leading, spacing: 8) {
                if !label.isEmpty { Text("Сноска \(label)").font(.caption).foregroundStyle(.secondary) }
                ScrollView { Text(text).font(.body).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                    .frame(maxHeight: 260)
            }
            .padding(14)
            .frame(width: 360)
        )
        popover.show(relativeTo: rect.insetBy(dx: -2, dy: -2), of: view, preferredEdge: .maxY)
    }

    // MARK: - Боковая панель

    private var sidebarContent: some View {
        VStack(spacing: 0) {
            if sidebarTab == .bookmarks, !model.annotations.highlights.isEmpty {
                HStack {
                    Spacer()
                    Button("Экспорт в Markdown…") { exportMarkdown() }.buttonStyle(.link).font(.caption)
                    if let export, export.isObsidianReady {
                        Button("В Obsidian") { Task { await export.export(await model.notesDocument(), to: .obsidian) } }
                            .buttonStyle(.link).font(.caption)
                    }
                    if let export, export.isNotionReady {
                        Button("В Notion") { Task { await export.export(await model.notesDocument(), to: .notion) } }
                            .buttonStyle(.link).font(.caption)
                    }
                }
                .padding(.horizontal, 10)
            }
            Picker("", selection: $sidebarTab) {
                Image(systemName: "list.bullet").tag(SidebarTab.contents).help("Оглавление")
                Image(systemName: "bookmark").tag(SidebarTab.bookmarks).help("Закладки и цитаты")
                Image(systemName: "magnifyingglass").tag(SidebarTab.search).help("Поиск")
                Image(systemName: "person.2").tag(SidebarTab.names).help("Имена")
                Image(systemName: "character.book.closed").tag(SidebarTab.words).help("Словарик книги")
                Image(systemName: "chart.bar.xaxis").tag(SidebarTab.heatmap).help("Карта чтения")
                if activeReading.isOn {
                    Image(systemName: "list.bullet.indent").tag(SidebarTab.arguments).help("Карта аргументов")
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(8)
            switch sidebarTab {
            case .contents: RouteAwareContents(routes: model.routes, onGo: {}) { contents }
            case .arguments:
                // Карта аргументов глав рядом с оглавлением (ADR-110).
                ArgumentMapPanel(controller: activeReading) { anchor in activeReading.show(anchor) }
            case .heatmap:
                ReaderHeatmapList(model: model) { progression in
                    Task { await model.go(toProgression: progression) }
                }
            case .words:
                VocabularyList(store: model.store, bookID: model.record.id) { entry in
                    Task { await model.go(to: entry.word) }
                }
            case .bookmarks: bookmarks
            case .search: search
            case .names:
                NamesList(
                    load: { await model.names() },
                    chapterTitle: { model.title(forSpineIndex: $0) },
                    onGo: { entry in Task { await model.go(toFirstMentionOf: entry) } },
                    onAll: { entry in
                        query = entry.stem
                        sidebarTab = .search
                        model.runSearch(entry.stem)
                    },
                    onAtlas: { showsAtlas = true }
                )
            }
        }
    }

    private func flatten(_ entries: [TOCEntry]) -> [TOCEntry] { entries.flatMap { [$0] + flatten($0.children) } }

    /// Подзаголовок окна: глава, а по маршруту — «Маршрут: Арья · 3 из 24 · глава» (ADR-108).
    private var windowSubtitle: String {
        guard let headline = model.routes.headline else { return model.chapterTitle }
        return headline + " · " + model.chapterTitle
    }

    private var contents: some View {
        List(flatten(model.toc)) { entry in
            Button { Task { await model.go(to: entry) } } label: {
                Text(entry.title)
                    .padding(.leading, CGFloat(entry.level) * 12)
                    .fontWeight(entry.spineIndex == model.position.spineIndex ? .semibold : .regular)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    private var bookmarks: some View {
        List {
            if model.annotations.bookmarks.isEmpty && model.annotations.highlights.isEmpty && model.annotations.inks.isEmpty {
                Text("Закладок и цитат пока нет. Закладка — ⌘D, цитата — выделите текст мышью.").foregroundStyle(.secondary)
            }
            if !model.annotations.bookmarks.isEmpty {
                Section("Закладки") {
                    ForEach(model.annotations.bookmarks) { bookmark in
                        Button { Task { await model.go(to: bookmark) } } label: {
                            VStack(alignment: .leading) {
                                Text(model.title(forSpineIndex: bookmark.spineIndex)).font(.caption).foregroundStyle(.secondary)
                                Text(bookmark.preview).lineLimit(2)
                                if let note = bookmark.note {
                                    Text(note).font(.caption).foregroundStyle(.secondary).lineLimit(3)
                                }
                                // Заметка надиктована при «Отметить момент» (ADR-117).
                                if let voice = bookmark.voice { MomentVoiceBadge(voice) }
                            }
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            if bookmark.voice?.recordings?.isEmpty == false {
                                Button("Прослушать запись") {
                                    let store = model.store, bookID = model.record.id
                                    Task { await MomentRecordingPlayer.shared.toggle(bookmark, bookID: bookID, store: store) }
                                }
                            }
                            Button("Удалить") { model.deleteBookmark(bookmark.id) }
                        }
                    }
                }
            }
            if !model.annotations.highlights.isEmpty {
                let tagCounts = model.highlightTagCounts
                let filter = tagFilter.flatMap { key in tagCounts.contains { $0.key == key } ? key : nil }
                Section {
                    ForEach(model.annotations.highlights.filter { filter == nil || $0.tagKeys.contains(filter!) }) { highlight in
                        Button { Task { await model.go(to: highlight) } } label: {
                            HStack(alignment: .top, spacing: 8) {
                                RoundedRectangle(cornerRadius: 1.5).fill(highlight.color.swatchColor).frame(width: 3)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(highlight.text).lineLimit(3)
                                    if let note = highlight.note {
                                        Text(note).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                                    }
                                    TagLine(highlight.tags, highlighted: filter.map { [$0] } ?? [])
                                    HighlightVersionLabel(highlight.versionNote)
                                }
                            }
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button(highlight.note == nil ? String(localized: "Заметка") : String(localized: "Изменить заметку")) { editNote(highlight) }
                            Button("Теги…") { editTags(highlight) }
                            Button("Копировать") { copy(highlight.text) }
                            Divider()
                            Button("Удалить", role: .destructive) { model.deleteHighlight(highlight.id) }
                        }
                    }
                } header: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Цитаты")
                        if !tagCounts.isEmpty {
                            TagFilterBar(counts: tagCounts, selection: $tagFilter)
                        }
                    }
                }
            }
            // Рисуют на iPad; здесь — посмотреть и перейти к месту.
            if !model.annotations.inks.isEmpty {
                Section("Рукописные заметки") {
                    ForEach(model.annotations.sortedInks) { ink in
                        Button { Task { await model.go(to: ink) } } label: {
                            HStack(spacing: 8) {
                                InkThumbnail(note: ink)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(model.title(forSpineIndex: ink.spineIndex)).font(.caption).foregroundStyle(.secondary)
                                    Text("«\(ink.text)»").lineLimit(2)
                                }
                            }
                        }
                        .buttonStyle(.plain)
                        .contextMenu { Button("Удалить", role: .destructive) { model.deleteInks([ink.id]) } }
                    }
                }
            }
        }
    }

    private func exportMarkdown() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(model.title).md"
        panel.allowedContentTypes = [.init(filenameExtension: "md") ?? .plainText]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        try? model.exportMarkdown().write(to: url, atomically: true, encoding: .utf8)
    }

    private var search: some View {
        VStack(spacing: 0) {
            TextField("Найти в книге", text: $query)
                .textFieldStyle(.roundedBorder)
                .padding(.horizontal, 8)
                .onSubmit { model.runSearch(query) }
            if model.isSearching { ProgressView(value: model.searchProgress).padding(8) }
            List(model.searchHits) { hit in
                Button { Task { await model.go(to: hit) } } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(model.title(forSpineIndex: hit.spineIndex)).font(.caption).foregroundStyle(.secondary)
                        Text(hit.snippet).lineLimit(3)
                    }
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: - Панель инструментов

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItemGroup {
            Button { Task { await model.goToPreviousPage() } } label: { Image(systemName: "chevron.left") }
                .help("Предыдущая страница")
            Button { Task { await model.goToNextPage() } } label: { Image(systemName: "chevron.right") }
                .help("Следующая страница")
            Button { settingsStore.settings.fontSize = max(12, settingsStore.settings.fontSize - 1) } label: {
                Image(systemName: "textformat.size.smaller")
            }
            .help("Мельче")
            .keyboardShortcut("-", modifiers: .command)
            Button { settingsStore.settings.fontSize = min(40, settingsStore.settings.fontSize + 1) } label: {
                Image(systemName: "textformat.size.larger")
            }
            .help("Крупнее")
            .keyboardShortcut("+", modifiers: .command)
            Menu {
                Picker("Тема", selection: Binding(get: { settingsStore.settings.theme }, set: { settingsStore.settings.theme = $0 })) {
                    ForEach(ReaderTheme.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .pickerStyle(.inline)
            } label: {
                Image(systemName: "circle.lefthalf.filled")
            }
            .help("Тема")
            Button { model.toggleBookmark() } label: {
                Image(systemName: model.isCurrentPageBookmarked ? "bookmark.fill" : "bookmark")
            }
            .help("Закладка")
            .keyboardShortcut("d", modifiers: .command)
            Button {
                if readAloud.isActive {
                    readAloud.stop()
                } else {
                    listen.stop()
                    readAloud.start()
                }
            } label: {
                Image(systemName: readAloud.isActive ? "speaker.slash" : "speaker.wave.2")
            }
            .help(readAloud.isActive ? String(localized: "Остановить чтение вслух") : String(localized: "Читать вслух"))
            if rolePlayEnabled {
                Menu {
                    Button("Читать по ролям") {
                        listen.stop()
                        readAloud.start(byRoles: true)
                    }
                    .disabled(readAloud.isActive && readAloud.byRoles)
                    Button("Голоса персонажей…") { showsRoles = true }
                } label: {
                    Image(systemName: "theatermasks")
                }
                .help("Радиоспектакль")
            }
            if InterlinearController.isSupported {
                Button { showsInterlinear.toggle() } label: {
                    Image(systemName: "text.insert")
                }
                .help("Перевод под абзацами")
                .popover(isPresented: $showsInterlinear, arrowEdge: .bottom) {
                    InterlinearSettingsView(controller: model.interlinear)
                        .frame(width: 400, height: 460)
                }
            }
            if WordWiseController.isSupported {
                Button { showsWordWise.toggle() } label: {
                    Image(systemName: "character.bubble")
                }
                .help("Подсказки и подстрочник")
                .popover(isPresented: $showsWordWise, arrowEdge: .bottom) {
                    WordWiseSettingsView(controller: model.wordWise)
                        .frame(width: 400, height: 520)
                }
            }
            Button { autoPage.toggle() } label: {
                Image(systemName: autoPage.isActive ? "stop.circle" : "book.pages")
            }
            .help(autoPage.isActive ? String(localized: "Выключить автолистание") : String(localized: "Автолистание"))
            .keyboardShortcut("a", modifiers: [.command, .shift])
            if let together {
                Menu {
                    ReadTogetherMenu(center: together, model: model)
                } label: {
                    Image(systemName: together.isActive(for: model) ? "shareplay" : "person.2")
                }
                .help("Читать вместе")
            }
            Button {
                Task { rapid.isActive ? await rapid.stop() : await rapid.start() }
            } label: {
                Image(systemName: rapid.isActive ? "eye.slash" : "eye")
            }
            .help(rapid.isActive ? String(localized: "Выйти из быстрого чтения") : String(localized: "Быстрое чтение"))
            .keyboardShortcut("r", modifiers: [.command, .shift])
            .disabled(model.chapter == nil)
            if model.record.pairedBookID != nil {
                Button { showsParallel.toggle() } label: { Image(systemName: "rectangle.split.2x1") }
                    .help("Параллельно с переводом")
                    .keyboardShortcut("p", modifiers: [.command, .shift])
            }
            if recap.isVisible {
                Button {
                    recapAutoStart = false
                    recapMode = .brief
                    showsRecap = true
                } label: { Image(systemName: "clock.arrow.circlepath") }
                    .help("Что было раньше")
                Button { question = MacQuestionSeed(text: "", send: false) } label: { Image(systemName: "questionmark.bubble") }
                    .help("Вопрос по книге")
                Button { showsRelations = true } label: { Image(systemName: "point.3.connected.trianglepath.dotted") }
                    .help("Связи и события")
            }
            // Активное чтение нон-фикшна (ADR-110): тумблер книги и лист вопросов и карты.
            if activeReading.isVisible {
                Menu {
                    Toggle("Активное чтение", isOn: Binding(get: { activeReading.isOn }, set: { activeReading.setEnabled($0) }))
                    Button("Вопросы и карта аргументов…") { activeReadingSheet = .questions }
                        .disabled(!activeReading.isOn)
                } label: { Image(systemName: "brain.head.profile") }
                    .help("Активное чтение")
            }
            // Комментарий к классике (ADR-120) — у книг по-русски.
            if model.realia.isAvailable {
                Menu {
                    Toggle("Отмечать реалии в тексте", isOn: Binding(
                        get: { model.realia.settings.enabled == true }, set: { model.realia.setEnabled($0) }))
                    Button("Реалии книги…") { model.realia.sheet = .list }
                    Button("Табель о рангах…") { model.realia.sheet = .ladder }
                    Button("Настройки реалий…") { model.realia.sheet = .settings }
                } label: { Image(systemName: "text.book.closed") }
                    .help("Реалии и чины")
            }
            // Атлас — без модели: словарь имён и геокодер (ADR-101).
            Button { showsAtlas = true } label: { Image(systemName: "map") }
                .help("Атлас книги")
                .disabled(model.chapter == nil)
            // Своя озвучка EPUB 3 (ADR-078): тот же режим «читать и слушать», звук — из книги.
            if listen.isMediaOverlay, !listen.isActive {
                Button {
                    readAloud.stop()
                    Task { await listen.start() }
                } label: { Image(systemName: listen.isStarting ? "hourglass" : "waveform") }
                    .help("Слушать озвучку книги")
                    .disabled(listen.isStarting)
            }
            if model.record.audiobookID != nil {
                Menu {
                    if canListenAlong, !listen.isMediaOverlay {
                        Button("Читать и слушать", systemImage: "waveform") {
                            readAloud.stop()
                            Task { await listen.start() }
                        }
                        .disabled(listen.isActive)
                    }
                    Button("Слушать с этого места", systemImage: "headphones.circle") {
                        listen.stop()
                        Task { if let audio = await AudiobookLink.listen(from: model) { openWindow(value: audio.id) } }
                    }
                    Divider()
                    Button("Текст и аудиокнига…", systemImage: "text.badge.checkmark") { showsAudioSync = true }
                } label: { Image(systemName: "headphones.circle") }
                    .help("Аудиокнига")
            }
            if model.versionChanges.diff != nil {
                Button { showsVersionChanges = true } label: { Image(systemName: "doc.badge.clock") }
                    .help("Что изменилось в новой версии")
            }
            if model.club.isConfigured || model.club.hasLayers {
                Button { showsFriends = true } label: { Image(systemName: "text.bubble") }
                    .help("Пометки друзей")
            }
            // Перечитывание (ADR-099): слой прошлого прочтения, сравнение, новое прочтение.
            if model.hasPastReading || model.canStartRereading {
                Menu {
                    if model.hasPastReading {
                        Toggle("Я при прошлом чтении", isOn: Binding(
                            get: { model.showsPastReading }, set: { model.showsPastReading = $0 }
                        ))
                        Button("Сравнить прочтения…") { showsPassComparison = true }
                    }
                    if model.canStartRereading {
                        Button("Начать перечитывание") { Task { await model.startRereading() } }
                    }
                } label: {
                    Image(systemName: "square.2.layers.3d")
                }
                .help("Прочтения")
            }
            if model.record.finishedAt == nil {
                Button { showsDeadline = true } label: { Image(systemName: "calendar.badge.clock") }
                    .help(model.record.deadline == nil ? String(localized: "Дочитать к сроку") : String(localized: "Срок"))
            }
            Button { showsPaperFinder = true } label: { Image(systemName: "text.viewfinder") }
                .help("Найти по бумажной странице")
            Button { showsRealTime = true } label: { Image(systemName: "envelope.badge.clock") }
                .help("Книга в реальном времени")
                .disabled(model.chapter == nil)
            if model.canMarkChapters {
                Button { showsChapterMarkup = true } label: { Image(systemName: "list.bullet.indent") }
                    .help("Разметить главы")
            }
            if TextLayer.supports(model.record) {
                Button { showsCorrector = true } label: { Image(systemName: "wand.and.stars") }
                    .help(model.record.format == .pdf ? String(localized: "Страницы или вёрстка") : String(localized: "Исправить текст"))
            }
            Button {
                sidebar = .all
                sidebarTab = .search
            } label: { Image(systemName: "magnifyingglass") }
                .help("Поиск по книге")
                .keyboardShortcut("f", modifiers: .command)
        }
    }
}
#endif

#if os(macOS)
extension HighlightColor {
    var swatchColor: Color {
        switch self {
        case .yellow: Color(red: 1.0, green: 0.78, blue: 0.1)
        case .green: Color(red: 0.3, green: 0.75, blue: 0.35)
        case .blue: Color(red: 0.3, green: 0.55, blue: 1.0)
        case .pink: Color(red: 1.0, green: 0.4, blue: 0.6)
        }
    }

    var menuImage: NSImage {
        let color = NSColor(swatchColor)
        return NSImage(size: NSSize(width: 14, height: 14), flipped: false) { rect in
            color.setFill()
            NSBezierPath(ovalIn: rect.insetBy(dx: 1, dy: 1)).fill()
            return true
        }
    }
}

/// Панель цитаты: кружки цветов и действия. Та же для выделения и готовой цитаты.
struct MacQuoteBar: View {
    struct Action {
        let title: String
        let symbol: String
        var destructive = false
        /// Варианты в меню у кнопки (ADR-118: форматы ссылки); пусто — просто кнопка.
        var choices: [Choice] = []
        let run: () -> Void
    }

    struct Choice {
        let title: String
        let run: () -> Void
    }

    let selectedColor: HighlightColor?
    let onColor: (HighlightColor) -> Void
    let actions: [Action]

    /// Без кружков цветов — для выделения в переводе: цитатой он стать не может.
    var showsColors = true

    var body: some View {
        HStack(spacing: 10) {
            if showsColors {
                ForEach(HighlightColor.allCases, id: \.self) { color in
                    Button { onColor(color) } label: {
                        Circle().fill(color.swatchColor).frame(width: 18, height: 18)
                            .overlay(Circle().strokeBorder(Color.primary.opacity(color == selectedColor ? 0.8 : 0), lineWidth: 2).padding(-3))
                    }
                    .buttonStyle(.plain)
                    .help(color.title)
                    .accessibilityLabel(color.title)
                }
                Divider().frame(height: 18)
            }
            ForEach(Array(actions.enumerated()), id: \.offset) { _, action in
                if action.choices.isEmpty {
                    Button(action: action.run) { Image(systemName: action.symbol) }
                        .buttonStyle(.borderless)
                        .foregroundStyle(action.destructive ? Color.red : Color.primary)
                        .help(action.title)
                        .accessibilityLabel(action.title)
                } else {
                    Menu {
                        ForEach(Array(action.choices.enumerated()), id: \.offset) { _, choice in
                            Button(choice.title, action: choice.run)
                        }
                    } label: {
                        Image(systemName: action.symbol)
                    } primaryAction: {
                        action.run()
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help(action.title)
                    .accessibilityLabel(action.title)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }
}

/// Работа из списка литературы, которую открывают в «Книге по ссылке» (ADR-118).
struct ReferenceImport: Identifiable {
    let id = UUID()
    let text: String
}

/// Вопрос, с которым открывается лист «Вопрос по книге».
struct MacQuestionSeed: Identifiable {
    let id = UUID()
    let text: String
    let send: Bool
}

/// Пункт меню с замыканием вместо target/action.
final class ClosureMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(title: String, image: NSImage?, action handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(fire), keyEquivalent: "")
        self.image = image
        target = self
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("init(coder:) не используется") }

    @objc private func fire() { handler() }
}
#endif
