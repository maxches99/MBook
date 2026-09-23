import Foundation
import MBookFormatEPUB
import UniformTypeIdentifiers
import WebKit

/// Отдаёт WebKit файлы книги прямо из архива: `mbook-fxl://book/OEBPS/page1.xhtml`.
/// Сеть странице недоступна — только то, что лежит в книге.
public final class FixedLayoutSchemeHandler: NSObject, WKURLSchemeHandler, @unchecked Sendable {
    public static let scheme = "mbook-fxl"
    private let document: EPUBDocument

    public init(document: EPUBDocument) {
        self.document = document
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
        guard let data = document.file(at: path) else {
            urlSchemeTask.didFailWithError(URLError(.fileDoesNotExist))
            return
        }
        let response = URLResponse(url: url, mimeType: Self.mimeType(for: path), expectedContentLength: data.count, textEncodingName: nil)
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
