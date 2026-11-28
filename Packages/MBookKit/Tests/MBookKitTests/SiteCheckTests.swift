import Foundation
import Testing
@testable import MBookOPDS

/// Сайт для теста: ответ с кодом и телом на путь, запоминает User-Agent.
final class CheckStub: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var routes: [String: (Int, String)] = [:]
    nonisolated(unsafe) static var agents: [String] = []

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.agents.append(request.value(forHTTPHeaderField: "User-Agent") ?? "")
        let (code, body) = Self.routes[request.url?.path ?? ""] ?? (404, "")
        let response = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil,
                                       headerFields: ["Content-Type": "text/html"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@Suite("Проверка «не робот»", .serialized)
struct SiteCheckTests {
    static let cloudflare = """
    <!DOCTYPE html><html><head><title>Just a moment...</title></head>
    <body><script src="/cdn-cgi/challenge-platform/h/b/orchestrate/jsch/v1"></script></body></html>
    """

    @Test("Страница проверки — только ошибка с маркерами, обычная страница — нет")
    func detection() {
        #expect(SiteCheck.isCheck(status: 403, html: Self.cloudflare, redirected: false))
        #expect(SiteCheck.isCheck(status: 503, html: "<html><body>DDoS-Guard</body></html>", redirected: false))
        // Те же слова на нормальной странице с кодом 200 — не проверка.
        #expect(!SiteCheck.isCheck(status: 200, html: Self.cloudflare, redirected: false))
        // Обычная «не найдено» и не-HTML — не проверка.
        #expect(!SiteCheck.isCheck(status: 404, html: "<html><body>Not found</body></html>", redirected: false))
        #expect(!SiteCheck.isCheck(status: 403, html: "Forbidden", redirected: false))
        // Правила знают, что сайт под проверкой, — любая HTML-ошибка.
        #expect(SiteCheck.isCheck(status: 403, html: "<html><body>Nope</body></html>", redirected: false, forced: true))
    }

    @Test("Cookies сайта: домен, поддомены и родитель, но не чужой хост")
    func cookieHosts() throws {
        func cookie(_ domain: String) throws -> HTTPCookie {
            try #require(HTTPCookie(properties: [.domain: domain, .path: "/", .name: "cf_clearance", .value: "x"]))
        }
        #expect(SiteCheck.cookie(try cookie(".example.org"), belongsTo: "books.example.org"))
        #expect(SiteCheck.cookie(try cookie("example.org"), belongsTo: "example.org"))
        #expect(SiteCheck.cookie(try cookie("opds.example.org"), belongsTo: "example.org"))
        #expect(!SiteCheck.cookie(try cookie("badexample.org"), belongsTo: "example.org"))
        #expect(!SiteCheck.cookie(try cookie(".other.net"), belongsTo: "example.org"))
    }

    @Test("Каталог: проверка Cloudflare — своя ошибка, а не «нужен пароль»")
    func catalogCheck() async throws {
        CheckStub.routes = [
            "/opds": (403, Self.cloudflare),
            "/private": (403, "Forbidden"),
        ]
        let client = OPDSClient(protocolClasses: [CheckStub.self])
        let url = URL(string: "https://check.example/opds")!
        await #expect(throws: OPDSError.browserCheck(url)) { try await client.feed(at: url) }
        await #expect(throws: OPDSError.unauthorized) {
            try await client.feed(at: URL(string: "https://check.example/private")!)
        }
        #expect(await !client.passesBrowserCheck(url))
        // Другая ошибка — не проверка: пусть её покажет экран каталога.
        #expect(await client.passesBrowserCheck(URL(string: "https://check.example/missing")!))
    }

    @Test("Каталог ходит с User-Agent браузера, в котором сайт его пропустил")
    func catalogAgent() async throws {
        let defaults = try #require(UserDefaults(suiteName: "site-check-\(UUID().uuidString)"))
        SiteCheck.setUserAgent("Browser/1.0", for: "agent.example", defaults: defaults)
        #expect(SiteCheck.userAgent(for: "AGENT.example", defaults: defaults) == "Browser/1.0")
        #expect(SiteCheck.userAgent(for: "other.example", defaults: defaults) == nil)

        // Клиент читает общее хранилище — пишем туда и убираем за собой.
        let host = "agent-\(UUID().uuidString.prefix(8)).example".lowercased()
        SiteCheck.setUserAgent("Browser/2.0", for: host)
        defer { UserDefaults.standard.removeObject(forKey: "site-check.browser-agent." + host) }
        CheckStub.routes = ["/opds": (200, "<feed xmlns=\"http://www.w3.org/2005/Atom\"><title>T</title></feed>")]
        CheckStub.agents = []
        let client = OPDSClient(protocolClasses: [CheckStub.self])
        _ = try? await client.feed(at: URL(string: "https://\(host)/opds")!)
        _ = try? await client.feed(at: URL(string: "https://plain.example/opds")!)
        #expect(CheckStub.agents.first == "Browser/2.0")
        #expect(CheckStub.agents.last == "MBook/0.1 (iOS; OPDS)")
    }
}
