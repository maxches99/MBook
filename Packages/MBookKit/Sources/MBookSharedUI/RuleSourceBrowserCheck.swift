import MBookOPDS
import SwiftUI
import WebKit

/// Проверка «не робот» у источника по правилам. Её проходит встроенный браузер —
/// вы в видимом окне, как на самом сайте; приложение потом берёт cookies и
/// User-Agent этого браузера для своих запросов. Cookies живут в хранилище
/// браузера по умолчанию, поэтому переживают перезапуск, пока их не сбросит сайт.
@MainActor
enum RuleSourceBrowserSession {
    private static func agentKey(_ source: RuleSource) -> String { "rule-source.browser-agent." + source.id }

    /// Cookies сайта источника из браузера.
    static func cookies(for source: RuleSource) async -> [HTTPCookie] {
        guard let host = source.baseURL.host()?.lowercased() else { return [] }
        let all = await WKWebsiteDataStore.default().httpCookieStore.allCookies()
        return all.filter { cookie in
            let domain = cookie.domain.lowercased()
            let bare = domain.hasPrefix(".") ? String(domain.dropFirst()) : domain
            return host == bare || host.hasSuffix("." + bare) || bare.hasSuffix("." + host)
        }
    }

    /// Сессия прошлой проверки — в клиент только что открытого источника.
    static func restore(_ session: RuleSourceSession) async {
        let agent = UserDefaults.standard.string(forKey: agentKey(session.source))
        guard agent != nil || session.source.browserCheck == true else { return }
        await session.client.adoptBrowserSession(cookies: cookies(for: session.source), userAgent: agent)
    }

    /// Сессия из браузера — в клиент; User-Agent запоминается для следующих запусков.
    static func adopt(from webView: WKWebView, into session: RuleSourceSession) async {
        let agent = (try? await webView.evaluateJavaScript("navigator.userAgent")) as? String
        if session.source.userAgent == nil, let agent {
            UserDefaults.standard.set(agent, forKey: agentKey(session.source))
        }
        await session.client.adoptBrowserSession(
            cookies: cookies(for: session.source),
            userAgent: session.source.userAgent == nil ? agent : nil
        )
    }
}

/// Окно проверки: сайт с адреса, где она встретилась. Как только приложение
/// пропускают без проверки, окно закрывается само.
struct RuleSourceCheckView: View {
    let session: RuleSourceSession
    let start: URL
    let onPassed: () -> Void

    @State private var browser: SourceBrowserModel
    @State private var isProbing = false
    @State private var needsProbe = false
    @Environment(\.dismiss) private var dismiss

    init(session: RuleSourceSession, start: URL, onPassed: @escaping () -> Void) {
        self.session = session
        self.start = start
        self.onPassed = onPassed
        _browser = State(wrappedValue: SourceBrowserModel(
            home: start, fileTypes: [], folderPrefix: "rule-source", userAgent: session.source.userAgent
        ))
    }

    var body: some View {
        NavigationStack {
            SourceBrowserScaffold(
                browser: browser,
                fallbackTitle: session.source.title,
                errorTitle: String(localized: "Сайт не открылся"),
                errorHint: String(localized: "Если сайт недоступен из вашей сети, откройте его так же, как в браузере, — например, через VPN."),
                onDone: {
                    Task {
                        await RuleSourceBrowserSession.adopt(from: browser.webView, into: session)
                        onPassed()
                        dismiss()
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
            await RuleSourceBrowserSession.adopt(from: browser.webView, into: session)
            if await session.client.passesBrowserCheck(start) {
                onPassed()
                dismiss()
                return
            }
        } while needsProbe
    }
}
