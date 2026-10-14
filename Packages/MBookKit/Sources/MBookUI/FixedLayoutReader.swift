#if canImport(UIKit)
import MBookAudio
import MBookReader
import MBookDomain
import MBookFormatEPUB
import MBookLibrary
import MBookFormats
import MBookSharedUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import WebKit

/// Книга с фиксированной вёрсткой: страница — готовый HTML-макет, её показывает
/// WebKit целиком, масштабом по экрану; у комикса страница — картинка на весь экран.
/// Шрифт, поля и темы тут не действуют — макет задуман именно таким (ADR-026).
/// У комикса — ещё лента, обрезка полей, развороты и улучшение слабых сканов (ADR-076).
public struct FixedLayoutReaderScene: View {
    let record: BookRecord
    /// `EPUBDocument` с фиксированной вёрсткой или `ComicDocument`.
    let document: any BookDocument
    let store: LibraryStore
    let onClose: (() -> Void)?

    @State private var page = 0
    /// Манга листается справа налево: так сказано в файле или выбрано вручную.
    @State private var rightToLeft: Bool
    @State private var showsChrome = true
    @State private var showsContents = false
    @State private var sliderValue = 0.0
    @State private var isDragging = false
    /// Комикс по кадрам (ADR-071): включённый режим помнится для всех комиксов.
    @AppStorage("comic.guidedView") private var guided = false
    /// Кадр на экране и сколько их на странице; nil — страница целиком.
    @State private var guidedPanel: Int?
    @State private var guidedCount = 0
    /// Настройки просмотра комикса — у книги и серии (ADR-076).
    @State private var settings: ComicViewSettings
    @State private var stripStart: StripLocation
    @State private var stripJump: StripLocation?
    /// Перевод реплик — только у комикса (ADR-091).
    @State private var translation: ComicTranslationController?
    @Environment(\.dismiss) private var dismiss

    public init(record: BookRecord, document: any BookDocument, store: LibraryStore, onClose: (() -> Void)? = nil) {
        self.record = record
        self.document = document
        self.store = store
        self.onClose = onClose
        let start = min(max(record.locator?.spineIndex ?? 0, 0), max(document.spine.count - 1, 0))
        _page = State(initialValue: start)
        _rightToLeft = State(initialValue: record.rightToLeft ?? (document.pageProgression == .rightToLeft))
        _settings = State(initialValue: document is ComicDocument
            ? ComicSettingsStore().settings(book: record.contentHash, series: record.series) : ComicViewSettings())
        _stripStart = State(initialValue: record.locator.map { StripLocation(locator: $0, pageCount: document.spine.count) }
            ?? StripLocation(page: start))
        if let comic = document as? ComicDocument {
            let translation = ComicTranslationController(
                bookKey: record.contentHash, bookLanguage: record.language, pageCount: document.spine.count,
                rightToLeft: record.rightToLeft ?? (document.pageProgression == .rightToLeft),
                load: { index in comic.image(at: index) }
            )
            translation.checkAvailability = ComicTranslationHost.availability
            _translation = State(initialValue: translation)
        }
    }

    private var pageCount: Int { document.spine.count }
    /// Сессия перевода; у EPUB-макета контроллера нет — пустая очередь.
    private var translationBroker: InterlinearBroker { translation?.broker ?? Self.idleBroker }
    @MainActor private static let idleBroker = InterlinearBroker()
    private var comic: ComicDocument? { document as? ComicDocument }
    private var isComic: Bool { comic != nil }
    /// Лента — только у комикса и только если её выбрали.
    private var isStrip: Bool { isComic && settings.strip == true }

    public var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if isStrip, let comic {
                ComicStripView(count: pageCount, sizes: comic.pageSizes, key: record.contentHash,
                               load: { index in comic.image(at: index) }, enhance: settings.enhance,
                               start: stripStart, jump: $stripJump,
                               onLocation: { location in
                                   page = location.page
                                   if !isDragging { sliderValue = Double(location.page) }
                                   saveStrip(location)
                                   translation?.focus(location.page)
                               },
                               onTap: { withAnimation(.easeOut(duration: 0.18)) { showsChrome.toggle() } },
                               translation: translation)
                    .ignoresSafeArea()
            } else {
                FixedLayoutPager(
                    document: document, page: $page, rightToLeft: rightToLeft, guided: isComic && guided,
                    panelKey: record.contentHash, settings: settings, translation: translation,
                    onToggleChrome: { withAnimation(.easeOut(duration: 0.18)) { showsChrome.toggle() } },
                    onToggleGuided: { guided.toggle() },
                    onGuideChange: { panel, count in
                        guidedPanel = panel
                        guidedCount = count
                    }
                )
                .ignoresSafeArea()
            }

            if showsChrome {
                VStack {
                    header
                    if settings.strip == nil, let comic, ComicStrip.looksLikeWebtoon(comic.pageSizes) {
                        WebtoonSuggestion(onAccept: { settings.strip = true }, onDecline: { settings.strip = false })
                    }
                    Spacer()
                    footer
                }
                .transition(.opacity)
            }

