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
    @Environment(\.dismiss) private var dismiss

    public init(record: BookRecord, document: any BookDocument, store: LibraryStore, onClose: (() -> Void)? = nil) {
        self.record = record
        self.document = document
        self.store = store
        self.onClose = onClose
        let start = record.locator?.spineIndex ?? 0
        _page = State(initialValue: min(max(start, 0), max(document.spine.count - 1, 0)))
        _rightToLeft = State(initialValue: record.rightToLeft ?? (document.pageProgression == .rightToLeft))
    }

    private var pageCount: Int { document.spine.count }

    public var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            FixedLayoutPager(document: document, page: $page, rightToLeft: rightToLeft) {
                withAnimation(.easeOut(duration: 0.18)) { showsChrome.toggle() }
            }
            .ignoresSafeArea()

            if showsChrome {
                VStack {
                    header
                    Spacer()
                    footer
                }
                .transition(.opacity)
            }
        }
        .statusBarHidden(!showsChrome)
        .preferredColorScheme(.dark)
        .sheet(isPresented: $showsContents) { contents }
        .onChange(of: page) { _, new in
            if !isDragging { sliderValue = Double(new) }
            save(new)
        }
        .onChange(of: rightToLeft) { _, new in
            let store = store
            let id = record.id
            Task { await store.setRightToLeft(bookID: id, new) }
        }
        .onAppear { sliderValue = Double(page) }
    }

    private var header: some View {
        HStack {
            Button {
                save(page)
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
            Menu {
                Toggle(isOn: $rightToLeft) { Label("Справа налево", systemImage: "arrow.left") }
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
            if pageCount > 1 {
                Slider(value: $sliderValue, in: 0...Double(pageCount - 1), step: 1) { editing in
                    isDragging = editing
                    if !editing { page = Int(sliderValue.rounded()) }
                }
                .accessibilityLabel("Страница")
                // Манга: начало книги справа — и ползунок идёт оттуда же.
                .environment(\.layoutDirection, rightToLeft ? .rightToLeft : .leftToRight)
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
        page = min(max(index, 0), pageCount - 1)
    }

    private func save(_ index: Int) {
        let progression = pageCount > 1 ? Double(index) / Double(pageCount - 1) : 1
        var locator = ReadingLocator(spineIndex: index, characterOffset: 0)
        locator.progression = progression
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
    private let schemeHandler: FixedLayoutSchemeHandler?

    init(document: any BookDocument) {
        self.document = document
        count = document.spine.count
        if case .fixed(_, let spread) = document.layout { allowsSpread = spread } else { allowsSpread = false }
        if let comic = document as? ComicDocument {
            isComic = true
            sizes = comic.pageSizes
            schemeHandler = nil
        } else {
            isComic = false
            sizes = Array(repeating: nil, count: count)
            schemeHandler = (document as? EPUBDocument).map { FixedLayoutSchemeHandler(document: $0) }
        }
    }

    func makeView(_ index: Int) -> FixedPageContent {
        if let comic = document as? ComicDocument {
            // Страница читается из архива уже в фоновой задаче страницы, не на главном потоке.
            return ComicPageView(load: { comic.image(at: index) }, pageSize: comic.pageSizes[index])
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
    let onToggleChrome: () -> Void

    func makeUIViewController(context: Context) -> FixedLayoutPagerController {
        let controller = FixedLayoutPagerController(pages: FixedPages(document: document), rightToLeft: rightToLeft)
        controller.onPageChange = { page = $0 }
        controller.onToggleChrome = onToggleChrome
        controller.show(page: page, animated: false)
        return controller
    }

    func updateUIViewController(_ controller: FixedLayoutPagerController, context: Context) {
        controller.onPageChange = { page = $0 }
        controller.setRightToLeft(rightToLeft)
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

    private let pager = UIPageViewController(transitionStyle: .scroll, navigationOrientation: .horizontal,
                                             options: [.interPageSpacing: 16])
    private var spread = false
    private var screens: [[Int]]

    init(pages: FixedPages, rightToLeft: Bool) {
        self.pages = pages
        self.rightToLeft = rightToLeft
        screens = PageSpreads.screens(sizes: pages.sizes, spread: false)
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
    }

    /// Одиночный тап ждёт, не двойной ли это (двойной увеличивает комикс).
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRequireFailureOf other: UIGestureRecognizer) -> Bool {
        (other as? UITapGestureRecognizer)?.numberOfTapsRequired == 2
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        // Разворот — когда книга его допускает и экран лежит на боку.
        let wanted = pages.allowsSpread && PageSpreads.wantsSpread(in: view.bounds.size)
        if wanted != spread {
            let current = currentPage ?? 0
            spread = wanted
            screens = PageSpreads.screens(sizes: pages.sizes, spread: wanted)
            show(page: current, animated: false)
        }
    }

    /// Направление сменили в настройках книги: тот же экран, листание — в другую сторону.
    func setRightToLeft(_ value: Bool) {
        guard value != rightToLeft else { return }
        rightToLeft = value
        show(page: currentPage ?? 0, animated: false)
    }

    var currentPage: Int? { (pager.viewControllers?.first as? FixedScreenController)?.pages.first }

    func shows(_ page: Int) -> Bool {
        (pager.viewControllers?.first as? FixedScreenController)?.pages.contains(page) ?? false
    }

    func show(page: Int, animated: Bool) {
        guard (0..<pages.count).contains(page) else { return }
        let screen = PageSpreads.screen(containing: page, in: screens)
        let later = page >= (currentPage ?? 0)
        pager.setViewControllers([makeScreen(screen)], direction: direction(forward: later), animated: animated)
    }

    /// Вперёд по книге — «следующий» контроллер слева направо и «предыдущий» у манги.
    private func direction(forward: Bool) -> UIPageViewController.NavigationDirection {
        forward != rightToLeft ? .forward : .reverse
    }

    private func makeScreen(_ index: Int) -> FixedScreenController {
        FixedScreenController(pages: screens[index], source: pages, rightToLeft: rightToLeft)
    }

    /// Соседний экран по книге: вперёд или назад.
    private func neighbour(of controller: UIViewController, forward: Bool) -> FixedScreenController? {
        guard let screen = controller as? FixedScreenController, let first = screen.pages.first else { return nil }
        // Экран мог быть собран до смены разворота — ищем по странице, а не по номеру.
        let index = PageSpreads.screen(containing: first, in: screens) + (forward ? 1 : -1)
        return screens.indices.contains(index) ? makeScreen(index) : nil
    }

    @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
        let x = gesture.location(in: view).x
        let width = view.bounds.width
        // Увеличенную страницу разглядывают: тап у края не листает.
        let zoomed = (pager.viewControllers?.first as? FixedScreenController)?.isZoomed ?? false
        // Манга: тап слева — вперёд, справа — назад.
        if zoomed {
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

/// Экран: одна страница или разворот из двух, вписанный в размер экрана.
/// У манги первая страница разворота — правая. Комикс увеличивается щипком и
/// двойным тапом; у края увеличенной страницы жест переходит к листанию.
@MainActor
final class FixedScreenController: UIViewController, UIScrollViewDelegate {
    let pages: [Int]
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

    init(pages: [Int], source: FixedPages, rightToLeft: Bool) {
        self.pages = pages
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
        }
        for index in pages {
            let pageView = source.makeView(index)
            pageView.isAccessibilityElement = false
            container.addSubview(pageView)
            pageViews.append(pageView)
        }
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { content }

    /// Двойной тап: увеличить к точке или вернуть страницу целиком.
    @objc private func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
        guard let scroll = zoomView else { return }
        if isZoomed {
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
        if let scroll = zoomView {
            // Экран повернули — страница заново целиком: старое увеличение к новому
            // размеру не подходит.
            guard view.bounds.size != laidOutSize else { return }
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
    }
}

/// Страница комикса: картинка раскодируется в фоне, чтобы листание не дёргалось.
@MainActor
final class ComicPageView: UIView, FixedPageContent {
    let pageSize: CGSize
    private let imageView = UIImageView()

    init(load: @escaping @Sendable () -> Data?, pageSize: CGSize?) {
        self.pageSize = pageSize ?? CGSize(width: 800, height: 1200)
        super.init(frame: .zero)
        imageView.contentMode = .scaleAspectFit
        imageView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(imageView)
        Task { [weak self] in
            let image = await Task.detached(priority: .userInitiated) {
                load().flatMap { UIImage(data: $0)?.preparingForDisplay() }
            }.value
            self?.imageView.image = image
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) не используется") }

    func place(in frame: CGRect, scale: CGFloat) {
        self.frame = frame
        imageView.frame = bounds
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
        } else if let pdf = document as? PDFBookDocument {
            NavigationStack {
                PDFReaderView(record: record, data: pdf.data, store: store, onClose: onClose ?? { dismiss() })
            }
        } else if let djvu = document as? DjVuBookDocument {
            NavigationStack {
                DjVuReaderView(record: record, document: djvu, store: store, onClose: onClose ?? { dismiss() })
            }
        } else if document.layout.isFixed, document is EPUBDocument || document is ComicDocument {
            FixedLayoutReaderScene(record: record, document: document, store: store, onClose: onClose)
        } else {
            ReaderScene(record: record, document: document, store: store, settingsStore: settingsStore,
                        onClose: onClose, onOpenBook: onOpenBook)
        }
    }
}
#endif
