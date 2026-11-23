#if os(macOS)
import AppKit
import MBookDomain
import MBookFormatEPUB
import MBookLibrary
import MBookReader
import SwiftUI
import WebKit

/// Книга-макет на Mac: страница в WebKit, масштаб под окно, стрелки и свайп листают.
public struct MacFixedLayoutView: View {
    let record: BookRecord
    let document: EPUBDocument
    let store: LibraryStore
    @State private var page: Int

    public init(record: BookRecord, document: EPUBDocument, store: LibraryStore) {
        self.record = record
        self.document = document
        self.store = store
        _page = State(initialValue: min(max(record.locator?.spineIndex ?? 0, 0), max(document.spine.count - 1, 0)))
    }

    public var body: some View {
        VStack(spacing: 0) {
            MacFixedPage(document: document, page: page) { forward in go(page + (forward ? 1 : -1)) }
                .background(Color.black)
            HStack {
                Button { go(page - 1) } label: { Image(systemName: "chevron.left") }.disabled(page == 0)
                Text("\(page + 1) из \(document.spine.count)").monospacedDigit()
                Button { go(page + 1) } label: { Image(systemName: "chevron.right") }.disabled(page + 1 >= document.spine.count)
            }
            .buttonStyle(.borderless)
            .padding(8)
        }
        .navigationTitle(record.title)
    }

    private func go(_ index: Int) {
        guard document.spine.indices.contains(index) else { return }
        page = index
        var locator = ReadingLocator(spineIndex: index, characterOffset: 0)
        locator.progression = document.spine.count > 1 ? Double(index) / Double(document.spine.count - 1) : 1
        let store = store
        let id = record.id
        Task { await store.updateProgress(bookID: id, locator: locator) }
    }
}

struct MacFixedPage: NSViewRepresentable {
    let document: EPUBDocument
    let page: Int
    let onTurn: (Bool) -> Void

    func makeNSView(context: Context) -> FixedPageHost {
        FixedPageHost(document: document)
    }

    func updateNSView(_ host: FixedPageHost, context: Context) {
        host.onTurn = onTurn
        host.show(page: page)
    }
}

/// Контейнер страницы: WKWebView размером в макет, уменьшенный `pageZoom`.
final class FixedPageHost: NSView {
    private let document: EPUBDocument
    private let webView: WKWebView
    private var pageSize = CGSize(width: 768, height: 1024)
    private var shown: Int?
    var onTurn: ((Bool) -> Void)?

    init(document: EPUBDocument) {
        self.document = document
        let configuration = FixedLayoutSchemeHandler.configuration(handler: FixedLayoutSchemeHandler(document: document))
        webView = WKWebView(frame: .zero, configuration: configuration)
        super.init(frame: .zero)
        // На Mac по странице кликают: ссылка наружу не уводит из книги.
        webView.navigationDelegate = navigationGuard
        addSubview(webView)
    }

    private let navigationGuard = FixedLayoutNavigationGuard()

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) не используется") }

    override var acceptsFirstResponder: Bool { true }

    func show(page: Int) {
        guard shown != page, document.spine.indices.contains(page) else { return }
        shown = page
        let item = document.spine[page]
        let fallback: CGSize? = if case .fixed(let size, _) = document.layout { size } else { nil }
        pageSize = document.pageSize(of: item) ?? fallback ?? pageSize
        if let href = document.href(of: item), let url = FixedLayoutSchemeHandler.url(for: href) {
            webView.load(URLRequest(url: url))
        }
        needsLayout = true
        window?.makeFirstResponder(self)
    }

    override func layout() {
        super.layout()
        let scale = min(bounds.width / pageSize.width, bounds.height / pageSize.height)
        let size = CGSize(width: pageSize.width * scale, height: pageSize.height * scale)
        webView.frame = CGRect(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2,
                               width: size.width, height: size.height)
        webView.pageZoom = scale
    }

    override func keyDown(with event: NSEvent) {
        switch event.specialKey {
        case .rightArrow?, .downArrow?, .pageDown?: onTurn?(true)
        case .leftArrow?, .upArrow?, .pageUp?: onTurn?(false)
        default: if event.characters == " " { onTurn?(true) } else { super.keyDown(with: event) }
        }
    }

    override func swipe(with event: NSEvent) {
        if event.deltaX != 0 { onTurn?(event.deltaX < 0) }
    }
}
#endif