            if let translation {
                VStack {
                    ComicTranslationStatus(controller: translation)
                        .padding(.top, showsChrome ? 44 : 0)
                    Spacer()
                }
            }
        }
        .modifier(ComicTranslationHost(broker: translationBroker, controller: translation) { [record, store] inspection in
            await ComicTranslationVocabulary.add(inspection, record: record, store: store)
        })
        .statusBarHidden(!showsChrome)
        .preferredColorScheme(.dark)
        .sheet(isPresented: $showsContents) { contents }
        .onChange(of: page) { _, new in
            if !isDragging { sliderValue = Double(new) }
            // Лента сохраняет место сама — с долей страницы.
            if !isStrip { save(new) }
        }
        .onChange(of: rightToLeft) { _, new in
            let store = store
            let id = record.id
            Task { await store.setRightToLeft(bookID: id, new) }
            translation?.rightToLeft = new
        }
        .onChange(of: settings) { old, new in
            ComicSettingsStore().save(new, book: record.contentHash, series: record.series)
            // Из листания в ленту — с той же страницы.
            if old.strip != new.strip, new.strip == true { stripStart = StripLocation(page: page) }
        }
        .onAppear { sliderValue = Double(page) }
    }

    private var header: some View {
        HStack {
            Button {
                if !isStrip { save(page) }
                if let onClose { onClose() } else { dismiss() }
            } label: {
                Image(systemName: onClose == nil ? "chevron.left" : "xmark")
                    .font(.system(size: 15, weight: .semibold))
                    .frame(width: 34, height: 34)
                    .background(.thinMaterial, in: Circle())
            }
            .accessibilityLabel(onClose == nil ? String(localized: "Библиотека") : String(localized: "Закрыть окно"))
            Spacer()
            // Шапка лежит поверх страницы-макета: подложка, чтобы название читалось
            // на любой странице — светлой или тёмной.
            Text(record.title)
                .font(.footnote.weight(.semibold))
                .lineLimit(1)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(.thinMaterial, in: Capsule())
            Spacer()
            if isComic, !isStrip {
                Button { guided.toggle() } label: {
                    Image(systemName: guided ? "rectangle.split.2x2.fill" : "rectangle.split.2x2")
                        .font(.system(size: 15, weight: .semibold))
                        .frame(width: 34, height: 34)
                        .background(.thinMaterial, in: Circle())
                }
                .accessibilityLabel("По кадрам")
                .accessibilityAddTraits(guided ? .isSelected : [])
            }
            Menu {
                Toggle(isOn: $rightToLeft) { Label("Справа налево", systemImage: "arrow.left") }
                if isComic {
                    if !isStrip {
                        Toggle(isOn: $guided) { Label("По кадрам", systemImage: "rectangle.split.2x2") }
                    }
                    Section("Вид") {
                        ComicSettingsToggles(settings: $settings)
                    }
                    if let translation {
                        Section("Перевод") {
                            ComicTranslationToggle(controller: translation)
                        }
                    }
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 15, weight: .semibold))
                    .frame(width: 34, height: 34)
                    .background(.thinMaterial, in: Circle())
            }
            .accessibilityLabel("Настройки книги")
            Button { showsContents = true } label: {
                Image(systemName: "list.bullet")
                    .font(.system(size: 15, weight: .semibold))
                    .frame(width: 34, height: 34)
                    .background(.thinMaterial, in: Circle())
            }
            .accessibilityLabel("Оглавление")
            .disabled(document.toc.isEmpty && pageCount < 2)
        }
        .padding(.horizontal, 12)
        .padding(.top, 4)
    }

    private var footer: some View {
        HStack(spacing: 12) {
            Text("\(Int(sliderValue.rounded()) + 1) из \(pageCount)")
                .font(.caption.monospacedDigit())
                .frame(minWidth: 70, alignment: .leading)
            if isComic, guided, !isStrip, let guidedPanel {
                Text("кадр \(guidedPanel + 1) из \(guidedCount)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            if pageCount > 1 {
                Slider(value: $sliderValue, in: 0...Double(pageCount - 1), step: 1) { editing in
                    isDragging = editing
                    if !editing { go(to: Int(sliderValue.rounded())) }
                }
                .accessibilityLabel("Страница")
                // Манга: начало книги справа — и ползунок идёт оттуда же. Лента — сверху вниз.
                .environment(\.layoutDirection, rightToLeft && !isStrip ? .rightToLeft : .leftToRight)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.regularMaterial, in: Capsule())
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
    }

    private var contents: some View {
        NavigationStack {
            List {
                if document.toc.isEmpty {
                    ForEach(0..<pageCount, id: \.self) { index in
                        Button("Страница \(index + 1)") { go(to: index) }
                    }
                } else {
                    ForEach(flatten(document.toc)) { entry in
                        Button { go(to: entry.spineIndex) } label: {
                            Text(entry.title)
                                .padding(.leading, CGFloat(entry.level) * 16)
                                .foregroundStyle(entry.spineIndex == page ? Color.accentColor : .primary)
                        }
                    }
                }
            }
            .navigationTitle("Оглавление")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Готово") { showsContents = false } } }
        }
    }

    private func flatten(_ entries: [TOCEntry]) -> [TOCEntry] { entries.flatMap { [$0] + flatten($0.children) } }

    private func go(to index: Int) {
        showsContents = false
        let target = min(max(index, 0), pageCount - 1)
        if isStrip {
            stripJump = StripLocation(page: target)
            sliderValue = Double(target)
        } else {
            page = target
        }
    }

    private func save(_ index: Int) {
        let progression = pageCount > 1 ? Double(index) / Double(pageCount - 1) : 1
        var locator = ReadingLocator(spineIndex: index, characterOffset: 0)
        locator.progression = progression
        let store = store
        let id = record.id
        Task { await store.updateProgress(bookID: id, locator: locator) }
    }

    /// Место в ленте — страница и доля её высоты (ADR-076).
    private func saveStrip(_ location: StripLocation) {
        let locator = location.locator(pageCount: pageCount)
        let store = store
        let id = record.id
        Task { await store.updateProgress(bookID: id, locator: locator) }
    }
}

// MARK: - Листание

/// Страницы книги-макета для листалки: HTML-макеты EPUB в WebKit или картинки комикса.
@MainActor
final class FixedPages {
    let document: any BookDocument
    let count: Int
    /// Книга допускает разворот на широком экране.
    let allowsSpread: Bool
    /// Комикс: картинка на весь экран, без безопасных полей.
    let isComic: Bool
    /// Размеры страниц для разворотов: у комикса широкая картинка — отдельный экран.
    /// У EPUB размер страницы — разбор её XHTML, поэтому заранее не считается.
    let sizes: [CGSize?]
    /// Ключ книги в кэше кадров (хеш файла).
    let panelKey: String
    /// Картинка страницы для поиска кадров — только у комикса.
    let panelData: (@Sendable (Int) -> Data?)?
    /// Обрезка полей и улучшение сканов (ADR-076) — для страниц, которые соберутся дальше.
    var settings = ComicViewSettings()
    /// Экран в пикселях — от него зависит, улучшать ли скан.
    var viewport: CGSize = .zero
    /// Перевод реплик (ADR-091).
    var translation: ComicTranslationController?
    private let schemeHandler: FixedLayoutSchemeHandler?

    init(document: any BookDocument, panelKey: String = "") {
        self.document = document
        self.panelKey = panelKey
        count = document.spine.count
        if case .fixed(_, let spread) = document.layout { allowsSpread = spread } else { allowsSpread = false }
        if let comic = document as? ComicDocument {
            isComic = true
            sizes = comic.pageSizes
            panelData = { comic.image(at: $0) }
            schemeHandler = nil
        } else {
            isComic = false
            sizes = Array(repeating: nil, count: count)
            panelData = nil
            schemeHandler = (document as? EPUBDocument).map { FixedLayoutSchemeHandler(document: $0) }
        }
    }

    func makeView(_ slot: ComicSlot) -> FixedPageContent {
        let index = slot.page
        if let comic = document as? ComicDocument {
            // Страница читается из архива уже в фоновой задаче страницы, не на главном потоке.
            let key = panelKey
            let margins: (@Sendable (Data) async -> CGRect?)? = settings.cropMargins
                ? { @Sendable (data: Data) async -> CGRect? in
                    let margins = await ComicCaches.margins.value(book: key, page: index, load: { data })
                    return margins?.crop
                }
                : nil
            return ComicPageView(load: { comic.image(at: index) }, pageSize: comic.pageSizes[index], slot: slot,
                                 margins: margins, enhance: settings.enhance, viewport: viewport, translation: translation)
        }
        let fallback: CGSize? = if case .fixed(let size, _) = document.layout { size } else { nil }
        let epub = document as? EPUBDocument
        let item = document.spine[index]
        let size = epub?.pageSize(of: item) ?? fallback ?? CGSize(width: 768, height: 1024)
        let pageView = FixedPageView(pageSize: size, schemeHandler: schemeHandler)
        if let href = epub?.href(of: item) { pageView.load(href: href) }
        return pageView
    }
}

/// Страница на экране: макет или картинка, вписанная в свой прямоугольник.
@MainActor
protocol FixedPageContent: UIView {
    var pageSize: CGSize { get }
    func place(in frame: CGRect, scale: CGFloat)
}

/// Страницы листаются как в «Книгах»: горизонтальная прокрутка по одной (или по
/// развороту на широком экране, если книга это допускает). Манга — зеркально.
struct FixedLayoutPager: UIViewControllerRepresentable {
    let document: any BookDocument
    @Binding var page: Int
    let rightToLeft: Bool
    /// Листать по кадрам (только комикс).
    var guided = false
    var panelKey = ""
    /// Обрезка, развороты, улучшение — у комикса (ADR-076).
    var settings = ComicViewSettings()
    var translation: ComicTranslationController?
    let onToggleChrome: () -> Void
    var onToggleGuided: () -> Void = {}
    var onGuideChange: (Int?, Int) -> Void = { _, _ in }

    func makeUIViewController(context: Context) -> FixedLayoutPagerController {
        let pages = FixedPages(document: document, panelKey: panelKey)
        pages.settings = settings
        pages.translation = translation
        let controller = FixedLayoutPagerController(pages: pages, rightToLeft: rightToLeft)
        controller.onPageChange = { page = $0 }
        controller.onToggleChrome = onToggleChrome
        controller.onToggleGuided = onToggleGuided
        controller.onGuideChange = onGuideChange
        controller.show(page: page, animated: false)
        controller.setGuided(guided)
        return controller
    }

    func updateUIViewController(_ controller: FixedLayoutPagerController, context: Context) {
        controller.onPageChange = { page = $0 }
        controller.onGuideChange = onGuideChange
        controller.setRightToLeft(rightToLeft)
        controller.setGuided(guided)
        controller.setSettings(settings)
        if !controller.shows(page) { controller.show(page: page, animated: false) }
    }
}

@MainActor
final class FixedLayoutPagerController: UIViewController, UIPageViewControllerDataSource, UIPageViewControllerDelegate,
    UIGestureRecognizerDelegate {
    let pages: FixedPages
    private(set) var rightToLeft: Bool
    var onPageChange: ((Int) -> Void)?
    var onToggleChrome: (() -> Void)?
    var onToggleGuided: (() -> Void)?
    /// Кадр на экране (nil — страница целиком) и число кадров страницы.
    var onGuideChange: ((Int?, Int) -> Void)?

    /// По кадрам (ADR-071): листание идёт по кадрам страницы с приближением, свайп
    /// и тап у края — следующий кадр, двойной тап — страница целиком. Разворотов нет.
    private(set) var guided = false
    private var step = GuidedStep(page: 0)
    private var panels: [Int: PagePanels] = [:]
    /// Страницы, кадры которых сейчас не нашлись (картинки нет, мало памяти): целиком.
    private var unavailablePanels: Set<Int> = []
    private var isStepping = false
    private let swipeLeft = UISwipeGestureRecognizer()
    private let swipeRight = UISwipeGestureRecognizer()

    private let pager = UIPageViewController(transitionStyle: .scroll, navigationOrientation: .horizontal,
                                             options: [.interPageSpacing: 16])
    /// Раскладка по экранам (развороты, половины разворота) и экраны по ней.
    private var layout = ComicSpreads.Options()
    private var screens: [[ComicSlot]]

    init(pages: FixedPages, rightToLeft: Bool) {
        self.pages = pages
        self.rightToLeft = rightToLeft
        layout = ComicSpreads.Options(coverAlone: pages.settings.coverAlone, shift: pages.settings.shiftPairs,
                                      rightToLeft: rightToLeft)
        screens = ComicSpreads.screens(sizes: pages.sizes, options: layout)
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) не используется") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        pager.dataSource = self
        pager.delegate = self
        addChild(pager)
        pager.view.frame = view.bounds
        pager.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(pager.view)
        pager.didMove(toParent: self)

        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap))
        tap.cancelsTouchesInView = false
        tap.delegate = self
        view.addGestureRecognizer(tap)

        if pages.translation != nil {
            // Долгое нажатие на реплику перевода — оригинал и перевод (ADR-091).
            let press = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress))
            view.addGestureRecognizer(press)
        }

        if pages.panelData != nil {
            // Двумя пальцами — включить или выключить просмотр по кадрам.
            let twoFingers = UITapGestureRecognizer(target: self, action: #selector(handleTwoFingerTap))
            twoFingers.numberOfTouchesRequired = 2
            view.addGestureRecognizer(twoFingers)
            for (swipe, direction) in [(swipeLeft, UISwipeGestureRecognizer.Direction.left), (swipeRight, .right)] {
                swipe.direction = direction
                swipe.addTarget(self, action: #selector(handleSwipe))
                swipe.isEnabled = guided
                view.addGestureRecognizer(swipe)
            }
        }
    }

    /// Одиночный тап ждёт, не двойной ли это (двойной увеличивает комикс).
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRequireFailureOf other: UIGestureRecognizer) -> Bool {
        (other as? UITapGestureRecognizer)?.numberOfTapsRequired == 2
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let scale = view.window?.screen.scale ?? traitCollection.displayScale
        pages.viewport = CGSize(width: view.bounds.width * scale, height: view.bounds.height * scale)
        relayout()
    }

    /// Раскладка по экранам для текущего размера и настроек: разворот — когда книга его
    /// допускает и экран лежит на боку; склеенный разворот пополам — на узком экране в
    /// портрете (ADR-076); по кадрам — страница одна, без разворотов и половин.
    private func wantedLayout() -> ComicSpreads.Options {
        let size = isViewLoaded ? view.bounds.size : .zero
        let settings = pages.settings
        let spread = pages.allowsSpread && !guided && PageSpreads.wantsSpread(in: size)
        let split = pages.isComic && settings.splitSpreads && !guided && !spread && ComicSpreads.wantsSplit(in: size)
        return ComicSpreads.Options(spread: spread, splitWide: split, coverAlone: settings.coverAlone,
                                    shift: settings.shiftPairs, rightToLeft: rightToLeft)
    }

    /// Новая раскладка — тот же экран: та же страница (и половина, если она есть).
    private func relayout(force: Bool = false) {
        let wanted = wantedLayout()
        guard wanted != layout || force else { return }
        let current = currentSlot
        layout = wanted
        screens = ComicSpreads.screens(sizes: pages.sizes, options: wanted)
        guard let current else { return }
        let index = ComicSpreads.screen(containing: current.page, half: current.half, in: screens)
        pager.setViewControllers([makeScreen(index)], direction: .forward, animated: false)
    }

    /// Направление сменили в настройках книги: тот же экран, листание — в другую сторону.
    func setRightToLeft(_ value: Bool) {
        guard value != rightToLeft else { return }
        rightToLeft = value
        relayout(force: true)
    }

    /// Настройки комикса сменились: обрезка и улучшение — заново собрать экран,
    /// пары и половины — новая раскладка.
    func setSettings(_ value: ComicViewSettings) {
        let old = pages.settings
        guard value != old else { return }
        pages.settings = value
        let redraw = value.cropMargins != old.cropMargins || value.enhance != old.enhance
        if wantedLayout() != layout {
            relayout()
        } else if redraw {
            relayout(force: true)
        }
        if guided, redraw { currentScreen?.focus(nil, animated: false) }
    }

    private var currentSlot: ComicSlot? { currentScreen?.slots.first }
    var currentPage: Int? { currentSlot?.page }

    func shows(_ page: Int) -> Bool {
        currentScreen?.pages.contains(page) ?? false
    }

    func show(page: Int, animated: Bool) {
        guard (0..<pages.count).contains(page) else { return }
        let screen = ComicSpreads.screen(containing: page, in: screens)
        let later = page >= (currentPage ?? 0)
        pager.setViewControllers([makeScreen(screen)], direction: direction(forward: later), animated: animated)
        if guided {
            step = GuidedStep(page: page)
            reportGuide()
            loadPanels(around: page)
        }
    }

    /// Вперёд по книге — «следующий» контроллер слева направо и «предыдущий» у манги.
    private func direction(forward: Bool) -> UIPageViewController.NavigationDirection {
        forward != rightToLeft ? .forward : .reverse
    }

    private func makeScreen(_ index: Int) -> FixedScreenController {
        let screen = FixedScreenController(slots: screens[index], source: pages, rightToLeft: rightToLeft)
        screen.guided = guided
        screen.onGuidedDoubleTap = { [weak self] in self?.showWholePage() }
        return screen
    }

    private var currentScreen: FixedScreenController? { pager.viewControllers?.first as? FixedScreenController }

    /// Соседний экран по книге: вперёд или назад.
    private func neighbour(of controller: UIViewController, forward: Bool) -> FixedScreenController? {
        guard let screen = controller as? FixedScreenController, let first = screen.slots.first else { return nil }
        // Экран мог быть собран до смены раскладки — ищем по странице, а не по номеру.
        let index = ComicSpreads.screen(containing: first.page, half: first.half, in: screens) + (forward ? 1 : -1)
        return screens.indices.contains(index) ? makeScreen(index) : nil
    }

    @objc private func handleLongPress(_ gesture: UILongPressGestureRecognizer) {
        guard gesture.state == .began, let screen = currentScreen,
              let hit = screen.translationHit(gesture.location(in: screen.view)) else { return }
        pages.translation?.inspect(at: hit.point, page: hit.page)
    }

    @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
        // Тап по реплике перевода — оригинал ↔ перевод, а не листание и не панели.
        if let screen = currentScreen, let hit = screen.translationHit(gesture.location(in: screen.view)),
           pages.translation?.tap(at: hit.point, page: hit.page) == true {
            return
        }
        let x = gesture.location(in: view).x
        let width = view.bounds.width
        // Увеличенную страницу разглядывают: тап у края не листает.
        let zoomed = currentScreen?.isZoomed ?? false
        // Манга: тап слева — вперёд, справа — назад.
        if guided {
            // По кадрам: левая и правая трети — шаг, середина — панели.
            if x < width / 3 {
                guidedTurn(forward: rightToLeft)
            } else if x > width * 2 / 3 {
                guidedTurn(forward: !rightToLeft)
            } else {
                onToggleChrome?()
            }
        } else if zoomed {
            onToggleChrome?()
        } else if x < width * 0.25 {
            turn(forward: rightToLeft)
        } else if x > width * 0.75 {
            turn(forward: !rightToLeft)
        } else {
            onToggleChrome?()
        }
    }

    private func turn(forward: Bool) {
        if guided { return guidedTurn(forward: forward) }
        guard let current = pager.viewControllers?.first, let next = neighbour(of: current, forward: forward) else { return }
        pager.setViewControllers([next], direction: direction(forward: forward), animated: true) { [weak self] _ in
            if let page = next.pages.first { self?.onPageChange?(page) }
        }
    }

    override var keyCommands: [UIKeyCommand]? {
        [
            UIKeyCommand(input: UIKeyCommand.inputRightArrow, modifierFlags: [], action: #selector(keyRight)),
            UIKeyCommand(input: " ", modifierFlags: [], action: #selector(keyForward)),
            UIKeyCommand(input: UIKeyCommand.inputLeftArrow, modifierFlags: [], action: #selector(keyLeft)),
        ]
    }

    override var canBecomeFirstResponder: Bool { true }
    @objc private func keyForward() { turn(forward: true) }
    @objc private func keyRight() { turn(forward: !rightToLeft) }
    @objc private func keyLeft() { turn(forward: rightToLeft) }

    // MARK: По кадрам

    func setGuided(_ value: Bool) {
        guard value != guided, pages.panelData != nil else { return }
        guided = value
        // Свайп листалки выключается вместе с источником соседних страниц: шаги — свои.
        pager.dataSource = value ? nil : self
        swipeLeft.isEnabled = value
        swipeRight.isEnabled = value
        let current = currentPage ?? 0
        layout = wantedLayout()
        screens = ComicSpreads.screens(sizes: pages.sizes, options: layout)
        show(page: current, animated: false)
        if !value { onGuideChange?(nil, 0) }
    }

    @objc private func handleTwoFingerTap() { onToggleGuided?() }

    @objc private func handleSwipe(_ gesture: UISwipeGestureRecognizer) {
        // Палец влево — к следующему кадру; у манги — наоборот.
        guidedTurn(forward: (gesture.direction == .left) != rightToLeft)
    }

    private func guidedTurn(forward: Bool) {
        guard !isStepping else { return }
        if let current = currentPage, current != step.page { step = GuidedStep(page: current) }
        // Кадры страницы ещё ищутся — дождаться их, а не проскочить страницу.
        if forward, panels[step.page] == nil, !unavailablePanels.contains(step.page) {
            isStepping = true
            let page = step.page
            Task { [weak self] in
                await self?.ensurePanels(page)
                guard let self else { return }
                isStepping = false
                if panels[page] == nil { unavailablePanels.insert(page) }
                guidedTurn(forward: true)
            }
            return
        }
        let rightToLeft = rightToLeft
        let known = panels
        let count: (Int) -> Int? = { known[$0]?.panels(rightToLeft: rightToLeft).count }
        let target = forward
            ? GuidedNavigation.next(from: step, pageCount: pages.count, panelCount: count)
            : GuidedNavigation.previous(from: step, pageCount: pages.count, panelCount: count)
        guard let target else { return }
        go(to: target)
    }

    private func go(to target: GuidedStep) {
        step = target
        let rect = panelRect(target)
        if target.page != currentPage {
            let screen = makeScreen(ComicSpreads.screen(containing: target.page, in: screens))
            let forward = target.page > (currentPage ?? 0)
            isStepping = true
            pager.setViewControllers([screen], direction: direction(forward: forward), animated: true) { [weak self] _ in
                guard let self else { return }
                isStepping = false
                onPageChange?(target.page)
                if let rect {
                    screen.view.layoutIfNeeded()
                    screen.focus(rect, animated: true)
                }
            }
            loadPanels(around: target.page)
        } else {
            currentScreen?.focus(rect, animated: true)
        }
        reportGuide()
    }

    private func showWholePage() {
        guard guided else { return }
        step = GuidedStep(page: currentPage ?? step.page)
        currentScreen?.focus(nil, animated: true)
        reportGuide()
    }

    private func panelRect(_ step: GuidedStep) -> CGRect? {
        guard let panel = step.panel, let list = panels[step.page]?.panels(rightToLeft: rightToLeft),
              list.indices.contains(panel) else { return nil }
        return list[panel]
    }

    private func reportGuide() {
        let count = panels[step.page]?.panels(rightToLeft: rightToLeft).count ?? 0
        onGuideChange?(step.panel, count)
    }

    /// Кадры текущей страницы и соседних — заранее, в фоне.
    private func loadPanels(around page: Int) {
        for index in [page, page + 1, page - 1] where (0..<pages.count).contains(index) {
            Task { [weak self] in await self?.ensurePanels(index) }
        }
    }

    /// Кадры страницы — из кэша или разбором в фоне; одновременные просьбы кэш сливает.
    private func ensurePanels(_ page: Int) async {
        guard panels[page] == nil, let data = pages.panelData else { return }
        let key = pages.panelKey
        let result = await Task(priority: .utility) {
            await ComicPanelCache.shared.panels(book: key, page: page) { data(page) }
        }.value
        guard let result else { return }
        panels[page] = result
        unavailablePanels.remove(page)
        if page == step.page { reportGuide() }
    }

    // MARK: UIPageViewController

    // «До» — экран слева от текущего: предыдущий по книге, у манги — следующий.
    func pageViewController(_ pageViewController: UIPageViewController, viewControllerBefore viewController: UIViewController) -> UIViewController? {
        neighbour(of: viewController, forward: rightToLeft)
    }

    func pageViewController(_ pageViewController: UIPageViewController, viewControllerAfter viewController: UIViewController) -> UIViewController? {
        neighbour(of: viewController, forward: !rightToLeft)
    }

    func pageViewController(_ pageViewController: UIPageViewController, didFinishAnimating finished: Bool,
                            previousViewControllers: [UIViewController], transitionCompleted completed: Bool) {
        guard completed, let page = currentPage else { return }
        onPageChange?(page)
    }
}

/// Экран: одна страница, половина склеенного разворота или разворот из двух, вписанный
/// в размер экрана. У манги первая страница разворота — правая. Комикс увеличивается
/// щипком и двойным тапом; у края увеличенной страницы жест переходит к листанию.
@MainActor
final class FixedScreenController: UIViewController, UIScrollViewDelegate {
    let slots: [ComicSlot]
    /// Страницы экрана по порядку книги.
    var pages: [Int] { slots.map(\.page) }
    private let source: FixedPages
    private let rightToLeft: Bool
    private var pageViews: [FixedPageContent] = []
    /// Прокрутка с увеличением — у комикса; макеты EPUB — без неё.
    private var zoomView: UIScrollView?
    private let content = UIView()
    private var laidOutSize: CGSize = .zero

    static let maxZoom: CGFloat = 5
    static let doubleTapZoom: CGFloat = 2.5

    var isZoomed: Bool { (zoomView?.zoomScale ?? 1) > 1.01 }

    /// По кадрам: увеличение ведёт листалка, жесты прокрутки и щипка выключены.
    var guided = false {
        didSet { if guided != oldValue { applyGuided() } }
    }
    var onGuidedDoubleTap: (() -> Void)?
    /// Кадр в приближении (доли страницы); nil — страница целиком.
    private var focusedPanel: CGRect?

    init(slots: [ComicSlot], source: FixedPages, rightToLeft: Bool) {
        self.slots = slots
        self.source = source
        self.rightToLeft = rightToLeft
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) не используется") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        var container: UIView = view
        if source.isComic {
            let scroll = UIScrollView(frame: view.bounds)
            scroll.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            scroll.delegate = self
            scroll.minimumZoomScale = 1
            scroll.maximumZoomScale = Self.maxZoom
            scroll.bouncesZoom = true
            scroll.showsHorizontalScrollIndicator = false
            scroll.showsVerticalScrollIndicator = false
            scroll.contentInsetAdjustmentBehavior = .never
            scroll.decelerationRate = .fast
            scroll.addSubview(content)
            view.addSubview(scroll)
            zoomView = scroll
            container = content

            let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap))
            doubleTap.numberOfTapsRequired = 2
            scroll.addGestureRecognizer(doubleTap)
            applyGuided()
        }
        for slot in slots {
            let pageView = source.makeView(slot)
            pageView.isAccessibilityElement = false
            // Поля нашлись — у страницы новая пропорция, экран раскладывается заново.
            (pageView as? ComicPageView)?.onResize = { [weak self] in self?.view.setNeedsLayout() }
            container.addSubview(pageView)
            pageViews.append(pageView)
        }
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { content }

    /// Экран показан (листанием, переходом, поворотом) — переводить его страницы первыми.
    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        source.translation?.focus(pages)
    }

    /// Страница под точкой экрана и точка в долях всей страницы — для реплик перевода.
    /// Учитывает приближение, обрезку полей и половину разворота.
    func translationHit(_ point: CGPoint) -> (page: Int, point: CGPoint)? {
        guard source.translation?.isEnabled == true else { return nil }
        for case let pageView as ComicPageView in pageViews {
            let local = pageView.convert(point, from: view)
            let size = pageView.bounds.size
            guard size.width > 0, size.height > 0, pageView.bounds.contains(local) else { continue }
            let shown = pageView.source
            return (pageView.page, CGPoint(x: shown.minX + local.x / size.width * shown.width,
                                           y: shown.minY + local.y / size.height * shown.height))
        }
        return nil
    }

    /// Двойной тап: увеличить к точке или вернуть страницу целиком.
    @objc private func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
        guard let scroll = zoomView else { return }
        if guided {
            onGuidedDoubleTap?()
        } else if isZoomed {
            scroll.setZoomScale(1, animated: true)
        } else {
            let point = gesture.location(in: content)
            let size = CGSize(width: scroll.bounds.width / Self.doubleTapZoom, height: scroll.bounds.height / Self.doubleTapZoom)
            scroll.zoom(to: CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2,
                                   width: size.width, height: size.height), animated: true)
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if let scroll = zoomView, view.bounds.size != laidOutSize {
            // Экран повернули — страница заново целиком: старое увеличение к новому
            // размеру не подходит.
            laidOutSize = view.bounds.size
            scroll.zoomScale = 1
            content.frame = CGRect(origin: .zero, size: view.bounds.size)
            scroll.contentSize = view.bounds.size
        }
        // Комикс — на весь экран: у картинки свои поля, а безопасная зона съела бы
        // заметную часть страницы. Макету EPUB — безопасная зона, как раньше.
        let bounds = source.isComic ? CGRect(origin: .zero, size: view.bounds.size) : view.bounds.inset(by: view.safeAreaInsets)
        guard !pageViews.isEmpty, bounds.width > 0, bounds.height > 0 else { return }
        let ordered: [FixedPageContent] = rightToLeft ? pageViews.reversed() : pageViews
        // Общий масштаб разворота: страницы приводятся к одной высоте, вместе — в экран.
        let height = ordered.map(\.pageSize.height).max() ?? 1
        let widths = ordered.map { $0.pageSize.width * height / max($0.pageSize.height, 1) }
        let totalWidth = widths.reduce(0, +)
        let scale = min(bounds.width / totalWidth, bounds.height / height)
        var x = bounds.midX - totalWidth * scale / 2
        for (pageView, width) in zip(ordered, widths) {
            let size = CGSize(width: width * scale, height: height * scale)
            pageView.place(in: CGRect(x: x, y: bounds.midY - size.height / 2, width: size.width, height: size.height),
                           scale: size.height / max(pageView.pageSize.height, 1))
            x += size.width
        }
        // Повернули экран по кадрам — тот же кадр под новый размер.
        if guided, let focusedPanel { focus(focusedPanel, animated: false) }
    }

    private func applyGuided() {
        guard let scroll = zoomView else { return }
        scroll.panGestureRecognizer.isEnabled = !guided
        scroll.pinchGestureRecognizer?.isEnabled = !guided
        if !guided, focusedPanel != nil || isZoomed {
            focusedPanel = nil
            scroll.contentInset = .zero
            scroll.setZoomScale(1, animated: true)
        }
    }

    /// Плавно приблизить кадр (доли страницы) к центру экрана; nil — страница целиком.
    /// На странице без полей кадр пересчитывается в доли того, что видно.
    func focus(_ panel: CGRect?, animated: Bool) {
        focusedPanel = panel
        guard let scroll = zoomView, let page = pageViews.first, page.frame.width > 0 else { return }
        let size = scroll.bounds.size
        let changes: () -> Void
        if let found = panel {
            let panel = (page as? ComicPageView).map { ComicCrop.map(found, into: $0.source) } ?? found
            let frame = page.frame
            let rect = CGRect(x: frame.minX + panel.minX * frame.width, y: frame.minY + panel.minY * frame.height,
                              width: max(panel.width * frame.width, 1), height: max(panel.height * frame.height, 1))
            let zoom = min(max(min(size.width / rect.width, size.height / rect.height) * 0.94, 1), Self.maxZoom)
            // Кадр у края страницы тоже встаёт по центру: прокрутке нужен запас за краями.
            let inset = UIEdgeInsets(top: size.height, left: size.width, bottom: size.height, right: size.width)
            let offset = CGPoint(x: rect.midX * zoom - size.width / 2, y: rect.midY * zoom - size.height / 2)
            changes = {
                scroll.contentInset = inset
                scroll.zoomScale = zoom
                scroll.contentOffset = offset
            }
        } else {
            changes = {
                scroll.zoomScale = 1
                scroll.contentInset = .zero
                scroll.contentOffset = .zero
            }
        }
        if animated {
            UIView.animate(withDuration: 0.35, delay: 0, options: [.curveEaseInOut, .beginFromCurrentState], animations: changes)
        } else {
            changes()
        }
    }
}

