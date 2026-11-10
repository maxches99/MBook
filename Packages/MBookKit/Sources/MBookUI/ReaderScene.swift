#if canImport(UIKit)
import MBookDomain
import MBookLibrary
import MBookReader
import MBookSharedUI
import MBookTypeset
import SwiftUI

/// Полноэкранная читалка: страница на UIKit, панели и листы — SwiftUI.
public struct ReaderScene: View {
    @State private var model: ReaderViewModel
    @State private var readAloud: ReadAloudController
    @State private var autoPage: AutoPageController
    /// Быстрое чтение по слову (ADR-079).
    @State private var rapid: RapidReadingController
    @State private var showsVoices = false
    /// Персонажи и голоса чтения по ролям (ADR-104).
    @State private var showsRoles = false
    @AppStorage(RolePlaySettings.enabledKey) private var rolePlayEnabled = false
    @State private var showsChrome = false
    @State private var showsTOC = false
    @State private var showsTypography = false
    @State private var showsSearch = false
    /// Разметка глав (ADR-085).
    @State private var showsChapterMarkup = false
    @State private var showsCorrector = false
    /// Текст, который просили перевести, — пока открыт лист перевода.
    @State private var translation: String?
    @State private var sliderValue: Double = 0
    @State private var isDraggingSlider = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

    private let settingsStore: ReaderSettingsStore
    /// Как закрыть читалку. Книга в отдельном окне iPad закрывает окно,
    /// а не возвращается на полку.
    private let onClose: (() -> Void)?
    private let onOpenBook: ((BookRecord) -> Void)?
    @State private var nextInSeries: BookRecord?
    /// Мини-карта для «Конца книги».
    @State private var endHeatmap: BookHeatmap?
    @Environment(ExportController.self) private var export: ExportController?
    @Environment(KOSyncController.self) private var kosync: KOSyncController?
    /// «Читать вместе» через SharePlay (ADR-100).
    @Environment(ReadTogetherCenter.self) private var together: ReadTogetherCenter?
    /// Доля книги, которую KOReader уже знает: отправляем, только если сдвинулись.
    @State private var kosyncSent: Double?
    @State private var activity = ReadingActivityController()
    @State private var showsParallel = false
    /// Срок «дочитать к» (ADR-088).
    @State private var showsDeadline = false
    /// «Найти по бумажной странице» (ADR-097).
    @State private var showsPaperFinder = false
    /// Книга в реальном времени (ADR-102).
    @State private var realTime: RealTimeController
    @State private var showsRealTime = false
    @State private var parallel: ParallelReader?
    @State private var showsInterlinear = false
    @State private var showsWordWise = false
    /// Карточка слова, на подсказку которого нажали (ADR-065).
    @State private var wordCard: ReaderViewModel.WordHintCard?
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
    @State private var question: QuestionSeed?
    /// «Читать и слушать»: аудиокнига играет, предложение подсвечивается (ADR-049).
    @State private var listen: ListenAlongController
    @State private var canListenAlong = false
    @State private var showsAudioSync = false
    /// Сравнение прочтений (ADR-099).
    @State private var showsPassComparison = false
    /// Читалка видит читателя: взгляд и расстояние через TrueDepth (ADR-103).
    @State private var gaze = GazeController()

    public init(
        record: BookRecord,
        document: any BookDocument,
        store: LibraryStore,
        settingsStore: ReaderSettingsStore,
        onClose: (() -> Void)? = nil,
        onOpenBook: ((BookRecord) -> Void)? = nil
    ) {
        self.settingsStore = settingsStore
        self.onClose = onClose
        self.onOpenBook = onOpenBook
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
    }

    public var body: some View {
        page
            .sheet(isPresented: $showsChapterMarkup) {
                ChapterMarkupView(store: model.store, bookID: model.record.id, title: model.title) {
                    // Место — до переноса: книга откроется заново уже в новых главах.
                    await model.saveNow()
                }
            }
            // «Исправить текст» и вид PDF (ADR-109): место — до переноса, книга откроется заново.
            .sheet(isPresented: $showsCorrector) {
                TextCorrectorView(store: model.store, bookID: model.record.id, title: model.title) {
                    await model.saveNow()
                }
            }
            .sheet(isPresented: $showsAudioSync) {
                if let audioID = model.record.audiobookID {
                    AudioSyncSheet(audiobookID: audioID, store: model.store)
                        .presentationDetents([.medium, .large])
                        .preferredColorScheme(model.settings.theme.isDarkContent ? .dark : .light)
                }
            }
            // Карта готова — в меню появляется «Читать и слушать».
            .task(id: model.record.audiobookID.map { AudioSyncCenter.shared.phase(for: $0) }) {
                canListenAlong = await listen.isAvailable()
            }
            .onChange(of: listen.isActive) { activity.update(activityState, force: true) }
            .modifier(VersionChangesSheetHost(model: model, isPresented: $showsVersionChanges))
            .modifier(ActiveReadingHost(controller: activeReading, sheet: $activeReadingSheet,
                                        isDark: model.settings.theme.isDarkContent))
            // Комментарий к классике (ADR-120): карточка реалии, листы, предложение включить.
            .modifier(RealiaHost(controller: model.realia, isDark: model.settings.theme.isDarkContent))
            // Читалка видит читателя (ADR-103): камера, пока страница видна; кегль по расстоянию.
            .modifier(GazeReaderModifier(gaze: gaze, model: model, settingsStore: settingsStore, covered: coversPage))
    }

    private var pageHost: some View {
        PageHostView(
            model: model,
            onToggleChrome: { withAnimation(.easeOut(duration: 0.18)) { showsChrome.toggle() } },
            onFind: { showsSearch = true },
            onContents: { showsTOC = true },
            onTranslate: Self.canTranslate ? { translation = $0 } : nil,
            onAsk: recap.isVisible ? { text in
                let seed = RecapController.question(about: text)
                question = QuestionSeed(text: seed.text, send: seed.send)
            } : nil,
            onTextTap: listen.isActive ? { listen.seek(toTypesetIndex: $0) }
                : model.together.isPointing ? { model.point(atTypesetIndex: $0) } : nil,
            onWordHint: { hint in wordCard = model.wordHintCard(for: hint) },
            onClose: close,
            autoPage: autoPage,
            onAutoPage: toggleAutoPage,
            gaze: gaze
        )
        .ignoresSafeArea()
    }

    @ViewBuilder private var pageOverlays: some View {
        // Тёплый оттенок ночью — умножением: белое желтеет, чёрное остаётся чёрным.
        if model.settings.warmth > 0 {
            WarmthOverlay(warmth: model.settings.warmth).ignoresSafeArea()
        }

        // Приглушение — поверх страницы, но под панелями: кнопки остаются видны.
        if model.settings.dimming > 0 {
            Color.black
                .opacity(model.settings.dimming)
                .ignoresSafeArea()
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }

        if let message = model.errorMessage {
            ContentUnavailableView("Не открывается", systemImage: "exclamationmark.triangle", description: Text(message))
        }

        // После перерыва — «Вы не открывали книгу 12 дней» (ADR-089).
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
            .dynamicTypeSize(...DynamicTypeSize.accessibility2)
        }

