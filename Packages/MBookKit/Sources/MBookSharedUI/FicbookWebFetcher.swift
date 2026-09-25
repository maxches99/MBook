import Foundation
import MBookOPDS
import WebKit

/// Скачивание работы тем же браузером, в котором вы вошли: те же куки, тот же
/// User-Agent, JavaScript выполнен. Обычный сетевой запрос сайт может принять
/// за робота и отдать страницу-заглушку без ссылок.
@MainActor
public final class FicbookWebFetcher: NSObject, WKNavigationDelegate, WKDownloadDelegate {
    public enum FetchError: LocalizedError {
        case noLink(String)
        case notABook
        /// Сайт не отдаёт файлы этому аккаунту: только в приложении фикбука
        /// или с улучшенным аккаунтом. Это решение сайта — обходить его не будем.
        case restricted

        public var errorDescription: String? {
            switch self {
            case .noLink(let title):
                String(localized: "На странице скачивания («\(title)») не нашлось ссылки на EPUB или FB2 — откройте её и нажмите кнопку скачивания сайта.")
            case .notABook:
                String(localized: "Вместо книги пришла страница.")
            case .restricted:
                String(localized: "Фикбук не даёт скачивать работы на сайте с этим аккаунтом — только в своём приложении или с улучшенным аккаунтом. Скачайте работу в приложении «Книга фанфиков» и отправьте файл в MBook через «Поделиться».")
            }
        }
    }

    private let webView: WKWebView
    private var loaded: CheckedContinuation<Void, Error>?
    private var downloaded: CheckedContinuation<URL, Error>?
    private var destination: URL?

    public override init() {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .default()
        webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 844), configuration: configuration)
        super.init()
        webView.navigationDelegate = self
    }

    /// Работа → файл книги во временной папке.
    public func fetch(work: String) async throws -> URL {
        let page = Ficbook.downloadPage(work)
        try await load(page)
        // Дать скриптам страницы дорисовать ссылки.
        try? await Task.sleep(for: .milliseconds(600))
        var html = (try? await webView.evaluateJavaScript("document.documentElement.outerHTML")) as? String ?? ""
        let text = ((try? await webView.evaluateJavaScript("document.body.innerText")) as? String ?? "").lowercased()
        if Self.isRestricted(text) { throw FetchError.restricted }
        var base = webView.url ?? page
        for _ in 0..<2 {
            let candidates = LinkImporter.candidates(inHTML: html, base: base)
            guard let pick = candidates.first(where: { $0.format == .epub }) ?? candidates.first else {
                throw FetchError.noLink(webView.title ?? page.absoluteString)
            }
            let file = try await download(pick.url)
            if Self.isBook(file) { return file }
            // Пришла страница — ещё один шаг: ссылка на файл, бывает, лежит глубже.
            html = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
            base = pick.url
            try? FileManager.default.removeItem(at: file.deletingLastPathComponent())
        }
        throw FetchError.notABook
    }

    /// Заглушка сайта «Скачивание работ недоступно на сайте… улучшите аккаунт».
    static func isRestricted(_ text: String) -> Bool {
        text.contains("скачивание работ недоступно") || (text.contains("недоступно на сайте") && text.contains("улучшите аккаунт"))
    }

    static func isBook(_ file: URL) -> Bool {
        guard let data = try? Data(contentsOf: file, options: .mappedIfSafe) else { return false }
        let head = [UInt8](data.prefix(4))
        if head.starts(with: [0x50, 0x4B]) { return true }
        return String(decoding: data.prefix(1024), as: UTF8.self).lowercased().contains("<fictionbook")
    }

    // MARK: - Загрузка страницы

    private func load(_ url: URL) async throws {
        try await withCheckedThrowingContinuation { continuation in
            loaded = continuation
            webView.load(URLRequest(url: url))
        }
    }

    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        loaded?.resume()
        loaded = nil
    }

    public func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        loaded?.resume(throwing: error)
        loaded = nil
    }

    public func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        loaded?.resume(throwing: error)
        loaded = nil
    }

    // MARK: - Скачивание файла

    private func download(_ url: URL) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            downloaded = continuation
            webView.startDownload(using: URLRequest(url: url)) { download in
                download.delegate = self
            }
        }
    }

    public func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String) async -> URL? {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ficbook-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(suggestedFilename.isEmpty ? "book" : suggestedFilename)
        destination = url
        return url
    }

    public func downloadDidFinish(_ download: WKDownload) {
        if let destination { downloaded?.resume(returning: destination) }
        downloaded = nil
        destination = nil
    }

    public func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        downloaded?.resume(throwing: error)
        downloaded = nil
        destination = nil
    }
}
