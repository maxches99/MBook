import MBookLibrary
import SwiftUI
import WebKit

/// Модель браузера: где мы, можно ли назад, какие работы на странице.
@MainActor
@Observable
final class FicbookBrowserModel: NSObject, WKNavigationDelegate {
    let webView: WKWebView
    var url: URL?
    var title = ""
    var canGoBack = false
    var canGoForward = false
    var isLoading = false
    /// Работы, на которые ссылается открытая страница, — «Забрать все».
    var worksOnPage: [String] = []
    /// Страница не загрузилась: нет сети, сайт недоступен из этой сети.
    var loadError: String?

    override init() {
        // Сессия — в хранилище по умолчанию: вход сохраняется между запусками.
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .default()
        webView = WKWebView(frame: .zero, configuration: configuration)
        super.init()
        webView.navigationDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        webView.load(URLRequest(url: Ficbook.home))
    }

    var currentWork: String? { url.flatMap(Ficbook.workID) }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        loadError = nil
        update()
    }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        update()
        guard (error as NSError).code != NSURLErrorCancelled else { return }
        loadError = error.localizedDescription
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        update()
        Task { await collectWorks() }
    }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        update()
        guard (error as NSError).code != NSURLErrorCancelled else { return }
        loadError = error.localizedDescription
    }

    func retry() {
        loadError = nil
        if webView.url == nil { webView.load(URLRequest(url: Ficbook.home)) } else { webView.reload() }
    }

    private func update() {
        url = webView.url
        title = webView.title ?? ""
        canGoBack = webView.canGoBack
        canGoForward = webView.canGoForward
        isLoading = webView.isLoading
    }

    func collectWorks() async {
        let script = "Array.from(document.querySelectorAll('a[href*=\"/readfic/\"]')).map(a => a.href)"
        let links = (try? await webView.evaluateJavaScript(script)) as? [String] ?? []
        var works = Ficbook.works(in: links)
        // Сама открытая работа — не «ещё одна на странице».
        if let current = currentWork { works.removeAll { $0 == current } }
        worksOnPage = works
    }
}

#if os(iOS)
private typealias WebRepresentable = UIViewRepresentable
#else
private typealias WebRepresentable = NSViewRepresentable
#endif

private struct WebView: WebRepresentable {
    let webView: WKWebView
    #if os(iOS)
    func makeUIView(context: Context) -> WKWebView { webView }
    func updateUIView(_ view: WKWebView, context: Context) {}
    #else
    func makeNSView(context: Context) -> WKWebView { webView }
    func updateNSView(_ view: WKWebView, context: Context) {}
    #endif
}

/// «С фикбука»: сайт как есть, плюс «В MBook» для работы и «Забрать все»
/// для списка — понравившиеся, сборники, подборки.
public struct FicbookBrowser: View {
    @State private var browser = FicbookBrowserModel()
    @State private var importer: FicbookImporter
    @State private var confirmsAll = false
    let onChange: () -> Void
    @Environment(\.dismiss) private var dismiss

    public init(store: LibraryStore, onChange: @escaping () -> Void) {
        _importer = State(wrappedValue: FicbookImporter(store: store))
        self.onChange = onChange
    }

    public var body: some View {
        NavigationStack {
            WebView(webView: browser.webView)
                .ignoresSafeArea(edges: .bottom)
                .overlay {
                    if let error = browser.loadError {
                        ContentUnavailableView {
                            Label("Фикбук не открылся", systemImage: "wifi.exclamationmark")
                        } description: {
                            Text("\(error)\n\nЕсли сайт недоступен из вашей сети, откройте его так же, как в браузере, — например, через VPN.")
                        } actions: {
                            Button("Повторить") { browser.retry() }
                        }
                        .background(.background)
                    } else if browser.isLoading, browser.title.isEmpty {
                        ProgressView()
                    }
                }
                .safeAreaInset(edge: .bottom) { bottomBar }
                .navigationTitle(browser.title.isEmpty ? String(localized: "Книга фанфиков") : browser.title)
                .inlineNavigationTitle()
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Готово") {
                            Task { await Ficbook.shareCookies() }
                            onChange()
                            dismiss()
                        }
                    }
                    ToolbarItemGroup(placement: .primaryAction) {
                        Button { browser.webView.goBack() } label: { Image(systemName: "chevron.left") }
                            .disabled(!browser.canGoBack)
                        Button { browser.webView.goForward() } label: { Image(systemName: "chevron.right") }
                            .disabled(!browser.canGoForward)
                        Button { browser.retry() } label: { Image(systemName: "arrow.clockwise") }
                    }
                }
                .confirmationDialog(
                    String(localized: "Забрать \(browser.worksOnPage.count) работ в MBook?"),
                    isPresented: $confirmsAll, titleVisibility: .visible
                ) {
                    Button("Забрать все") { importer.enqueue(browser.worksOnPage) }
                } message: {
                    Text("Работы скачаются по одной, раз в несколько секунд. Уже добавленные пропускаются.")
                }
                .onChange(of: importer.added.count) { onChange() }
        }
        #if os(macOS)
        .frame(minWidth: 900, minHeight: 700)
        #endif
    }

    @ViewBuilder
    private var bottomBar: some View {
        VStack(spacing: 8) {
            if importer.isRunning || importer.total > 0 {
                progress
            }
            HStack(spacing: 10) {
                if let work = browser.currentWork {
                    Button {
                        importer.enqueue([work])
                    } label: {
                        Label("В MBook", systemImage: "arrow.down.to.line")
                    }
                    .buttonStyle(.borderedProminent)
                }
                if browser.worksOnPage.count > 1 {
                    Button {
                        confirmsAll = true
                    } label: {
                        Label("Забрать все (\(browser.worksOnPage.count))", systemImage: "square.and.arrow.down.on.square")
                    }
                    .buttonStyle(.bordered)
                }
                Spacer(minLength: 0)
            }
        }
        .padding(12)
        .background(.bar)
    }

    private var progress: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                if importer.isRunning {
                    ProgressView(value: Double(importer.done), total: Double(max(importer.total, 1)))
                    Text("\(importer.done) из \(importer.total)").font(.caption.monospacedDigit())
                    Button("Стоп") { importer.cancel() }.buttonStyle(.borderless).font(.caption)
                } else {
                    Text("Добавлено: \(importer.added.count)" + (importer.skipped > 0 ? String(localized: ", уже были: \(importer.skipped)") : ""))
                        .font(.caption)
                }
            }
            if let last = importer.added.last {
                Text("«\(last)» — на полке").font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            if importer.needsLogin {
                Label("Скачивание доступно только после входа — войдите в аккаунт здесь же, в браузере, и нажмите снова.",
                      systemImage: "person.crop.circle.badge.exclamationmark")
                    .font(.caption).foregroundStyle(.orange)
            } else if let failure = importer.failures.last {
                Text("Не вышло: \(failure.message)").font(.caption).foregroundStyle(.orange).lineLimit(2)
            }
        }
    }
}