        // Чтение изменений новой версии (ADR-111): «‹ изменение 3 из 12 ›» над подвалом.
        if model.versionChanges.isNavigating {
            VStack {
                Spacer()
                VersionChangeNavigator(model: model)
                    .padding(.bottom, ReaderLayout.footerHeight + 4)
            }
        }

        // Отметили момент голосом или чтением вслух: диктовка и плашка (ADR-117).
        if MomentCenter.shared.isDictating || MomentCenter.shared.last != nil {
            VStack {
                Spacer()
                MomentStatusOverlay()
                    .padding(.bottom, ReaderLayout.footerHeight + 4)
            }
        }

        // Книга в реальном времени: дальше открытого — «Откроется 5 мая» (ADR-102).
        if let lock = realTime.lock {
            RealTimeLockView(
                lock: lock, today: realTime.today,
                onOpen: { Task { await realTime.openEarly() } },
                onBack: realTime.canGoBack ? { Task { await realTime.backToOpen() } } : nil
            )
        }
    }

    private var pageCore: some View {
        ZStack {
            Color(cgColor: model.settings.theme.background).ignoresSafeArea()

            pageHost

            pageOverlays

            // Шапка и подвал — в полях страницы, которые вёрстка оставила пустыми
            // (ReaderLayout): ни панели, ни плашки не ложатся на текст.
            VStack(spacing: 0) {
                header
                    .frame(height: ReaderLayout.headerHeight)
                Spacer(minLength: 0)
                footer
                    .frame(maxWidth: .infinity)
                    .frame(height: ReaderLayout.footerHeight)
                    // Автолистание: тонкая полоска по краю текста — сколько странице осталось.
                    .overlay(alignment: .top) {
                        if autoPage.isActive, !showsChrome {
                            AutoPageProgress(autoPage: autoPage, color: foreground)
                                .padding(.horizontal, max(model.settings.horizontalMargin - 12, 0))
                        }
                    }
            }
            .padding(.horizontal, 12)
            // Шапка и подвал живут в полях страницы фиксированной высоты: крупный
            // шрифт системы уважаем, но до размера, который ещё помещается в поле.
            // Листы (оглавление, поиск, настройки) растут без ограничений.
            .dynamicTypeSize(...DynamicTypeSize.xxLarge)
            // Листы, панели, конец книги — автолистание ждёт, пока читатель вернётся к странице.
            .onChange(of: coversPage) { _, covered in if covered { autoPage.pause() } }
            // Панели открыли — слушатель не спит (ADR-096).
            .onChange(of: showsChrome) { SleepCenter.shared.noteActivity() }
            .onChange(of: autoPage.holdsScreenOn) { _, hold in UIApplication.shared.isIdleTimerDisabled = hold }
            .onChange(of: rapid.holdsScreenOn) { _, hold in UIApplication.shared.isIdleTimerDisabled = hold }
        }
        // На iPad у статус-бара нет выреза под ним: скрытый статус-бар отдаёт
        // безопасную зону странице, и каждый тап по центру пересобирал бы книгу
        // под новую высоту колонки. Поэтому там он виден всегда.
        .statusBarHidden(!showsChrome && UIDevice.current.userInterfaceIdiom != .pad)
        .preferredColorScheme(model.settings.theme.isDarkContent ? .dark : .light)
        .persistentSystemOverlays(showsChrome ? .automatic : .hidden)
        .fullScreenCover(isPresented: Binding(
            get: { rapid.isActive },
            set: { if !$0 { Task { await rapid.stop() } } }
        )) {
            RapidReadingView(controller: rapid, settings: model.settings) {
                Task { await rapid.stop() }
            }
        }
        .sheet(isPresented: $showsTOC) {
            NavigatorView(model: model, onClose: { showsTOC = false }, onFind: {
                Task {
                    try? await Task.sleep(for: .milliseconds(400))
                    showsSearch = true
                }
            }, onAtlas: {
                showsTOC = false
                Task {
                    try? await Task.sleep(for: .milliseconds(400))
                    showsAtlas = true
                }
            }, onArguments: activeReading.isOn ? {
                showsTOC = false
                Task {
                    try? await Task.sleep(for: .milliseconds(400))
                    activeReadingSheet = .map
                }
            } : nil)
            .preferredColorScheme(model.settings.theme.isDarkContent ? .dark : .light)
        }
        .sheet(isPresented: $showsSearch) {
            SearchView(model: model) { hit in
                showsSearch = false
                withAnimation(.easeOut(duration: 0.18)) { showsChrome = false }
                Task { await model.go(to: hit) }
            }
            .presentationDetents([.medium, .large])
            .preferredColorScheme(model.settings.theme.isDarkContent ? .dark : .light)
        }
    }

    private var page: some View {
        pageCore
        .sheet(isPresented: $showsTypography) {
            TypographyView(settings: Binding(
                get: { settingsStore.settings },
                set: { settingsStore.settings = $0 }
            ))
            .presentationDetents([.medium, .large])
            .preferredColorScheme(model.settings.theme.isDarkContent ? .dark : .light)
        }
        .modifier(TranslationSheet(text: $translation))
        .modifier(InterlinearTranslationHost(controller: model.interlinear))
        .sheet(isPresented: $showsInterlinear) {
            NavigationStack {
                InterlinearSettingsView(controller: model.interlinear)
                    .navigationTitle("Перевод под абзацами")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Готово") { showsInterlinear = false }
                        }
                    }
            }
            .presentationDetents([.medium, .large])
            .preferredColorScheme(model.settings.theme.isDarkContent ? .dark : .light)
        }
        .sheet(isPresented: $showsWordWise) {
            NavigationStack {
                WordWiseSettingsView(controller: model.wordWise)
                    .navigationTitle("Подсказки и подстрочник")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Готово") { showsWordWise = false }
                        }
                    }
            }
            .presentationDetents([.medium, .large])
            .preferredColorScheme(model.settings.theme.isDarkContent ? .dark : .light)
        }
        .sheet(item: $wordCard) { card in
            WordHintCardView(
                card: card,
                onAdd: { model.addWord(from: card.hint) },
                onKnow: { model.wordWise.markKnown(card.hint) },
                onClose: { wordCard = nil }
            )
            .presentationDetents([.height(300), .medium])
            .preferredColorScheme(model.settings.theme.isDarkContent ? .dark : .light)
        }
        .sheet(isPresented: $showsRecap) {
            RecapSheet(controller: recap, autoStart: recapAutoStart, mode: recapMode, onAsk: {
                showsRecap = false
                Task {
                    try? await Task.sleep(for: .milliseconds(400))
                    question = QuestionSeed(text: "", send: false)
                }
            })
            .presentationDetents([.medium, .large])
            .preferredColorScheme(model.settings.theme.isDarkContent ? .dark : .light)
        }
        .sheet(isPresented: $showsRelations) {
            RelationsSheet(controller: relations, model: model, onClose: { showsRelations = false }, onFind: { _ in showsSearch = true })
                .presentationDetents([.large])
                .preferredColorScheme(model.settings.theme.isDarkContent ? .dark : .light)
        }
        .sheet(isPresented: $showsFriends) {
            FriendLayersView(club: model.club, screenEnd: model.screenEndPoint) { note in
                Task { await model.go(toFriendNote: note) }
            }
            .presentationDetents([.medium, .large])
            .preferredColorScheme(model.settings.theme.isDarkContent ? .dark : .light)
        }
        .sheet(isPresented: $showsAtlas) {
            AtlasSheet(controller: atlas, onClose: { showsAtlas = false })
                .presentationDetents([.large])
                .preferredColorScheme(model.settings.theme.isDarkContent ? .dark : .light)
        }
        .sheet(item: $question) { seed in
            BookQuestionsView(controller: recap, question: seed.text, autoSend: seed.send)
                .presentationDetents([.medium, .large])
                .preferredColorScheme(model.settings.theme.isDarkContent ? .dark : .light)
        }
        .inspector(isPresented: $showsParallel) {
            if let parallel {
                ParallelPanel(parallel: parallel)
                    .inspectorColumnWidth(min: 280, ideal: 360, max: 520)
                    .presentationDetents([.medium, .large])
                    .preferredColorScheme(model.settings.theme.isDarkContent ? .dark : .light)
            }
        }
        .onChange(of: showsParallel) { _, shown in
            guard shown, let paired = model.record.pairedBookID else { return }
            if parallel == nil { parallel = ParallelReader(store: model.store, pairedID: paired) }
            followParallel()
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
            .preferredColorScheme(model.settings.theme.isDarkContent ? .dark : .light)
        }
        .sheet(isPresented: $showsDeadline) {
            DeadlineEditor(store: model.store, book: model.record) { deadline in model.deadlineChanged(deadline) }
                .preferredColorScheme(model.settings.theme.isDarkContent ? .dark : .light)
        }
        .sheet(isPresented: $showsRealTime) {
            RealTimeSetupView(controller: realTime, store: model.store)
                .preferredColorScheme(model.settings.theme.isDarkContent ? .dark : .light)
        }
        .sheet(isPresented: Binding(get: { model.reachedEnd }, set: { if !$0 { model.dismissEnd() } })) {
            BookEndView(
                record: model.record, next: nextInSeries,
                onFinish: { rating, review in Task { await model.finish(rating: rating, review: review) } },
                onOpenNext: onOpenBook.map { open in { next in
                    model.dismissEnd()
                    Task {
                        await model.saveNow()
                        open(next)
                    }
                } },
                onClose: { model.dismissEnd() },
                heatmap: endHeatmap,
                onCompare: model.hasPastReading ? {
                    model.dismissEnd()
                    Task {
                        try? await Task.sleep(for: .milliseconds(400))
                        showsPassComparison = true
                    }
                } : nil
            )
            .presentationDetents([.medium, .large])
            .preferredColorScheme(model.settings.theme.isDarkContent ? .dark : .light)
            .task {
                nextInSeries = await model.nextInSeries()
                endHeatmap = await model.heatmap()
            }
        }
        .onChange(of: settingsStore.effective) { _, new in model.settings = gaze.adjusted(new) }
        .onAppear { settingsStore.startClock() }
        .onAppear { together?.attach(model) }
        .modifier(ReadTogetherPrompts(center: together, place: .reader))
        .onChange(of: model.chapter == nil) { _, missing in
            guard !missing else { return }
            // Сессия «Читать вместе» ждала, пока книга откроется: встать к ведущему.
            together?.attach(model)
            // Цитата из Spotlight — перейти к ней.
            if let id = IntentRouter.shared.takeHighlight(),
               let highlight = model.annotations.highlights.first(where: { $0.id == id }) {
                Task { await model.go(to: highlight) }
            }
            // Слово из словарика — к месту, где его смотрели.
            if let id = IntentRouter.shared.takeWord(),
               let word = model.annotations.words.first(where: { $0.id == id }) {
                Task { await model.go(to: word) }
            }
            // Место из поиска по библиотеке — с подсветкой, как у поиска в книге.
            if let jump = IntentRouter.shared.takeTextJump(for: model.record.id) {
                Task { await model.go(to: jump.hit) }
            }
            // «Читай вслух» из Команд — начать сразу, с таймером сна, если просили.
            if let minutes = IntentRouter.shared.takeReadAloud() {
                listen.stop()
                readAloud.start()
                if minutes > 0 { readAloud.setSleepTimer(.minutes(minutes)) }
            }
            activity.start(bookID: model.record.id, title: model.title, author: model.record.authorLine, state: activityState)
            // Модель и язык книги — когда книга открылась: пункты меню зависят от них.
            Task { await recap.refresh() }
            // Давно не читали — карточка; уведомление о книге больше не нужно.
            ReturnReminder.cancel(bookID: model.record.id)
            // Брошенную книгу открыли из «Что почитать» (ADR-121) — напомнить, о чём было, в любом случае.
            let remind = ReadNextRouter.shared.takeReminder(for: model.record.id)
            Task { await recap.prepareReturn(force: remind) }
            Task { await relations.refresh() }
            Task { await realTime.load() }
            // Handoff пришёл, пока книга открывалась.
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
        // Поиск по библиотеке в другом окне iPad, а книга уже открыта здесь.
        .onChange(of: IntentRouter.shared.textJump) { _, jump in
            guard jump != nil, model.chapter != nil,
                  let jump = IntentRouter.shared.takeTextJump(for: model.record.id) else { return }
            Task { await model.go(to: jump.hit) }
        }
        .userActivity(ReadingHandoff.activityType, element: handoffPayload) { payload, activity in
            ReadingHandoff.update(activity, with: payload)
        }
        .onChange(of: model.position.spineIndex) { old, new in
            recap.chapterChanged(from: old, to: new)
            relations.chapterChanged(from: old, to: new)
        }
        .onChange(of: model.position) {
            activity.update(activityState)
            if showsParallel { followParallel() }
        }
        .onChange(of: readAloud.isActive) { _, active in
            activity.update(activityState, force: true)
            model.setReadingAloud(active)
        }
        .sheet(isPresented: $showsPassComparison) {
            NavigationStack {
                ReadingPassComparisonView(store: model.store, bookID: model.record.id, passCount: model.passNumber)
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Готово") { showsPassComparison = false } } }
            }
            .preferredColorScheme(model.settings.theme.isDarkContent ? .dark : .light)
        }
        .sheet(isPresented: $showsVoices) {
            VoicePickerView(language: model.bookLanguage) { readAloud.voiceChanged() }
                .presentationDetents([.medium, .large])
                .preferredColorScheme(model.settings.theme.isDarkContent ? .dark : .light)
        }
        .modifier(RolesSheet(isPresented: $showsRoles, readAloud: readAloud, isDark: model.settings.theme.isDarkContent))
        .onDisappear { settingsStore.stopClock() }
        // Время в фоне — не время чтения.
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .active:
                SleepCenter.shared.noteActivity()
                realTime.refreshDay()
                model.resumeTracking()
                model.resumeIndexing()
                if model.chapter != nil { pullKOReader() }
            case .inactive:
                // Пункт управления, входящий звонок: чтение на паузе, а вёрстка
                // идёт дальше — приложение видно.
                model.pauseTracking()
                autoPage.pause()
                rapid.pause()
            case .background:
                model.pauseTracking()
                autoPage.pause()
                rapid.pause()
                model.suspendIndexing()
                pushKOReader()
            @unknown default: break
            }
        }
        .onChange(of: model.progression) { _, new in
            if !isDraggingSlider { sliderValue = new }
        }
        .task { sliderValue = model.progression }
        .onChange(of: model.position) { _, position in
            readAloud.positionChanged(to: position)
            listen.positionChanged(to: position)
            autoPage.positionChanged()
        }
        .onDisappear { handleDisappear() }
    }

    private func handleDisappear() {
        together?.detach(model)
        readAloud.stop()
        listen.stop()
        autoPage.stop()
        rapid.abandon()
        UIApplication.shared.isIdleTimerDisabled = false
        recap.stop()
        relations.stop()
        atlas.stop()
        model.close()
        var closed = model.record
        closed.progression = model.progression
        ReturnReminder.schedule(for: closed)
        if let export { Task { await export.autoExport(await model.notesDocument()) } }
        activity.end()
        pushKOReader()
        let store = model.store
        Task { await WidgetPublisher.publish(store) }
        Task { await model.saveNow() }
    }

    /// Системный перевод появился в iOS 17.4; на более ранних пункта в меню нет.
    static var canTranslate: Bool {
        if #available(iOS 17.4, *) { true } else { false }
    }

    /// Что-то закрыло страницу: лист, панели, меню, «Конец книги».
    private var coversPage: Bool {
        let sheets: [Bool] = [showsChrome, showsTOC, showsSearch, showsTypography, showsRecap, showsRelations,
                              showsAtlas, showsParallel, showsVoices, showsRoles, showsFriends]
        if sheets.contains(true) { return true }
        let overlays: [Bool] = [translation != nil, question != nil, model.reachedEnd, wordCard != nil, showsWordWise,
                              activeReadingSheet != nil, activeReading.card?.expanded == true]
        return overlays.contains(true)
    }

    /// Автолистание из меню или ⌘⇧A: панели прячем — страница должна быть видна.
    private func toggleAutoPage() {
        if autoPage.isActive {
            autoPage.stop()
            return
        }
        withAnimation(.easeOut(duration: 0.18)) { showsChrome = false }
        autoPage.start()
    }

    /// Быстрое чтение по слову с места на странице: панели прячем, слова — поверх.
    private func startRapidReading() {
        withAnimation(.easeOut(duration: 0.18)) { showsChrome = false }
        Task { await rapid.start() }
    }

    private func close() {
        model.isInking = false
        Task { await model.saveNow() }
        if let onClose { onClose() } else { dismiss() }
    }

    private var foreground: Color { Color(cgColor: model.settings.theme.foreground) }

    // MARK: - Шапка

    /// Рукописные заметки — на iPad, где есть Apple Pencil (ADR-054).
    private var canDraw: Bool { UIDevice.current.userInterfaceIdiom == .pad }

    @ViewBuilder
    private var header: some View {
        ZStack {
            if model.isInking {
                // Пока рисуем, шапка — только «Готово»: панель могла быть скрыта,
                // а касания пальцем, возможно, уходят в рисунок.
                HStack {
                    Text("Рукописные заметки")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(foreground.opacity(0.6))
                        .padding(.leading, model.windowControlsInset)
                    Spacer()
                    Button("Готово") {
                        withAnimation(.easeOut(duration: 0.18)) { model.isInking = false }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
            } else if showsChrome {
                HStack {
                    circleButton(
                        onClose == nil ? "chevron.left" : "xmark",
                        label: onClose == nil ? String(localized: "Библиотека") : String(localized: "Закрыть окно"),
                        action: close
                    )
                    .padding(.leading, model.windowControlsInset)
                    Spacer()
                    if canDraw {
                        circleButton("pencil.tip.crop.circle", label: String(localized: "Рисовать")) {
                            withAnimation(.easeOut(duration: 0.18)) {
                                showsChrome = false
                                model.isInking = true
                            }
                        }
                    }
                    circleButton(
                        model.isCurrentPageBookmarked ? "bookmark.fill" : "bookmark",
                        label: model.isCurrentPageBookmarked ? String(localized: "Убрать закладку") : String(localized: "Добавить закладку")
                    ) {
                        model.toggleBookmark()
                    }
                }
                // Между кнопками — плашка возврата или название книги.
                Group {
                    if let capsule = activeCapsule {
                        capsuleView(capsule)
                    } else {
                        // По маршруту — «Маршрут: Арья · 3 из 24» (ADR-108).
                        Text(model.routes.headline ?? model.title)
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(foreground.opacity(0.8))
                            .lineLimit(1)
                    }
                }
                .padding(.horizontal, (canDraw ? 90 : 48) + model.windowControlsInset)
            } else {
                // На первой странице главы её название и так стоит заголовком.
                Text(model.spreadStart == 0 ? (model.routes.headline ?? "") : model.chapterTitle)
                    .font(.caption)
                    .foregroundStyle(foreground.opacity(0.45))
                    .lineLimit(1)
                    .padding(.horizontal, 36)
                    .accessibilityHidden(true)
                if model.isCurrentPageBookmarked {
                    HStack {
                        Spacer()
                        Image(systemName: "bookmark.fill")
                            .font(.system(size: 18))
                            .foregroundStyle(Color(cgColor: model.settings.theme.link))
                            .accessibilityLabel("На странице закладка")
                    }
                    .frame(maxHeight: .infinity, alignment: .top)
                }
            }
        }
    }

    // MARK: - Подвал

    @ViewBuilder
    private var footer: some View {
        if showsChrome {
            HStack(spacing: 12) {
                Text(isDraggingSlider ? "\(Int(sliderValue * 100)) %" : model.footerLabelShort)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(foreground.opacity(0.6))
                    .frame(minWidth: 52, alignment: .leading)
                Slider(
                    value: $sliderValue,
                    in: 0...1,
                    onEditingChanged: { editing in
                        isDraggingSlider = editing
                        if !editing { Task { await model.go(toProgression: sliderValue) } }
                    }
                )
                .accessibilityLabel("Прогресс по книге")
                .accessibilityValue("\(Int(sliderValue * 100)) процентов")
                readerMenu
            }
        } else if let capsule = activeCapsule {
            capsuleView(capsule)
        } else {
            // Тап по подписи переключает: страница → до конца главы → до конца книги.
            Button { model.cycleFooterMode() } label: {
                Text(model.footerText)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(foreground.opacity(0.45))
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Переключить: номер страницы, время до конца главы или книги, план к сроку, страница бумажной книги")
        }
    }

    /// Одна кнопка меню вместо ряда иконок — как в Apple Books.
    private var readerMenu: some View {
        Menu {
            Button { showsTOC = true } label: {
                Label("Оглавление и заметки", systemImage: "list.bullet")
            }
            Button { showsSearch = true } label: {
                Label("Поиск по книге", systemImage: "magnifyingglass")
            }
            Button { showsPaperFinder = true } label: {
                Label("Найти по бумажной странице", systemImage: "text.viewfinder")
            }
            Button { showsTypography = true } label: {
                Label("Оформление и листание", systemImage: "textformat.size")
            }
            if model.canMarkChapters {
                Button { showsChapterMarkup = true } label: {
                    Label("Разметить главы", systemImage: "list.bullet.indent")
                }
            }
            if TextLayer.supports(model.record) {
                Button { showsCorrector = true } label: {
                    Label(model.record.format == .pdf ? String(localized: "Страницы или вёрстка") : String(localized: "Исправить текст"),
                          systemImage: "wand.and.stars")
                }
            }
            Button {
                withAnimation(.easeOut(duration: 0.18)) { showsChrome = false }
                listen.stop()
                readAloud.start()
            } label: {
                Label("Читать вслух", systemImage: "headphones")
            }
            .disabled(readAloud.isActive)
            if rolePlayEnabled {
                Button {
                    withAnimation(.easeOut(duration: 0.18)) { showsChrome = false }
                    listen.stop()
                    readAloud.start(byRoles: true)
                } label: {
                    Label("Читать по ролям", systemImage: "theatermasks")
                }
                .disabled(readAloud.isActive && readAloud.byRoles)
                Button { showsRoles = true } label: {
                    Label("Голоса персонажей", systemImage: "person.2.wave.2")
                }
            }
            Button { showsVoices = true } label: {
                Label("Голос для чтения вслух", systemImage: "person.wave.2")
            }
            autoPageMenu
            if model.club.isConfigured || model.club.hasLayers {
                Button { showsFriends = true } label: {
                    Label("Пометки друзей", systemImage: "text.bubble")
                }
            }
            if model.versionChanges.diff != nil {
                Button { showsVersionChanges = true } label: {
                    Label("Что изменилось", systemImage: "doc.badge.clock")
                }
            }
            // Перечитывание (ADR-099): слой прошлого прочтения и сравнение.
            if model.hasPastReading {
                Toggle(isOn: Binding(get: { model.showsPastReading }, set: { model.showsPastReading = $0 })) {
                    Label("Я при прошлом чтении", systemImage: "square.2.layers.3d")
                }
                Button { showsPassComparison = true } label: {
                    Label("Сравнить прочтения", systemImage: "rectangle.split.2x1")
                }
            }
            if model.canStartRereading {
                Button { Task { await model.startRereading() } } label: {
                    Label("Начать перечитывание", systemImage: "arrow.counterclockwise")
                }
            }
            if let together {
                Menu {
                    ReadTogetherMenu(center: together, model: model)
                } label: {
                    Label("Читать вместе", systemImage: "shareplay")
                }
            }
            if model.record.finishedAt == nil {
                Button { showsDeadline = true } label: {
                    Label(model.record.deadline == nil ? String(localized: "Дочитать к сроку…") : String(localized: "Срок…"),
                          systemImage: "calendar.badge.clock")
                }
            }
            Button { showsRealTime = true } label: {
                Label(realTime.isOn ? String(localized: "Книга в реальном времени") : String(localized: "Книга в реальном времени…"),
                      systemImage: "envelope.badge.clock")
            }
            .disabled(model.chapter == nil)
            Button(action: startRapidReading) {
                Label("Быстрое чтение", systemImage: "eye")
            }
            .disabled(model.chapter == nil)
            if recap.isVisible {
                Button {
                    recapAutoStart = false
                    recapMode = .brief
                    showsRecap = true
                } label: {
                    Label("Что было раньше", systemImage: "clock.arrow.circlepath")
                }
                Button { question = QuestionSeed(text: "", send: false) } label: {
                    Label("Вопрос по книге", systemImage: "questionmark.bubble")
                }
                Button { showsRelations = true } label: {
                    Label("Связи и события", systemImage: "point.3.connected.trianglepath.dotted")
                }
            }
            // Активное чтение нон-фикшна (ADR-110): тумблер книги и лист вопросов и карты.
            if activeReading.isVisible {
                Toggle(isOn: Binding(get: { activeReading.isOn }, set: { activeReading.setEnabled($0) })) {
                    Label("Активное чтение", systemImage: "brain.head.profile")
                }
                if activeReading.isOn {
                    Button { activeReadingSheet = .questions } label: {
                        Label("Вопросы и карта аргументов", systemImage: "checklist")
                    }
                }
            }
            // Комментарий к классике (ADR-120) — у книг по-русски.
            if model.realia.isAvailable {
                Button { model.realia.sheet = .settings } label: {
                    Label("Реалии и чины", systemImage: "text.book.closed")
                }
            }
            // Атлас — без модели: словарь имён и геокодер (ADR-101).
            Button { showsAtlas = true } label: {
                Label("Атлас книги", systemImage: "map")
            }
            .disabled(model.chapter == nil)
            // Метод Франка: перевод под каждым абзацем — там, где есть системный перевод.
            if InterlinearController.isSupported {
                Button { showsInterlinear = true } label: {
                    Label("Перевод под абзацами", systemImage: "text.insert")
                }
            }
            // Подсказки над трудными словами, как Word Wise в Kindle.
            if WordWiseController.isSupported {
                Button { showsWordWise = true } label: {
                    Label("Подсказки и подстрочник", systemImage: "character.bubble")
                }
            }
            if model.record.pairedBookID != nil {
                Button {
                    withAnimation(.easeOut(duration: 0.18)) { showsChrome = false }
                    showsParallel.toggle()
                } label: {
                    Label(showsParallel ? String(localized: "Скрыть перевод") : String(localized: "Параллельно с переводом"), systemImage: "rectangle.split.2x1")
                }
            }
            // Своя озвучка EPUB 3 (ADR-078): тот же режим «читать и слушать», звук — из книги.
            if listen.isMediaOverlay {
                Button {
                    withAnimation(.easeOut(duration: 0.18)) { showsChrome = false }
                    readAloud.stop()
                    Task { await listen.start() }
                } label: {
                    Label("Слушать озвучку книги", systemImage: "waveform")
                }
                .disabled(listen.isActive || listen.isStarting)
            }
            // Аудиоверсия книги: слушать прямо здесь с подсветкой, если текст с ней
            // сопоставлен, или продолжить её с этой страницы в проигрывателе.
            if model.record.audiobookID != nil {
                if canListenAlong, !listen.isMediaOverlay {
                    Button {
                        withAnimation(.easeOut(duration: 0.18)) { showsChrome = false }
                        readAloud.stop()
                        Task { await listen.start() }
                    } label: {
                        Label("Читать и слушать", systemImage: "waveform")
                    }
                    .disabled(listen.isActive)
                }
                if let onOpenBook {
                    Button {
                        listen.stop()
                        Task { if let audio = await AudiobookLink.listen(from: model) { onOpenBook(audio) } }
                    } label: {
                        Label("Слушать с этого места", systemImage: "headphones.circle")
                    }
                }
                Button { showsAudioSync = true } label: {
                    Label("Текст и аудиокнига", systemImage: "text.badge.checkmark")
                }
            }
        } label: {
            Image(systemName: "line.3.horizontal")
                .font(.system(size: 15, weight: .semibold))
                .frame(width: 34, height: 34)
                .background(.thinMaterial, in: Circle())
        }
        .accessibilityLabel("Меню читалки")
    }

    /// Автолистание в темпе читателя и его настройки.
    private var autoPageMenu: some View {
        Menu {
            Button(action: toggleAutoPage) {
                Label(autoPage.isActive ? String(localized: "Выключить автолистание") : String(localized: "Начать автолистание"),
                      systemImage: autoPage.isActive ? "stop" : "play")
            }
            Toggle("Остановиться в конце главы", isOn: Binding(
                get: { autoPage.stopsAtChapterEnd }, set: { autoPage.stopsAtChapterEnd = $0 }
            ))
            Toggle("Не гасить экран", isOn: Binding(
                get: { autoPage.keepsScreenOn }, set: { autoPage.keepsScreenOn = $0 }
            ))
        } label: {
            Label("Автолистание", systemImage: "book.pages")
        }
    }

    private func circleButton(_ symbol: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .semibold))
                .frame(width: 34, height: 34)
                .background(.thinMaterial, in: Circle())
                .contentShape(.hoverEffect, Circle())
                .hoverEffect(.highlight)
        }
        .accessibilityLabel(label)
    }

    private func followParallel() {
        guard let parallel, let anchor = model.parallelAnchor else { return }
        Task { await parallel.follow(spine: anchor.spine, fraction: anchor.fraction, sourceSizes: anchor.sizes) }
    }

    // MARK: - KOReader и Handoff

    /// Место на сервере KOReader дальше здешнего — плашка «KOReader (Kindle): 63 % · Перейти».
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

    /// Книгу закрыли или свернули: отправить место, если оно сдвинулось.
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

    private var activityState: ReadingActivityAttributes.ContentState {
        .init(
            chapter: model.chapterTitle, progression: model.progression,
            minutesLeftInChapter: model.chapterTimeLeft.map { max(1, Int(($0 / 60).rounded())) },
            isSpeaking: readAloud.isActive || listen.isActive
        )
    }

    // MARK: - Плашки

    private enum OverlayCapsule {
        case speech, listen, autoPage, search, together, back(ReaderViewModel.BackEntry), remote(device: String, progression: Double)
        /// «Вы уснули около 23:40 · Вернуть» (ADR-096).
        case sleep(SleepOffer)
        /// «Начать перечитывание?» (ADR-099).
        case reread
    }

    /// Одновременно — одна плашка: поиск важнее возврата. После закрытия поиска
    /// возврат снова на месте.
    private var activeCapsule: OverlayCapsule? {
        if readAloud.isActive { return .speech }
        if listen.isActive { return .listen }
        if autoPage.isActive { return .autoPage }
        if model.currentHitIndex != nil, !model.searchHits.isEmpty { return .search }
        if let together, together.isActive(for: model) { return .together }
        if let offer = SleepCenter.shared.offer(for: model.record.id) { return .sleep(offer) }
        if let remote = model.remoteProgress {
            return .remote(device: remote.device, progression: remote.locator.progression)
        }
        if model.offersReread { return .reread }
        if let entry = model.backStack.last { return .back(entry) }
        return nil
    }

    @ViewBuilder
    private func capsuleView(_ capsule: OverlayCapsule) -> some View {
        switch capsule {
        case .speech: speechCapsule
        case .listen:
            ListenAlongControls(listen: listen)
                .font(.footnote.weight(.medium))
                .padding(.horizontal, 16)
                .padding(.vertical, 7)
                .background(.regularMaterial, in: Capsule())
                .transition(.opacity)
        case .autoPage: autoPageCapsule
        case .search: searchCapsule
        case .together:
            if let together {
                ReadTogetherCapsule(center: together, model: model)
                    .font(.footnote.weight(.medium))
                    .padding(.horizontal, 16)
                    .padding(.vertical, 7)
                    .background(.regularMaterial, in: Capsule())
                    .transition(.opacity)
            }
        case .back(let entry): backCapsule(entry)
        case .remote(let device, let progression): remoteCapsule(device: device, progression: progression)
        case .sleep(let offer):
            SleepReturnControls(offer: offer) { locator in
                Task { await model.go(to: locator) }
            }
            .font(.footnote.weight(.medium))
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .background(.regularMaterial, in: Capsule())
            .transition(.opacity)
        case .reread: rereadCapsule
        }
    }

    /// Чтение вслух: предложение назад, пауза, вперёд, скорость, стоп.
    private var speechCapsule: some View {
        HStack(spacing: 16) {
            Button { readAloud.skip(forward: false) } label: { Image(systemName: "backward.fill") }
                .accessibilityLabel("Предыдущее предложение")
            Button { readAloud.togglePause() } label: {
                Image(systemName: readAloud.state == .speaking ? "pause.fill" : "play.fill")
                    .frame(width: 18)
            }
            .accessibilityLabel(readAloud.state == .speaking ? String(localized: "Пауза") : String(localized: "Продолжить"))
            Button { readAloud.skip(forward: true) } label: { Image(systemName: "forward.fill") }
                .accessibilityLabel("Следующее предложение")
            Button { readAloud.cycleRate() } label: {
                Text(readAloud.rate.formatted(.number.precision(.fractionLength(0...2))) + "×")
                    .monospacedDigit()
                    .frame(minWidth: 38)
            }
            .accessibilityLabel("Скорость чтения")
            .accessibilityValue(readAloud.rate.formatted() + String(localized: " от обычной"))

            SleepTimerMenu(readAloud: readAloud)

            // Закладка на звучащем предложении и заметка голосом (ADR-117).
            MomentButton()

            Button { if readAloud.byRoles { showsRoles = true } else { showsVoices = true } } label: {
                Image(systemName: readAloud.byRoles ? "theatermasks" : "person.wave.2")
            }
            .accessibilityLabel(readAloud.byRoles ? String(localized: "Голоса персонажей") : String(localized: "Голос"))

            Divider().frame(height: 14)

            Button { readAloud.stop() } label: { Image(systemName: "xmark") }
                .accessibilityLabel("Остановить чтение вслух")
        }
        .font(.footnote.weight(.medium))
        .padding(.horizontal, 16)
        .padding(.vertical, 7)
        .background(.regularMaterial, in: Capsule())
        .transition(.opacity)
    }

    /// Автолистание: медленнее, пауза, быстрее, стоп.
    private var autoPageCapsule: some View {
        HStack(spacing: 16) {
            Button { autoPage.adjustSpeed(faster: false) } label: { Image(systemName: "tortoise") }
                .accessibilityLabel("Медленнее")
            Button { autoPage.togglePause() } label: {
                Image(systemName: autoPage.state == .running ? "pause.fill" : "play.fill")
                    .frame(width: 18)
            }
            .accessibilityLabel(autoPage.state == .running ? String(localized: "Пауза") : String(localized: "Продолжить"))
            Button { autoPage.adjustSpeed(faster: true) } label: { Image(systemName: "hare") }
                .accessibilityLabel("Быстрее")
            Text(autoPage.speed.formatted(.percent.precision(.fractionLength(0))))
                .monospacedDigit()
                .frame(minWidth: 40)
                .accessibilityLabel("Темп автолистания")
                .accessibilityValue(String(localized: "\(Int((autoPage.speed * 100).rounded())) процентов от вашего"))

            Divider().frame(height: 14)

            Button { autoPage.stop() } label: { Image(systemName: "xmark") }
                .accessibilityLabel("Выключить автолистание")
        }
        .font(.footnote.weight(.medium))
        .padding(.horizontal, 16)
        .padding(.vertical, 7)
        .background(.regularMaterial, in: Capsule())
        .transition(.opacity)
    }

    /// «‹ Назад · Глава 3, стр. 12» — как в бумажной книге палец в прежнем месте.
    private func backCapsule(_ entry: ReaderViewModel.BackEntry) -> some View {
        HStack(spacing: 12) {
            Button {
                Task { await model.goBack() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.left")
                    Text("Назад · \(entry.chapterTitle), стр. \(entry.page)")
                        .lineLimit(1)
                }
            }
            .accessibilityLabel("Вернуться: \(entry.chapterTitle), страница \(entry.page)")

            Divider().frame(height: 14)

            Button { model.dismissBack() } label: { Image(systemName: "xmark") }
                .accessibilityLabel("Не возвращаться")
        }
        .font(.footnote.weight(.medium))
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(.regularMaterial, in: Capsule())
        .transition(.opacity)
    }

    /// «На Mac — 54% · Перейти»: место с другого устройства свежее здешнего.
    /// Книга дочитана, а читатель снова в начале: «Начать перечитывание? · Да · ✕».
    private var rereadCapsule: some View {
        HStack(spacing: 12) {
            Button {
                Task { await model.startRereading() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.counterclockwise")
                    Text("Начать перечитывание?").lineLimit(1)
                }
            }
            .accessibilityHint("Новое прочтение: прошлые цитаты и отметки будут видны отдельным слоем")

            Divider().frame(height: 14)

            Button { model.declineRereading() } label: { Image(systemName: "xmark") }
                .accessibilityLabel("Не сейчас")
        }
        .font(.footnote.weight(.medium))
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(.regularMaterial, in: Capsule())
        .transition(.opacity)
    }

    private func remoteCapsule(device: String, progression: Double) -> some View {
        HStack(spacing: 12) {
            Button {
                Task { await model.acceptRemoteProgress() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.triangle.2.circlepath")
                    Text("\(device): \(progression.formatted(.percent.precision(.fractionLength(0)))) · Перейти")
                        .lineLimit(1)
                }
            }
            .accessibilityLabel("Перейти к месту чтения с устройства \(device)")

            Divider().frame(height: 14)

            Button { model.dismissRemoteProgress() } label: { Image(systemName: "xmark") }
                .accessibilityLabel("Остаться здесь")
        }
        .font(.footnote.weight(.medium))
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(.regularMaterial, in: Capsule())
        .transition(.opacity)
    }

    /// Плашка «‹ 3 из 17 ›» после перехода к найденному.
    private var searchCapsule: some View {
        VStack {
            HStack(spacing: 14) {
                Button {
                    Task { await model.goToAdjacentHit(forward: false) }
                } label: {
                    Image(systemName: "chevron.left")
                }
                .disabled((model.currentHitIndex ?? 0) == 0)
                .accessibilityLabel("Предыдущее совпадение")

                Button { showsSearch = true } label: {
                    Text("\((model.currentHitIndex ?? 0) + 1) из \(model.searchHits.count)\(model.searchIsTruncated ? "+" : "")")
                        .monospacedDigit()
                }
                .accessibilityLabel("Результаты поиска")

                Button {
                    Task { await model.goToAdjacentHit(forward: true) }
                } label: {
                    Image(systemName: "chevron.right")
                }
                .disabled((model.currentHitIndex ?? 0) >= model.searchHits.count - 1)
                .accessibilityLabel("Следующее совпадение")

                Divider().frame(height: 14)

                Button { model.clearSearch() } label: { Image(systemName: "xmark") }
                    .accessibilityLabel("Закрыть поиск")
            }
            .font(.footnote.weight(.medium))
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .background(.regularMaterial, in: Capsule())
        }
        .transition(.opacity)
    }
}

