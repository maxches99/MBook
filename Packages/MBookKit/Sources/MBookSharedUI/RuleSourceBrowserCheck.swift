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
        return all.filter { SiteCheck.cookie($0, belongsTo: host) }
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

extension RuleSourceSession {
    /// Проверка у источника: пропуск — в его собственный клиент.
    @MainActor var gate: SiteCheckGate {
        let session = self
        return SiteCheckGate(
            id: "rule:" + source.id,
            title: source.title,
            userAgent: source.userAgent,
            adopt: { webView, _ in await RuleSourceBrowserSession.adopt(from: webView, into: session) },
            passes: { url in await session.client.passesBrowserCheck(url) }
        )
    }

    /// Запрос к источнику, который сам пробует пройти проверку в фоне.
    @MainActor func run<T>(_ operation: () async throws -> T) async throws -> T {
        try await gate.run(operation)
    }
}

/// Окно проверки источника по правилам.
struct RuleSourceCheckView: View {
    let session: RuleSourceSession
    let start: URL
    let onPassed: () -> Void

    var body: some View {
        SiteCheckView(gate: session.gate, start: start, onPassed: onPassed)
    }
}
