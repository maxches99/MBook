import SwiftUI
import WebKit

/// Встроенный браузер источника книг — фикбук, сайты комиксов. Сайт как есть:
/// хранилище по умолчанию (вход сохраняется между запусками, пароль вводите вы на
/// самом сайте), проверки вроде Cloudflare проходите вы в видимом окне. Файл,
/// который сайт отдаёт на скачивание, перехватывается и отдаётся в `onFile` —
/// дальше обычный импорт на полку.
@MainActor
@Observable
public final class SourceBrowserModel: NSObject, WKNavigationDelegate, WKDownloadDelegate {
    public let webView: WKWebView
    public private(set) var url: URL?
    public private(set) var title = ""
    public private(set) var canGoBack = false
    public private(set) var canGoForward = false
    public private(set) var isLoading = false
    /// Страница не загрузилась: нет сети, сайт недоступен из этой сети.
    public var loadError: String?
    public private(set) var isDownloading = false
    /// Файл, скачанный в браузере, и страница, с которой его скачали.
    public var onFile: ((URL, URL?) -> Void)?
    /// Страница догрузилась — разобрать её (работы на странице, комикс).
    public var onPageLoaded: (() async -> Void)?

    private let home: URL
    /// Типы ответов, которые не показывать, а скачивать, — сверх «вложений» и того,
    /// что браузер показать не может.
    private let fileTypes: Set<String>
    private let folderPrefix: String
    private var downloadPage: URL?
    private var downloadDestination: URL?

    /// `userAgent` — свой User-Agent вместо браузерного: сайт должен видеть тот
    /// же, что и у запросов приложения к нему.
    public init(home: URL, fileTypes: Set<String>, folderPrefix: String = "source", userAgent: String? = nil) {
        self.home = home
        self.fileTypes = fileTypes
        self.folderPrefix = folderPrefix
        // Сессия — в хранилище по умолчанию: вход сохраняется между запусками.
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .default()
        // Разметка готова раньше, чем догрузятся реклама и счётчики (`didFinish`
        // на сайтах комиксов — через несколько секунд): разбираем страницу сразу.
        let ready = ReadyMessages()
        configuration.userContentController.add(ready, name: ReadyMessages.name)
        configuration.userContentController.addUserScript(WKUserScript(
            source: "window.webkit.messageHandlers.\(ReadyMessages.name).postMessage(location.href)",
            injectionTime: .atDocumentEnd, forMainFrameOnly: true
        ))
        webView = WKWebView(frame: .zero, configuration: configuration)
        webView.customUserAgent = userAgent
        super.init()
        ready.onReady = { [weak self] in
            guard let self else { return }
            self.update()
            Task { await self.onPageLoaded?() }
        }
        webView.navigationDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        webView.load(URLRequest(url: home))
    }

