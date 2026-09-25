import MBookLibrary
import MBookOPDS
import SwiftUI
import WebKit

/// Модель браузера: где мы, можно ли назад, какие работы на странице.
@MainActor
@Observable
final class FicbookBrowserModel: NSObject, WKNavigationDelegate, WKDownloadDelegate {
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
    /// Файл, скачанный кнопкой самого сайта, и работа, со страницы которой его скачали.
    var onFile: ((URL, String?) -> Void)?
    var isDownloading = false
    private var downloadWork: String?
    private var downloadDestination: URL?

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

    // MARK: - Скачивание кнопками сайта

    /// Ссылка с атрибутом download или ответ, который браузер не показывает
    /// (EPUB, FB2, ZIP, «вложение»), — это файл: скачиваем и кладём на полку.
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        navigationAction.shouldPerformDownload ? .download : .allow
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        let http = navigationResponse.response as? HTTPURLResponse
        let disposition = (http?.value(forHTTPHeaderField: "Content-Disposition") ?? "").lowercased()
        let mime = navigationResponse.response.mimeType?.lowercased() ?? ""
        let bookTypes = ["application/epub+zip", "application/x-fictionbook+xml", "application/zip", "application/octet-stream",
                         "application/x-zip-compressed", "text/fb2+xml"]
        if disposition.contains("attachment") || bookTypes.contains(mime) || !navigationResponse.canShowMIMEType {
            return .download
        }
        return .allow
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        begin(download)
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        begin(download)
    }

    private func begin(_ download: WKDownload) {
        download.delegate = self
        downloadWork = currentWork
        isDownloading = true
    }

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String) async -> URL? {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ficbook-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(suggestedFilename.isEmpty ? "book" : suggestedFilename)
        downloadDestination = url
        return url
    }

    func downloadDidFinish(_ download: WKDownload) {
        isDownloading = false
        if let file = downloadDestination { onFile?(file, downloadWork) }
        downloadDestination = nil
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        isDownloading = false
        loadError = error.localizedDescription
    }

    func open(_ url: URL) {
        loadError = nil
        webView.load(URLRequest(url: url))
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
        // User-Agent браузера — для проверки обновлений обычными запросами:
        // с «чужим» User-Agent сайт может принять запрос за робота.
        if let agent = try? await webView.evaluateJavaScript("navigator.userAgent") as? String {
            UserDefaults.standard.set(agent, forKey: LinkImporter.ficbookUserAgentKey)
        }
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
                .onAppear {
                    browser.onFile = { file, work in
                        Task { await importer.importDownloaded(file, work: work) }
                    }
                }
        }
        #if os(macOS)
        .frame(minWidth: 900, minHeight: 700)
        #endif
    }

    @ViewBuilder
    private var bottomBar: some View {
        VStack(spacing: 8) {
            if importer.isRunning || importer.total > 0 || !importer.added.isEmpty || browser.isDownloading {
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
            if browser.isDownloading {
                HStack { ProgressView().controlSize(.small); Text("Скачиваю…").font(.caption) }
            }
            if importer.restricted {
                Label("Фикбук не даёт скачивать работы на сайте с этим аккаунтом — только в своём приложении или с улучшенным аккаунтом. Скачайте работу в приложении «Книга фанфиков» и отправьте файл в MBook через «Поделиться»: книга сразу ляжет на полку.",
                      systemImage: "lock")
                    .font(.caption).foregroundStyle(.orange)
            } else if let work = importer.needsManualDownload {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Ссылку на файл не нашло. Откройте страницу скачивания и нажмите кнопку EPUB или FB2 на самом сайте — книга ляжет на полку.")
                        .font(.caption).foregroundStyle(.orange)
                    Button("Открыть страницу скачивания") { browser.open(Ficbook.downloadPage(work)) }
                        .font(.caption.weight(.semibold))
                }
            } else if let failure = importer.failures.last {
                Text("Не вышло: \(failure.message)").font(.caption).foregroundStyle(.orange).lineLimit(3)
            }
        }
    }
}