struct PageHostView: UIViewControllerRepresentable {
    let model: ReaderViewModel
    let onToggleChrome: () -> Void
    let onFind: () -> Void
    let onContents: () -> Void
    let onTranslate: ((String) -> Void)?
    let onAsk: ((String) -> Void)?
    let onTextTap: ((Int) -> Bool)?
    let onWordHint: ((WordHint) -> Void)?
    let onClose: () -> Void
    let autoPage: AutoPageController
    let onAutoPage: () -> Void
    let gaze: GazeController

    func makeUIViewController(context: Context) -> ReaderPageController {
        let controller = ReaderPageController(model: model)
        controller.attachGaze(gaze)
        controller.autoPage = autoPage
        controller.onAutoPage = onAutoPage
        // Автолистание листает так же, как тап: с анимацией из настроек.
        autoPage.turnPage = { [weak controller] in controller?.turn(forward: true) }
        controller.onToggleChrome = onToggleChrome
        controller.onFind = onFind
        controller.onContents = onContents
        controller.onTranslate = onTranslate
        controller.onAsk = onAsk
        controller.onWordHint = onWordHint
        controller.onClose = onClose
        return controller
    }

    func updateUIViewController(_ controller: ReaderPageController, context: Context) {
        // Читаем наблюдаемые свойства, чтобы SwiftUI перерисовывал хост при их смене.
        _ = model.position
        _ = model.settings
        _ = model.isLoading
        _ = model.highlight
        _ = model.speechRange.map(\.range)
        _ = model.annotations
        // Пришли пометки друзей или открылись новые — значки на полях (ADR-098).
        _ = model.clubMarks
        // Пришли или изменились подсказки над словами — страница перерисуется без перевёрстки.
        _ = model.wordWise.revision
        _ = model.realia.revision
        _ = model.isInking
        // Слой прошлого прочтения включили или выключили, пришли его отметки (ADR-099).
        _ = model.showsPastReading
        _ = model.pastMarks
        // Полосы изменений новой версии (ADR-111).
        _ = model.versionChanges.bars
        // Отметки «Читать вместе» (ADR-100): чужое выделение, указка, строка ведущего.
        _ = model.together.marks
        _ = model.together.isActive
        // Пересборка может сменить главу, оставив тот же номер страницы, — перерисовка нужна и тогда.
        _ = model.chapter?.typeset
        controller.onTextTap = onTextTap
        controller.refresh()
    }
}

