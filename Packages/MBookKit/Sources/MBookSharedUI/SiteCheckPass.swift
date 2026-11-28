import MBookOPDS
import SwiftUI
import WebKit

/// Сайт, который может спросить «не робот?», с точки зрения приложения: как
/// перенести пропуск из браузера в свой клиент и как спросить, пускают ли уже.
/// Один на источник или каталог — так фоновые попытки не идут параллельно.
@MainActor
struct SiteCheckGate {
    let id: String
    let title: String
    /// User-Agent, заданный правилами источника: браузер ходит под ним же.
    let userAgent: String?
    /// Cookies и User-Agent браузера — в клиент приложения. Второй аргумент —
    /// адрес, где встретилась проверка.
    let adopt: @MainActor (WKWebView, URL) async -> Void
    /// Пускает ли сайт клиента приложения на этот адрес.
    let passes: @MainActor (URL) async -> Bool

    /// Запрос с проверкой. Попалась — невидимый браузер открывает сайт сам, и
    /// запрос повторяется. Если сайт просит человека, ошибка уходит дальше, и
    /// экран показывает окно проверки (`siteCheckURL`).
    func run<T>(_ operation: () async throws -> T) async throws -> T {
        do {
            return try await operation()
        } catch {
            guard let start = siteCheckURL(error), await HiddenSiteCheck.pass(self, from: start) else { throw error }
            return try await operation()
        }
    }
}

/// Адрес, с которого начинать проверку, если ошибка — она.
func siteCheckURL(_ error: Error) -> URL? {
    if case RuleSourceClient.Failure.browserCheck(let url) = error { return url }
    if case OPDSError.browserCheck(let url) = error { return url }
    return nil
}

/// Адрес проверки для листа — `Identifiable`.
struct BrowserCheckTarget: Identifiable {
    let url: URL
    var id: URL { url }
}

// MARK: - Невидимый браузер

/// Проверка без окна: сайт открывается во встроенном браузере за кадром — с
/// тем же хранилищем cookies, что и видимый. Многие проверки («Just a
/// moment…», DDoS-Guard) пропускают браузер, которому хватило своего
/// JavaScript; после каждой загруженной страницы приложение спрашивает сайт,
/// пускает ли оно его теперь. Галочек за человека браузер не ставит: если
/// за отведённое время не пустили, решать проверку будет человек в окне.
@MainActor
final class HiddenSiteCheck: NSObject, WKNavigationDelegate {
    private static var running: [String: Task<Bool, Never>] = [:]
    private static var lastFailure: [String: ContinuousClock.Instant] = [:]
    /// Не вышло — пару минут сразу показываем окно, не мучая сайт снова.
    static let failureCooldown: Duration = .seconds(120)

    /// `true` — сайт пускает клиента приложения. Одновременные вызовы для
    /// одного сайта ждут одну попытку.
    static func pass(_ gate: SiteCheckGate, from start: URL, timeout: Duration = .seconds(15)) async -> Bool {
        if let task = running[gate.id] { return await task.value }
        if let failed = lastFailure[gate.id], ContinuousClock.now - failed < failureCooldown { return false }
        let task = Task { await HiddenSiteCheck(gate: gate).run(from: start, timeout: timeout) }
        running[gate.id] = task
        let passed = await task.value
        running[gate.id] = nil
        lastFailure[gate.id] = passed ? nil : .now
        return passed
    }

    /// Окно проверки пройдено человеком — фоновые попытки снова разрешены.
    static func forgetFailure(_ gate: SiteCheckGate) { lastFailure[gate.id] = nil }

    private let gate: SiteCheckGate
    private let webView: WKWebView
    private var loadedPages = 0

    private init(gate: SiteCheckGate) {
        self.gate = gate
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .default()
        webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 844), configuration: configuration)
        webView.customUserAgent = gate.userAgent
        super.init()
        webView.navigationDelegate = self
    }

    private func run(from start: URL, timeout: Duration) async -> Bool {
        webView.load(URLRequest(url: start))
        defer { webView.stopLoading() }
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        var probed = 0
        var lastProbe = clock.now
        while clock.now < deadline, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(400))
            // Спрашиваем после каждой новой страницы (проверка обычно сама
            // перезагружается) и изредка между ними.
            guard loadedPages > 0, loadedPages != probed || clock.now - lastProbe > .seconds(3) else { continue }
            probed = loadedPages
            lastProbe = clock.now
            await gate.adopt(webView, start)
            if await gate.passes(start) { return true }
        }
        return false
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { loadedPages += 1 }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { loadedPages += 1 }
}

