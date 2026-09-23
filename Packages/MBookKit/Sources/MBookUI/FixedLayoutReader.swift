#if canImport(UIKit)
import MBookReader
import MBookDomain
import MBookFormatEPUB
import MBookLibrary
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import WebKit

/// Книга с фиксированной вёрсткой: страница — готовый HTML-макет, её показывает
/// WebKit целиком, масштабом по экрану. Шрифт, поля и темы тут не действуют —
/// макет задуман именно таким (ADR-026).
public struct FixedLayoutReaderScene: View {
    let record: BookRecord
    let document: EPUBDocument
    let store: LibraryStore
    let onClose: (() -> Void)?

    @State private var page = 0
    @State private var showsChrome = true
    @State private var showsContents = false
    @State private var sliderValue = 0.0
    @State private var isDragging = false
    @Environment(\.dismiss) private var dismiss

    public init(record: BookRecord, document: EPUBDocument, store: LibraryStore, onClose: (() -> Void)? = nil) {
        self.record = record
        self.document = document
        self.store = store
        self.onClose = onClose
        let start = record.locator?.spineIndex ?? 0
        _page = State(initialValue: min(max(start, 0), max(document.spine.count - 1, 0)))
    }

    private var pageCount: Int { document.spine.count }

    public var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            FixedLayoutPager(document: document, page: $page) {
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
            .accessibilityLabel(onClose == nil ? "Библиотека" : "Закрыть окно")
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

/// Страницы листаются как в «Книгах»: горизонтальная прокрутка по одной (или по
/// развороту в альбомной ориентации iPad, если книга задумана разворотами).
struct FixedLayoutPager: UIViewControllerRepresentable {
    let document: EPUBDocument
    @Binding var page: Int
    let onToggleChrome: () -> Void

    func makeUIViewController(context: Context) -> FixedLayoutPagerController {
        let controller = FixedLayoutPagerController(document: document)
        controller.onPageChange = { page = $0 }
        controller.onToggleChrome = onToggleChrome
        controller.show(page: page, animated: false)
        return controller
    }

    func updateUIViewController(_ controller: FixedLayoutPagerController, context: Context) {
        controller.onPageChange = { page = $0 }
        if !controller.shows(page) { controller.show(page: page, animated: false) }
    }
}

@MainActor
final class FixedLayoutPagerController: UIViewController, UIPageViewControllerDataSource, UIPageViewControllerDelegate {
    let document: EPUBDocument
    var onPageChange: ((Int) -> Void)?
    var onToggleChrome: (() -> Void)?

    private let pager = UIPageViewController(transitionStyle: .scroll, navigationOrientation: .horizontal,
                                             options: [.interPageSpacing: 16])
    private let schemeHandler: FixedLayoutSchemeHandler
    private var pagesPerScreen = 1

    init(document: EPUBDocument) {
        self.document = document
        schemeHandler = FixedLayoutSchemeHandler(document: document)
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
        view.addGestureRecognizer(tap)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let wanted = wantsSpread ? 2 : 1
        if wanted != pagesPerScreen {
            let current = currentPage ?? 0
            pagesPerScreen = wanted
            show(page: current, animated: false)
        }
    }

    /// Разворот — когда книга задумана разворотами и экран лежит на боку.
    private var wantsSpread: Bool {
        guard case .fixed(_, let spread) = document.layout, spread else { return false }
        return view.bounds.width > view.bounds.height && view.bounds.width >= 900
    }

    /// Первая страница разворота: обложка одна, дальше пары (2–3, 4–5…), как в книге.
    private func screenStart(for page: Int) -> Int {
        guard pagesPerScreen == 2, page > 0 else { return page }
        return page - (page - 1) % 2
    }

    private func pages(from start: Int) -> [Int] {
        guard pagesPerScreen == 2, start > 0 else { return [start] }
        return [start, start + 1].filter { document.spine.indices.contains($0) }
    }

    var currentPage: Int? { (pager.viewControllers?.first as? FixedScreenController)?.pages.first }

    func shows(_ page: Int) -> Bool {
        (pager.viewControllers?.first as? FixedScreenController)?.pages.contains(page) ?? false
    }

    func show(page: Int, animated: Bool) {
        guard document.spine.indices.contains(page) else { return }
        let screen = makeScreen(from: screenStart(for: page))
        let forward = page >= (currentPage ?? 0)
        pager.setViewControllers([screen], direction: forward ? .forward : .reverse, animated: animated)
    }

    private func makeScreen(from start: Int) -> FixedScreenController {
        FixedScreenController(document: document, pages: pages(from: start), schemeHandler: schemeHandler)
    }

    @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
        let x = gesture.location(in: view).x
        let width = view.bounds.width
        if x < width * 0.25 {
            turn(forward: false)
        } else if x > width * 0.75 {
            turn(forward: true)
        } else {
            onToggleChrome?()
        }
    }

    private func turn(forward: Bool) {
        guard let current = pager.viewControllers?.first,
              let next = forward
                ? pageViewController(pager, viewControllerAfter: current)
                : pageViewController(pager, viewControllerBefore: current) else { return }
        pager.setViewControllers([next], direction: forward ? .forward : .reverse, animated: true) { [weak self] _ in
            if let page = (next as? FixedScreenController)?.pages.first { self?.onPageChange?(page) }
        }
    }

    override var keyCommands: [UIKeyCommand]? {
        [
            UIKeyCommand(input: UIKeyCommand.inputRightArrow, modifierFlags: [], action: #selector(keyForward)),
            UIKeyCommand(input: " ", modifierFlags: [], action: #selector(keyForward)),
            UIKeyCommand(input: UIKeyCommand.inputLeftArrow, modifierFlags: [], action: #selector(keyBack)),
        ]
    }

    override var canBecomeFirstResponder: Bool { true }
    @objc private func keyForward() { turn(forward: true) }
    @objc private func keyBack() { turn(forward: false) }

    // MARK: UIPageViewController

    func pageViewController(_ pageViewController: UIPageViewController, viewControllerBefore viewController: UIViewController) -> UIViewController? {
        guard let first = (viewController as? FixedScreenController)?.pages.first, first > 0 else { return nil }
        return makeScreen(from: screenStart(for: first - 1))
    }

    func pageViewController(_ pageViewController: UIPageViewController, viewControllerAfter viewController: UIViewController) -> UIViewController? {
        guard let last = (viewController as? FixedScreenController)?.pages.last, last + 1 < document.spine.count else { return nil }
        return makeScreen(from: last + 1)
    }

    func pageViewController(_ pageViewController: UIPageViewController, didFinishAnimating finished: Bool,
                            previousViewControllers: [UIViewController], transitionCompleted completed: Bool) {
        guard completed, let page = currentPage else { return }
        onPageChange?(page)
    }
}

/// Экран: одна страница или разворот из двух, вписанный в размер экрана.
@MainActor
final class FixedScreenController: UIViewController {
    let pages: [Int]
    private let document: EPUBDocument
    private let schemeHandler: FixedLayoutSchemeHandler
    private var pageViews: [FixedPageView] = []

    init(document: EPUBDocument, pages: [Int], schemeHandler: FixedLayoutSchemeHandler) {
        self.document = document
        self.pages = pages
        self.schemeHandler = schemeHandler
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) не используется") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        let fallback: CGSize? = if case .fixed(let size, _) = document.layout { size } else { nil }
        for index in pages {
            let item = document.spine[index]
            let size = document.pageSize(of: item) ?? fallback ?? CGSize(width: 768, height: 1024)
            let pageView = FixedPageView(pageSize: size, schemeHandler: schemeHandler)
            if let href = document.href(of: item) { pageView.load(href: href) }
            pageView.isAccessibilityElement = false
            view.addSubview(pageView)
            pageViews.append(pageView)
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let bounds = view.bounds.inset(by: view.safeAreaInsets)
        guard !pageViews.isEmpty, bounds.width > 0, bounds.height > 0 else { return }
        // Общий масштаб разворота: обе страницы одной высоты, вместе — в экран.
        let totalWidth = pageViews.reduce(0) { $0 + $1.pageSize.width }
        let maxHeight = pageViews.map(\.pageSize.height).max() ?? 1
        let scale = min(bounds.width / totalWidth, bounds.height / maxHeight)
        var x = bounds.midX - totalWidth * scale / 2
        for pageView in pageViews {
            let size = CGSize(width: pageView.pageSize.width * scale, height: pageView.pageSize.height * scale)
            pageView.place(in: CGRect(x: x, y: bounds.midY - size.height / 2, width: size.width, height: size.height), scale: scale)
            x += size.width
        }
    }
}

/// Страница-макет: WKWebView в размере макета, уменьшенный преобразованием —
/// так вёрстка внутри видит ровно свой viewport и не перестраивается.
@MainActor
final class FixedPageView: UIView {
    let pageSize: CGSize
    private let webView: WKWebView

    init(pageSize: CGSize, schemeHandler: FixedLayoutSchemeHandler) {
        self.pageSize = pageSize
        let configuration = WKWebViewConfiguration()
        configuration.setURLSchemeHandler(schemeHandler, forURLScheme: FixedLayoutSchemeHandler.scheme)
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

/// Отдаёт WebKit файлы книги прямо из архива: `mbook-fxl://book/OEBPS/page1.xhtml`.
/// Сеть странице недоступна — только то, что лежит в книге.
final class FixedLayoutSchemeHandler: NSObject, WKURLSchemeHandler, @unchecked Sendable {
    static let scheme = "mbook-fxl"
    private let document: EPUBDocument

    init(document: EPUBDocument) {
        self.document = document
    }

    static func url(for path: String) -> URL? {
        let encoded = path.split(separator: "/").map {
            $0.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? String($0)
        }.joined(separator: "/")
        return URL(string: "\(scheme)://book/\(encoded)")
    }

    static func path(for url: URL) -> String {
        String(url.path.drop { $0 == "/" }).removingPercentEncoding ?? String(url.path.drop { $0 == "/" })
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url else { return }
        let path = Self.path(for: url)
        guard let data = document.file(at: path) else {
            urlSchemeTask.didFailWithError(URLError(.fileDoesNotExist))
            return
        }
        let response = URLResponse(url: url, mimeType: Self.mimeType(for: path), expectedContentLength: data.count, textEncodingName: nil)
        urlSchemeTask.didReceive(response)
        urlSchemeTask.didReceive(data)
        urlSchemeTask.didFinish()
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {}

    static func mimeType(for path: String) -> String {
        let ext = (path as NSString).pathExtension.lowercased()
        switch ext {
        case "xhtml", "xht": return "application/xhtml+xml"
        case "html", "htm": return "text/html"
        case "css": return "text/css"
        case "svg": return "image/svg+xml"
        default: return UTType(filenameExtension: ext)?.preferredMIMEType ?? "application/octet-stream"
        }
    }
}
#endif

#if canImport(UIKit)
/// Какая читалка нужна книге: обычная — для текста, просмотрщик — для
/// фиксированной вёрстки.
struct BookReader: View {
    let record: BookRecord
    let document: any BookDocument
    let store: LibraryStore
    let settingsStore: ReaderSettingsStore
    var onClose: (() -> Void)?

    var body: some View {
        if document.layout.isFixed, let epub = document as? EPUBDocument {
            FixedLayoutReaderScene(record: record, document: epub, store: store, onClose: onClose)
        } else {
            ReaderScene(record: record, document: document, store: store, settingsStore: settingsStore, onClose: onClose)
        }
    }
}
#endif