/// Страница комикса: картинка раскодируется в фоне, чтобы листание не дёргалось.
/// Показывается её часть (ADR-076): без однотонных полей, если их обрезают, или
/// половина склеенного разворота. Слабый скан сначала показывается как есть, а
/// улучшенный подменяет его, когда готов.
@MainActor
final class ComicPageView: UIView, FixedPageContent {
    private let fullSize: CGSize
    private let slot: ComicSlot
    /// Поля страницы (доли картинки); nil — не обрезаем или полей нет.
    private var crop: CGRect?
    private let imageView = UIImageView()
    private var image: CGImage?
    private var enhanced: CGImage?
    /// Реплики с переводом поверх картинки (ADR-091).
    private var translationView: ComicTranslationOverlayView?
    /// Пропорция показываемого изменилась (нашлись поля).
    var onResize: (() -> Void)?

    var page: Int { slot.page }
    /// Что показывать от картинки, доли.
    var source: CGRect { slot.sourceRect(crop: crop) }
    var pageSize: CGSize { ComicCrop.size(fullSize, showing: source) }

    init(load: @escaping @Sendable () -> Data?, pageSize: CGSize?, slot: ComicSlot = ComicSlot(page: 0),
         margins: (@Sendable (Data) async -> CGRect?)? = nil, enhance: Bool = false, viewport: CGSize = .zero,
         translation: ComicTranslationController? = nil) {
        fullSize = pageSize ?? CGSize(width: 800, height: 1200)
        self.slot = slot
        super.init(frame: .zero)
        imageView.contentMode = .scaleAspectFit
        imageView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(imageView)
        if let translation {
            let overlay = ComicTranslationOverlayView(controller: translation, page: slot.page)
            overlay.show(page: slot.page, source: slot.sourceRect(crop: nil))
            addSubview(overlay)
            translationView = overlay
        }
        let maxSide = max(fullSize.width, fullSize.height)
        Task { [weak self] in
            // Картинка и поля — вместе: страница сразу встаёт без полей, а не прыгает.
            let loaded = await Task.detached(priority: .userInitiated) { () -> (Data, CGImage)? in
                guard let data = load(), let image = ComicImageIO.decode(data, maxSide: maxSide) else { return nil }
                return (data, image)
            }.value
            guard let self, let (data, image) = loaded else { return }
            if let margins { crop = await margins(data) }
            self.image = image
            show()
            if crop != nil { onResize?() }
            guard enhance, viewport.width > 0 else { return }
            let shown = source
            let full = CGSize(width: viewport.width / shown.width, height: viewport.height / shown.height)
            if let better = await EnhancedPageCache.shared.image(data: data, viewport: full) {
                enhanced = better
                show()
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) не используется") }

    private func show() {
        guard let picture = enhanced ?? image else { return }
        imageView.image = UIImage(cgImage: ComicImageIO.crop(picture, to: source))
        translationView?.show(page: slot.page, source: source)
    }

    func place(in frame: CGRect, scale: CGFloat) {
        self.frame = frame
        imageView.frame = bounds
        translationView?.frame = bounds
    }
}

/// Страница-макет: WKWebView в размере макета, уменьшенный преобразованием —
/// так вёрстка внутри видит ровно свой viewport и не перестраивается.
@MainActor
final class FixedPageView: UIView, FixedPageContent {
    let pageSize: CGSize
    private let webView: WKWebView

    init(pageSize: CGSize, schemeHandler: FixedLayoutSchemeHandler?) {
        self.pageSize = pageSize
        let configuration = WKWebViewConfiguration()
        if let schemeHandler { configuration.setURLSchemeHandler(schemeHandler, forURLScheme: FixedLayoutSchemeHandler.scheme) }
        configuration.suppressesIncrementalRendering = true
        // Страницам книги скрипты не нужны для показа; интерактивные книги — не наш случай.
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        webView = WKWebView(frame: CGRect(origin: .zero, size: pageSize), configuration: configuration)
        super.init(frame: .zero)
        backgroundColor = .white
        clipsToBounds = true
        webView.isOpaque = false
        webView.backgroundColor = .white
        webView.scrollView.isScrollEnabled = false
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.isUserInteractionEnabled = false
        webView.layer.anchorPoint = .zero
        addSubview(webView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) не используется") }

    func load(href: String) {
        guard let url = FixedLayoutSchemeHandler.url(for: href) else { return }
        webView.load(URLRequest(url: url))
    }

    func place(in frame: CGRect, scale: CGFloat) {
        self.frame = frame
        webView.bounds = CGRect(origin: .zero, size: pageSize)
        webView.transform = CGAffineTransform(scaleX: scale, y: scale)
        webView.layer.position = .zero
    }
}

#endif

#if canImport(UIKit)
/// Какая читалка нужна книге: обычная — для текста, просмотрщик — для
/// фиксированной вёрстки и комиксов.
struct BookReader: View {
    @Environment(\.dismiss) private var dismiss
    let record: BookRecord
    let document: any BookDocument
    let store: LibraryStore
    let settingsStore: ReaderSettingsStore
    var onClose: (() -> Void)?
    /// Открыть другую книгу вместо этой — следующую в серии с экрана «Конец книги».
    var onOpenBook: ((BookRecord) -> Void)?

    var body: some View {
        if let audiobook = document as? AudiobookDocument {
            NavigationStack {
                AudiobookPlayerView(record: record, document: audiobook, store: store,
                                    onClose: onClose ?? { dismiss() }, onOpenBook: onOpenBook)
            }
        } else if document is PDFBookDocument {
            // Страницы PDF; переключили на «вашу вёрстку» (ADR-109) — книга откроется заново обычной читалкой.
            ReopeningReaderScene(opened: .init(record: record, document: document), store: store,
                                 settingsStore: settingsStore, onClose: onClose, onOpenBook: onOpenBook)
        } else if let djvu = document as? DjVuBookDocument {
            NavigationStack {
                DjVuReaderView(record: record, document: djvu, store: store, onClose: onClose ?? { dismiss() })
            }
        } else if document.layout.isFixed, document is EPUBDocument || document is ComicDocument {
            FixedLayoutReaderScene(record: record, document: document, store: store, onClose: onClose)
        } else {
            ReopeningReaderScene(opened: .init(record: record, document: document), store: store,
                                 settingsStore: settingsStore, onClose: onClose, onOpenBook: onOpenBook)
        }
    }
}

/// Обычная читалка, которая открывает книгу заново, когда сменилась разметка глав
/// (ADR-085) или слой текста — у PDF и вид: страницы или своя вёрстка (ADR-109): места и заметки уже перенесены в новые главы, старая модель их больше
/// не пишет — хранилище не примет места из прежней нарезки.
struct ReopeningReaderScene: View {
    struct Opened: Identifiable {
        let id = UUID()
        let record: BookRecord
        let document: any BookDocument
    }

    @State var opened: Opened
    let store: LibraryStore
    let settingsStore: ReaderSettingsStore
    var onClose: (() -> Void)?
    var onOpenBook: ((BookRecord) -> Void)?

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Group {
            if let pdf = opened.document as? PDFBookDocument {
                NavigationStack {
                    PDFReaderView(record: opened.record, data: pdf.data, store: store, onClose: onClose ?? { dismiss() })
                }
            } else {
                ReaderScene(record: opened.record, document: opened.document, store: store, settingsStore: settingsStore,
                            onClose: onClose, onOpenBook: onOpenBook)
            }
        }
            .id(opened.id)
            .onReceive(NotificationCenter.default.publisher(for: .libraryChaptersChanged)) { note in
                guard note.userInfo?["bookID"] as? UUID == opened.record.id else { return }
                Task {
                    guard let record = await store.book(id: opened.record.id),
                          let document = try? await store.open(record) else { return }
                    opened = Opened(record: record, document: document)
                }
            }
    }
}
#endif