// MARK: - Окно проверки

/// Окно проверки: сайт с адреса, где она встретилась. Как только приложение
/// пропускают без проверки, окно закрывается само.
struct SiteCheckView: View {
    let gate: SiteCheckGate
    let start: URL
    let onPassed: () -> Void

    @State private var browser: SourceBrowserModel
    @State private var isProbing = false
    @State private var needsProbe = false
    @Environment(\.dismiss) private var dismiss

    init(gate: SiteCheckGate, start: URL, onPassed: @escaping () -> Void) {
        self.gate = gate
        self.start = start
        self.onPassed = onPassed
        _browser = State(wrappedValue: SourceBrowserModel(
            home: start, fileTypes: [], folderPrefix: "site-check", userAgent: gate.userAgent
        ))
    }

    var body: some View {
        NavigationStack {
            SourceBrowserScaffold(
                browser: browser,
                fallbackTitle: gate.title,
                errorTitle: String(localized: "Сайт не открылся"),
                errorHint: String(localized: "Если сайт недоступен из вашей сети, откройте его так же, как в браузере, — например, через VPN."),
                onDone: {
                    Task {
                        await gate.adopt(browser.webView, start)
                        passed()
                    }
                },
                tools: { EmptyView() },
                bottom: {
                    HStack(spacing: 8) {
                        if isProbing { ProgressView().controlSize(.small) }
                        Text("Сайт проверяет, что вы не робот. Дождитесь, пока откроется его страница, — если попросят, нажмите на проверку. Окно закроется само.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                    }
                }
            )
            .onAppear {
                browser.onPageLoaded = { await probe() }
            }
        }
        #if os(macOS)
        .frame(minWidth: 800, minHeight: 600)
        #endif
    }

    private func passed() {
        HiddenSiteCheck.forgetFailure(gate)
        onPassed()
        dismiss()
    }

    /// Каждая загруженная страница — повод спросить сайт от имени приложения:
    /// пускает ли уже. Загрузки во время проверки не теряются — повторяем после.
    private func probe() async {
        guard !isProbing else {
            needsProbe = true
            return
        }
        isProbing = true
        defer { isProbing = false }
        repeat {
            needsProbe = false
            await gate.adopt(browser.webView, start)
            if await gate.passes(start) {
                passed()
                return
            }
        } while needsProbe
    }
}

// MARK: - OPDS-каталоги

/// Пропуск каталога: cookies сайта — в общее хранилище, которым пользуются все
/// клиенты каталогов, User-Agent — по хосту (`SiteCheck.userAgent`).
@MainActor
enum CatalogBrowserSession {
    static func adopt(from webView: WKWebView, at url: URL) async {
        guard let host = url.host() else { return }
        let agent = (try? await webView.evaluateJavaScript("navigator.userAgent")) as? String
        SiteCheck.setUserAgent(agent, for: host)
        let cookies = await WKWebsiteDataStore.default().httpCookieStore.allCookies()
        for cookie in cookies where SiteCheck.cookie(cookie, belongsTo: host) {
            HTTPCookieStorage.shared.setCookie(cookie)
        }
    }
}

extension CatalogSession {
    @MainActor var gate: SiteCheckGate {
        let client = client
        return SiteCheckGate(
            id: "opds:" + catalog.id.uuidString,
            title: catalog.title,
            userAgent: nil,
            adopt: { webView, url in await CatalogBrowserSession.adopt(from: webView, at: url) },
            passes: { url in await client.passesBrowserCheck(url) }
        )
    }
}

/// Приложение на экране: только тогда невидимому браузеру есть смысл
/// работать — в фоне система его останавливает.
@MainActor
enum AppActivity {
    static var isForeground: Bool {
        #if os(iOS)
        UIApplication.shared.applicationState == .active
        #else
        true
        #endif
    }
}