    public func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        loadError = nil
        update()
    }
    public func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        update()
        guard !Self.isBenign(error) else { return }
        loadError = error.localizedDescription
    }
    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        update()
        Task { await onPageLoaded?() }
    }
    public func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        update()
        guard !Self.isBenign(error) else { return }
        loadError = error.localizedDescription
    }

    /// Отменённый переход и переход, ставший скачиванием («Frame load interrupted»), — не ошибки.
    static func isBenign(_ error: Error) -> Bool {
        let error = error as NSError
        return error.code == NSURLErrorCancelled || (error.domain == "WebKitErrorDomain" && error.code == 102)
    }

    // MARK: - Скачивание

    /// Ссылка с атрибутом download или ответ, который браузер не показывает
    /// (EPUB, FB2, CBZ, «вложение»), — это файл: скачиваем и кладём на полку.
    public func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        navigationAction.shouldPerformDownload ? .download : .allow
    }

    public func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        let http = navigationResponse.response as? HTTPURLResponse
        let disposition = (http?.value(forHTTPHeaderField: "Content-Disposition") ?? "").lowercased()
        let mime = navigationResponse.response.mimeType?.lowercased() ?? ""
        if disposition.contains("attachment") || fileTypes.contains(mime) || !navigationResponse.canShowMIMEType {
            return .download
        }
        return .allow
    }

    public func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        begin(download)
    }

    public func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        begin(download)
    }

    private func begin(_ download: WKDownload) {
        download.delegate = self
        // Переход-скачивание не меняет открытую страницу: она и есть источник.
        downloadPage = webView.url
        isDownloading = true
    }

    public func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String) async -> URL? {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("\(folderPrefix)-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(suggestedFilename.isEmpty ? "book" : suggestedFilename)
        downloadDestination = url
        return url
    }

    public func downloadDidFinish(_ download: WKDownload) {
        isDownloading = false
        if let file = downloadDestination { onFile?(file, downloadPage) }
        downloadDestination = nil
    }

    public func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        isDownloading = false
        loadError = error.localizedDescription
    }

    // MARK: - Переходы

    public func open(_ url: URL) {
        loadError = nil
        webView.load(URLRequest(url: url))
    }

    public func open(_ request: URLRequest) {
        loadError = nil
        webView.load(request)
    }

    /// Перейти по ссылке так, будто её нажали на странице: с адресом страницы
    /// как Referer и всеми куки. Если в ответ придёт файл — его перехватит скачивание.
    public func follow(_ url: URL) {
        loadError = nil
        let literal = String(data: (try? JSONSerialization.data(withJSONObject: [url.absoluteString])) ?? Data(), encoding: .utf8) ?? "[]"
        webView.evaluateJavaScript("window.location.assign(\(literal)[0])", completionHandler: nil)
    }

    public func retry() {
        loadError = nil
        if webView.url == nil { webView.load(URLRequest(url: home)) } else { webView.reload() }
    }

    /// Разметка страницы, какой её отрисовали скрипты.
    public func html() async -> String {
        (try? await webView.evaluateJavaScript("document.documentElement.outerHTML")) as? String ?? ""
    }

    private func update() {
        url = webView.url
        title = webView.title ?? ""
        canGoBack = webView.canGoBack
        canGoForward = webView.canGoForward
        isLoading = webView.isLoading
    }
}

/// «Разметка готова» от страницы. Отдельный объект: контроллер содержимого держит
/// обработчик сильно, и модель браузера не должна попасть в этот цикл.
@MainActor
private final class ReadyMessages: NSObject, WKScriptMessageHandler {
    static let name = "mbookReady"
    var onReady: (() -> Void)?

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame else { return }
        onReady?()
    }
}

#if os(iOS)
private typealias WebRepresentable = UIViewRepresentable
#else
private typealias WebRepresentable = NSViewRepresentable
#endif

struct SourceWebView: WebRepresentable {
    let webView: WKWebView
    #if os(iOS)
    func makeUIView(context: Context) -> WKWebView { webView }
    func updateUIView(_ view: WKWebView, context: Context) {}
    #else
    func makeNSView(context: Context) -> WKWebView { webView }
    func updateNSView(_ view: WKWebView, context: Context) {}
    #endif
}

/// Каркас браузера источника: страница, ошибка загрузки, «Готово», назад-вперёд,
/// обновить, свои кнопки в панели и полоса внизу.
struct SourceBrowserScaffold<Tools: View, Bottom: View>: View {
    let browser: SourceBrowserModel
    let fallbackTitle: String
    let errorTitle: String
    let errorHint: String
    let onDone: () -> Void
    @ViewBuilder let tools: () -> Tools
    @ViewBuilder let bottom: () -> Bottom

    var body: some View {
        SourceWebView(webView: browser.webView)
            .ignoresSafeArea(edges: .bottom)
            .overlay {
                if let error = browser.loadError {
                    ContentUnavailableView {
                        Label(errorTitle, systemImage: "wifi.exclamationmark")
                    } description: {
                        Text("\(error)\n\n\(errorHint)")
                    } actions: {
                        Button("Повторить") { browser.retry() }
                    }
                    .background(.background)
                } else if browser.isLoading, browser.title.isEmpty {
                    ProgressView()
                }
            }
            .safeAreaInset(edge: .bottom) {
                bottom()
                    .padding(12)
                    .background(.bar)
            }
            .navigationTitle(browser.title.isEmpty ? fallbackTitle : browser.title)
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Готово", action: onDone)
                }
                ToolbarItemGroup(placement: .primaryAction) {
                    tools()
                    Button { browser.webView.goBack() } label: { Image(systemName: "chevron.left") }
                        .disabled(!browser.canGoBack)
                        .accessibilityLabel("Назад")
                    Button { browser.webView.goForward() } label: { Image(systemName: "chevron.right") }
                        .disabled(!browser.canGoForward)
                        .accessibilityLabel("Вперёд")
                    Button { browser.retry() } label: { Image(systemName: "arrow.clockwise") }
                        .accessibilityLabel("Обновить")
                }
            }
    }
}
