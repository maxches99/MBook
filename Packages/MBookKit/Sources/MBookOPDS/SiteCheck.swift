import Foundation

/// Проверка «не робот» у любого сайта — источника по правилам, OPDS-каталога.
/// Решать её программа не берётся: сайт пропускает настоящий браузер. Приложение
/// открывает сайт в невидимом встроенном браузере, и если тому хватает своего
/// JavaScript, проверка проходит сама; если сайт просит человека — показывается
/// окно. После этого запросы приложения идут с cookies и User-Agent того же
/// браузера, потому что сайт привязывает пропуск к ним.
public enum SiteCheck {
    /// Страница проверки вместо содержимого: Cloudflare, DDoS-Guard и
    /// самописные проверки со скриптом. `forced` — когда заранее известно, что
    /// сайт под проверкой: тогда ею считается любая HTML-страница с ошибкой.
    public static func isCheck(status: Int, html: String, redirected: Bool, forced: Bool = false) -> Bool {
        // Проверка всегда отвечает ошибкой (403, 503, 404): на обычной странице
        // эти слова могут встретиться в тексте.
        guard !(200..<300).contains(status) else { return false }
        let head = html.prefix(64 * 1024).lowercased()
        guard head.contains("<html") || head.contains("<!doctype html") else { return false }
        if forced { return true }
        let markers = [
            "cf-browser-verification", "challenge-platform", "cf_chl_", "cf-turnstile",
            "ddos-guard", "checking your browser", "just a moment...", "проверка браузера",
        ]
        if markers.contains(where: head.contains) { return true }
        // Короткая страница-ошибка со скриптом, которая после переадресации просит
        // включить JavaScript, — проверка: у настоящей «не найдено» так не бывает.
        let scripted = head.contains("<script") && html.utf8.count < 64 * 1024
        let asksForScript = head.contains("<noscript") && head.contains("javascript")
        return scripted && (asksForScript || (redirected && [403, 429, 503].contains(status)))
    }

    /// Cookie относится к хосту: тот же домен, его поддомен или родитель.
    public static func cookie(_ cookie: HTTPCookie, belongsTo host: String) -> Bool {
        let host = host.lowercased()
        let domain = cookie.domain.lowercased()
        let bare = domain.hasPrefix(".") ? String(domain.dropFirst()) : domain
        return host == bare || host.hasSuffix("." + bare) || bare.hasSuffix("." + host)
    }

    // MARK: - User-Agent пройденной проверки

    private static func agentKey(_ host: String) -> String { "site-check.browser-agent." + host.lowercased() }

    /// User-Agent браузера, в котором сайт пропустил приложение. Хранится по
    /// хосту, переживает перезапуск — как и cookies в хранилище браузера.
    public static func userAgent(for host: String?, defaults: UserDefaults = .standard) -> String? {
        guard let host, !host.isEmpty else { return nil }
        return defaults.string(forKey: agentKey(host))
    }

    public static func setUserAgent(_ agent: String?, for host: String?, defaults: UserDefaults = .standard) {
        guard let host, !host.isEmpty, let agent, !agent.isEmpty else { return }
        defaults.set(agent, forKey: agentKey(host))
    }
}