struct TypographyView: View {
    @Binding var settings: ReaderSettings
    @Environment(\.dismiss) private var dismiss

    private var pageTurnHint: String {
        var parts: [String] = []
        switch settings.tapZones {
        case .leftBackRightForward: parts.append(String(localized: "Тап по левой трети страницы — назад, по правой — вперёд."))
        case .bothForward: parts.append(String(localized: "Тап по любому краю листает вперёд — удобно держать телефон одной рукой."))
        case .off: parts.append(String(localized: "Тапы не листают страницы."))
        }
        if !settings.swipeToTurn, settings.tapZones == .off {
            parts.append(String(localized: "Свайпы тоже выключены — листать можно только кнопками клавиатуры."))
        }
        parts.append(String(localized: "Тап по центру показывает и прячет панели."))
        if settings.transition == .curl {
            parts.append(String(localized: "Загиб тянется за пальцем с края страницы, как в Apple Books."))
        }
        if UIAccessibility.isReduceMotionEnabled {
            parts.append(String(localized: "Включено «Уменьшение движения»: вместо анимации — растворение."))
        }
        return parts.joined(separator: " ")
    }

    var body: some View {
        NavigationStack {
            Form {
                // Именованное оформление — общее для всех устройств (ADR-074).
                ReaderPresetsSection(settings: $settings)
                // Подбор по замеру темпа (ADR-106).
                CalibrationSettingsSection(settings: $settings)

                Section("Шрифт") {
                    FontFamilyRows(settings: $settings)
                    Stepper("Кегль: \(Int(settings.fontSize))", value: $settings.fontSize, in: 12...34, step: 1)
                    Stepper(
                        String(localized: "Интерлиньяж: \(settings.lineHeightMultiple.formatted(.number.precision(.fractionLength(1))))"),
                        value: $settings.lineHeightMultiple, in: 1.0...2.2, step: 0.1
                    )
                    Stepper("Поля: \(Int(settings.horizontalMargin))", value: $settings.horizontalMargin, in: 8...64, step: 2)
                }

                Section("Набор") {
                    Toggle("Выключка по формату", isOn: $settings.justified)
                    Toggle("Переносы", isOn: $settings.hyphenation)
                    Toggle("Уважать оформление книги", isOn: $settings.respectBookStyles)
                }

                ParagraphSettingsSection(settings: $settings)

                TypographySettingsSection(settings: $settings)

                ChapterOpeningSection(settings: $settings)

                FootnoteSettingsSection(settings: $settings)

                FocusSettingsSection(settings: $settings)

                EasyReadingSection(settings: $settings)

                ThemeScheduleSection(settings: $settings)

                Section {
                    Picker(settings.autoTheme == .off ? String(localized: "Тема") : String(localized: "Днём"), selection: $settings.theme) {
                        ForEach(ReaderTheme.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    // Поверх системной яркости: ночью её минимума бывает мало.
                    HStack(spacing: 12) {
                        Image(systemName: "sun.min").foregroundStyle(.secondary)
                        Slider(value: Binding(
                            get: { 0.7 - settings.dimming },
                            set: { settings.dimming = (0.7 - $0 < 0.02) ? 0 : 0.7 - $0 }
                        ), in: 0...0.7)
                        Image(systemName: "sun.max").foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Яркость страницы")
                    .accessibilityValue("\(Int(((0.7 - settings.dimming) / 0.7 * 100).rounded())) процентов")
                    .accessibilityAdjustableAction { direction in
                        switch direction {
                        case .increment: settings.dimming = max(settings.dimming - 0.07, 0)
                        case .decrement: settings.dimming = min(settings.dimming + 0.07, 0.7)
                        @unknown default: break
                        }
                    }
                } header: {
                    Text("Тема")
                } footer: {
                    Text("Ползунок приглушает страницу сильнее, чем позволяет яркость экрана.")
                }

                Section {
                    Picker("Анимация", selection: $settings.transition) {
                        ForEach(PageTransition.allCases, id: \.self) { transition in
                            Label(transition.title, systemImage: transition.symbol).tag(transition)
                        }
                    }
                    // Скорость системного загиба не настраивается.
                    if settings.transition != .none, settings.transition != .curl {
                        LabeledContent("Скорость") {
                            Slider(value: $settings.transitionDuration, in: 0.12...0.6, step: 0.04) {
                                Text("Скорость")
                            } minimumValueLabel: {
                                Image(systemName: "hare")
                            } maximumValueLabel: {
                                Image(systemName: "tortoise")
                            }
                        }
                    }
                    Picker("Тапы по краям", selection: $settings.tapZones) {
                        ForEach(TapZones.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    Toggle("Листать свайпом", isOn: $settings.swipeToTurn)
                } header: {
                    Text("Листание")
                } footer: {
                    Text(pageTurnHint)
                }
            }
            .navigationTitle("Оформление и листание")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Готово") { dismiss() }
                }
            }
        }
    }
}

/// Лист «Голоса персонажей» (ADR-104) — отдельным модификатором: цепочка `body` и так длинная.
private struct RolesSheet: ViewModifier {
    @Binding var isPresented: Bool
    let readAloud: ReadAloudController
    let isDark: Bool

    func body(content: Content) -> some View {
        content.sheet(isPresented: $isPresented) {
            RolePlaySheet(roles: readAloud.roles, export: readAloud.roleExport) { isPresented = false }
                .presentationDetents([.medium, .large])
                .preferredColorScheme(isDark ? .dark : .light)
        }
    }
}
#endif

#if canImport(UIKit) && canImport(Translation)
import Translation

/// Системный лист перевода: язык определяет сам. Переводит Apple — на устройстве,
/// если скачаны языки и в настройках включён офлайн-режим, иначе на серверах Apple;
/// при первом переводе система сама спрашивает согласие. Сторонних сервисов нет.
struct TranslationSheet: ViewModifier {
    @Binding var text: String?

    func body(content: Content) -> some View {
        if #available(iOS 17.4, *) {
            content.translationPresentation(
                isPresented: Binding(get: { text != nil }, set: { if !$0 { text = nil } }),
                text: text ?? ""
            )
        } else {
            content
        }
    }
}
#endif

#if canImport(UIKit)
/// Вопрос, с которым открывается лист «Вопрос по книге».
struct QuestionSeed: Identifiable {
    let id = UUID()
    let text: String
    let send: Bool
}

/// Лист «Что изменилось» (ADR-111) отдельным модификатором: цепочка листов `ReaderScene`
/// и так на пределе того, что компилятор проверяет за разумное время.
struct VersionChangesSheetHost: ViewModifier {
    let model: ReaderViewModel
    @Binding var isPresented: Bool

    func body(content: Content) -> some View {
        content.sheet(isPresented: $isPresented) {
            VersionChangesReaderSheet(model: model, onClose: { isPresented = false })
                .presentationDetents([.medium, .large])
                .preferredColorScheme(model.settings.theme.isDarkContent ? .dark : .light)
        }
    }
}
#endif
