import Foundation
import MBookFormatEPUB
import UniformTypeIdentifiers
import WebKit

/// Отдаёт WebKit файлы книги прямо из архива: `mbook-fxl://book/OEBPS/page1.xhtml`.
/// Сеть странице недоступна — только то, что лежит в книге: каждый ответ несёт
/// Content-Security-Policy, и картинка или шрифт по `https` из вёрстки не загрузятся.
public final class FixedLayoutSchemeHandler: NSObject, WKURLSchemeHandler, @unchecked Sendable {
    public static let scheme = "mbook-fxl"
    private let document: EPUBDocument?
    private let files: (@Sendable (String) -> Data?)?

    public init(document: EPUBDocument) {
        self.document = document
        files = nil
    }

    /// Файлы не из EPUB — для проверки самой схемы.
    init(files: @escaping @Sendable (String) -> Data?) {
        document = nil
        self.files = files
    }

    /// Только из книги и встроенное (`data:`); скрипты и запросы — никуда.
    static let contentSecurityPolicy = [
        "default-src \(scheme): data: blob:",
        "style-src \(scheme): data: 'unsafe-inline'",
        "script-src 'none'",
        "connect-src 'none'",
        "form-action 'none'",
    ].joined(separator: "; ")

    /// Настройка WebKit для страницы-макета: файлы — через эту схему, скрипты выключены,
    /// cookies и кэш сайтов не сохраняются.
    @MainActor
    public static func configuration(handler: FixedLayoutSchemeHandler?) -> WKWebViewConfiguration {
        let configuration = WKWebViewConfiguration()
        if let handler { configuration.setURLSchemeHandler(handler, forURLScheme: scheme) }
        // Страницам книги скрипты не нужны для показа; интерактивные книги — не наш случай.
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        configuration.websiteDataStore = .nonPersistent()
        return configuration
    }

    /// Переход внутри книги или нет: ссылку наружу страница-макет не открывает.
    public static func allowsNavigation(to url: URL?) -> Bool {
        guard let url else { return false }
        return url.scheme == scheme || url.scheme == "about" || url.scheme == "data"
    }

    public static func url(for path: String) -> URL? {
        let encoded = path.split(separator: "/").map {
            $0.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? String($0)
        }.joined(separator: "/")
        return URL(string: "\(scheme)://book/\(encoded)")
    }

    static func path(for url: URL) -> String {
        String(url.path.drop { $0 == "/" }).removingPercentEncoding ?? String(url.path.drop { $0 == "/" })
    }

    public func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url else { return }
        let path = Self.path(for: url)
        guard let data = document?.file(at: path) ?? files?(path) else {
            urlSchemeTask.didFailWithError(URLError(.fileDoesNotExist))
            return
        }
        let headers = [
            "Content-Type": Self.mimeType(for: path),
            "Content-Length": String(data.count),
            "Content-Security-Policy": Self.contentSecurityPolicy,
        ]
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)
            ?? URLResponse(url: url, mimeType: Self.mimeType(for: path), expectedContentLength: data.count, textEncodingName: nil)
        urlSchemeTask.didReceive(response)
        urlSchemeTask.didReceive(data)
        urlSchemeTask.didFinish()
    }

    public func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {}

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

/// Страница-макет не уходит из книги: переход по ссылке наружу отменяется. Внешняя ссылка
/// в книге-макете — редкость; открывать браузер по клику на картинку страницы незачем.
@MainActor
public final class FixedLayoutNavigationGuard: NSObject, WKNavigationDelegate {
    override public init() { super.init() }

    public func webView(
        _ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
    ) {
        decisionHandler(FixedLayoutSchemeHandler.allowsNavigation(to: navigationAction.request.url) ? .allow : .cancel)
    }
}
