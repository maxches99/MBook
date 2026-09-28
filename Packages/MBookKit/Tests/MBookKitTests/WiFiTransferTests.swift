import Foundation
import Testing
@testable import MBookTransfer

@Suite("Передача по Wi-Fi")
struct WiFiTransferTests {
    // MARK: - Заголовки HTTP

    @Test("Начало запроса: метод, путь из %XX, запрос, заголовки, смещение тела")
    func parseHead() throws {
        let raw = "PUT /upload?name=%D0%92%D0%BE%D0%B9%D0%BD%D0%B0+%D0%B8+%D0%BC%D0%B8%D1%80.fb2&t=abc HTTP/1.1\r\n"
            + "Host: 192.168.1.5:8421\r\nContent-Length: 5\r\nCookie: a=1; mbook_session=xyz\r\n"
            + "Accept-Language: en-US,en;q=0.9,ru;q=0.95\r\nExpect: 100-continue\r\n\r\nhello"
        let (head, offset) = try #require(try HTTPHeadParser.parse(Data(raw.utf8)))
        #expect(head.method == "PUT")
        #expect(head.path == "/upload")
        #expect(head.query["name"] == "Война и мир.fb2")
        #expect(head.query["t"] == "abc")
        #expect(head.contentLength == 5)
        #expect(head.cookies["mbook_session"] == "xyz")
        #expect(head.expectsContinue)
        #expect(head.preferredLanguages == ["en-us", "ru", "en"])
        #expect(String(decoding: Data(raw.utf8).dropFirst(offset), as: UTF8.self) == "hello")
    }

    @Test("Неполные заголовки ждут, мусор и перебор отвергаются")
    func headErrors() throws {
        #expect(try HTTPHeadParser.parse(Data("GET / HTTP/1.1\r\nHost: x\r\n".utf8)) == nil)
        #expect(throws: HTTPParseError.malformed) { try HTTPHeadParser.parse(Data("GET  / HTTP/1.1\r\n\r\n".utf8)) }
        #expect(throws: HTTPParseError.malformed) { try HTTPHeadParser.parse(Data("get / HTTP/1.1\r\n\r\n".utf8)) }
        #expect(throws: HTTPParseError.malformed) { try HTTPHeadParser.parse(Data("GET http://evil/ HTTP/1.1\r\n\r\n".utf8)) }
        #expect(throws: HTTPParseError.unsupportedVersion) { try HTTPHeadParser.parse(Data("GET / HTTP/2\r\n\r\n".utf8)) }
        #expect(throws: HTTPParseError.malformed) { try HTTPHeadParser.parse(Data("GET / HTTP/1.1\r\nX: a\r\n folded\r\n\r\n".utf8)) }
        #expect(throws: HTTPParseError.badContentLength) {
            try HTTPHeadParser.parse(Data("PUT / HTTP/1.1\r\nContent-Length: 5\r\nContent-Length: 6\r\n\r\n".utf8))
        }
        #expect(throws: HTTPParseError.badContentLength) { try HTTPHeadParser.parse(Data("PUT / HTTP/1.1\r\nContent-Length: -1\r\n\r\n".utf8)) }
        let huge = "GET / HTTP/1.1\r\nX: " + String(repeating: "a", count: HTTPHeadParser.maxHeadSize + 10)
        #expect(throws: HTTPParseError.headTooLarge) { try HTTPHeadParser.parse(Data(huge.utf8)) }
        let chunked = try #require(try HTTPHeadParser.parse(Data("PUT / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n".utf8)))
        #expect(chunked.head.isChunked)
    }

    @Test("Ответ: перевод строки в значении заголовка не проходит")
    func responseHeaderInjection() {
        let response = HTTPResponse(status: 200, headers: [("X-Name", "a\r\nSet-Cookie: evil=1")])
        let text = String(decoding: response.serialized, as: UTF8.self)
        #expect(!text.contains("\r\nSet-Cookie: evil"))
        #expect(text.hasPrefix("HTTP/1.1 200 OK\r\n"))
    }

    // MARK: - multipart

    private func multipartBody(boundary: String, files: [(String, Data)]) -> Data {
        var body = Data("preamble\r\n".utf8)
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"note\"\r\n\r\nпривет\r\n".utf8))
        for (name, data) in files {
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(name)\"\r\nContent-Type: application/octet-stream\r\n\r\n".utf8))
            body.append(data)
            body.append(Data("\r\n".utf8))
        }
        body.append(Data("--\(boundary)--\r\nepilogue".utf8))
        return body
    }

    private func collect(_ body: Data, boundary: String, chunk: Int) throws -> [(String?, String?, Data)] {
        var parser = MultipartParser(boundary: boundary)
        var parts: [(String?, String?, Data)] = []
        var index = 0
        while index < body.count {
            let piece = body.subdata(in: index..<min(body.count, index + chunk))
            for event in try parser.feed(piece) {
                switch event {
                case .begin(let head): parts.append((head.name, head.filename, Data()))
                case .data(let data): parts[parts.count - 1].2.append(data)
                case .end: break
                }
            }
            index += chunk
        }
        try parser.finish()
        return parts
    }

    @Test("multipart: части при любой нарезке, похожее на границу внутри файла", arguments: [1, 3, 7, 64, 100_000])
    func multipart(chunk: Int) throws {
        let boundary = "----WebKitFormBoundaryAbc123"
        // Внутри файла — почти граница: «--» и перевод строки, но не целиком.
        let book = Data("<FictionBook>\r\n------WebKitFormBoundaryAbc12 почти\r\n--\r\n</FictionBook>".utf8) + Data((0..<300).map { UInt8($0 % 256) })
        let second = Data("второй".utf8)
        let body = multipartBody(boundary: boundary, files: [("Война и мир.fb2", book), ("b.txt", second)])
        let parts = try collect(body, boundary: boundary, chunk: chunk)
        #expect(parts.count == 3)
        #expect(parts[0].0 == "note" && parts[0].1 == nil)
        #expect(String(decoding: parts[0].2, as: UTF8.self) == "привет")
        #expect(parts[1].1 == "Война и мир.fb2")
        #expect(parts[1].2 == book)
        #expect(parts[2].1 == "b.txt")
        #expect(parts[2].2 == second)
    }

    @Test("multipart: граница из Content-Type, filename*, обрыв и мусор")
    func multipartEdges() throws {
        #expect(MultipartParser.boundary(fromContentType: "multipart/form-data; boundary=\"a b\"") == "a b")
        #expect(MultipartParser.boundary(fromContentType: "multipart/form-data; charset=utf-8; boundary=xyz") == "xyz")
        #expect(MultipartParser.boundary(fromContentType: "application/json") == nil)
        #expect(MultipartParser.boundary(fromContentType: "multipart/form-data; boundary=" + String(repeating: "x", count: 71)) == nil)

        let head = MultipartPartHead(headers: ["content-disposition": "form-data; name=\"file\"; filename=\"x.epub\"; filename*=UTF-8''%D0%9A%D0%BD%D0%B8%D0%B3%D0%B0.epub"])
        #expect(head.filename == "Книга.epub")
        let quoted = MultipartPartHead(headers: ["content-disposition": "form-data; name=\"file\"; filename=\"a%22b\\\"c.txt\""])
        #expect(quoted.filename == "a\"b\"c.txt")

        var truncated = MultipartParser(boundary: "b")
        _ = try truncated.feed(Data("--b\r\nContent-Disposition: form-data; name=\"f\"; filename=\"a.txt\"\r\n\r\nполфайла".utf8))
        #expect(throws: MultipartError.truncated) { try truncated.finish() }

        var garbage = MultipartParser(boundary: "b")
        #expect(throws: MultipartError.malformed) { _ = try garbage.feed(Data("--bXX".utf8)) }

        var endless = MultipartParser(boundary: "b")
        #expect(throws: MultipartError.headersTooLarge) {
            _ = try endless.feed(Data(("--b\r\nX: " + String(repeating: "a", count: MultipartParser.maxPartHeadersSize + 1)).utf8))
        }
    }

    // MARK: - Безопасность

    @Test("Имя файла: без путей, скрытых файлов и управляющих символов")
    func safeNames() {
        #expect(TransferSecurity.safeFileName("../../etc/passwd") == "passwd")
        #expect(TransferSecurity.safeFileName("..") == nil)
        #expect(TransferSecurity.safeFileName("/") == nil)
        #expect(TransferSecurity.safeFileName("C:\\Users\\max\\Книги\\Война и мир.fb2") == "Война и мир.fb2")
        #expect(TransferSecurity.safeFileName(".hidden.epub") == "hidden.epub")
        #expect(TransferSecurity.safeFileName("a\u{0}b\nc.epub") == "abc.epub")
        #expect(TransferSecurity.safeFileName("evil\u{202E}bupe.exe") == "evilbupe.exe")
        #expect(TransferSecurity.safeFileName("x:y.txt") == "x_y.txt")
        let long = String(repeating: "я", count: 300) + ".fb2.zip"
        let cut = TransferSecurity.safeFileName(long)
        #expect(cut?.hasSuffix(".fb2.zip") == true)
        #expect((cut?.utf8.count ?? 999) <= 200)

        #expect(TransferSecurity.isAcceptedBook("Книга.epub"))
        #expect(TransferSecurity.isAcceptedBook("book.fb2.zip"))
        #expect(TransferSecurity.isAcceptedBook("audio.m4b"))
        #expect(TransferSecurity.isAcceptedBook("pack.zip"))
        #expect(!TransferSecurity.isAcceptedBook("passwd"))
        #expect(!TransferSecurity.isAcceptedBook("script.sh"))

        let folder = URL(fileURLWithPath: "/tmp/upload/abc")
        #expect(TransferSecurity.isInside(folder.appendingPathComponent("a.epub"), directory: folder))
        #expect(!TransferSecurity.isInside(folder.appendingPathComponent("../x.epub"), directory: folder))
        #expect(!TransferSecurity.isInside(URL(fileURLWithPath: "/tmp/upload/abcd/x.epub"), directory: folder))
    }

    @Test("Только домашняя сеть: частные адреса, link-local, свой телефон")
    func localAddresses() {
        for address in ["192.168.1.10", "10.0.0.2", "172.16.5.4", "172.31.255.1", "169.254.3.3", "127.0.0.1",
                        "::1", "fe80::1%en0", "fd12:3456::1", "::ffff:192.168.0.7"] {
            #expect(TransferSecurity.isLocal(address), "\(address)")
        }
        for address in ["8.8.8.8", "172.32.0.1", "100.64.1.1", "2001:4860::8888", "::ffff:8.8.8.8", "localhost", "evil.com"] {
            #expect(!TransferSecurity.isLocal(address), "\(address)")
        }
    }

    @Test("Код: шесть цифр, пять неверных — новый; сессия и ключ ссылки")
    func access() throws {
        #expect(TransferSecurity.makePIN().count == 6)
        #expect(TransferSecurity.makePIN().allSatisfy { $0.isNumber })
        #expect(TransferSecurity.makeToken().count == 32)
        #expect(TransferSecurity.constantTimeEquals("123456", "123456"))
        #expect(!TransferSecurity.constantTimeEquals("123456", "1234567"))
        #expect(!TransferSecurity.constantTimeEquals("123456", "123457"))

        var access = TransferAccess(pin: "123456", linkToken: "token")
        #expect(access.login(pin: "000000") == .wrong(attemptsLeft: 4))
        guard case .success(let session) = access.login(pin: "123 456") else { Issue.record("код с пробелом"); return }
        #expect(access.failedAttempts == 0)
        let authorized = try #require(try HTTPHeadParser.parse(Data("GET /api/books HTTP/1.1\r\nCookie: mbook_session=\(session)\r\n\r\n".utf8))).head
        #expect(access.isAuthorized(authorized))
        let stranger = try #require(try HTTPHeadParser.parse(Data("GET /api/books HTTP/1.1\r\nCookie: mbook_session=guess\r\n\r\n".utf8))).head
        #expect(!access.isAuthorized(stranger))
        let viaLink = try #require(try HTTPHeadParser.parse(Data("GET /api/books?t=token HTTP/1.1\r\n\r\n".utf8))).head
        #expect(access.isAuthorized(viaLink))
        #expect(access.login(linkToken: "wrong") == nil)
        #expect(access.login(linkToken: "token") != nil)

        for _ in 0..<4 { _ = access.login(pin: "999999") }
        #expect(access.login(pin: "999999") == .pinChanged)
        #expect(access.login(pin: "123456") != .success(session: session))
    }

    @Test("Язык страницы по Accept-Language")
    func language() throws {
        func head(_ value: String) throws -> HTTPRequestHead {
            try #require(try HTTPHeadParser.parse(Data("GET / HTTP/1.1\r\nAccept-Language: \(value)\r\n\r\n".utf8))).head
        }
        #expect(try TransferPage.language(for: head("ru-RU,ru;q=0.9,en;q=0.8")) == .ru)
        #expect(try TransferPage.language(for: head("en-GB,en;q=0.9")) == .en)
        #expect(try TransferPage.language(for: head("de-DE,de;q=0.9,ru;q=0.5")) == .ru)
        #expect(try TransferPage.language(for: head("de-DE")) == .en)
        #expect(TransferPage.main(.en, maxFileSize: 10).contains("Drop book files here"))
        // Строки уходят в <script> JSON-ом без «<»: название не закроет тег раньше времени.
        let page = TransferPage.main(.ru, maxFileSize: 10)
        let json = try #require(page.components(separatedBy: "const T = ").last?.components(separatedBy: ";\n").first)
        #expect(!json.contains("<"))
        #expect(page.components(separatedBy: "</script>").count == 2)
    }

    // MARK: - Сервер целиком

    /// Настоящий сервер на петлевом адресе и URLSession вместо браузера.
    @Test("Сервер: вход по коду, загрузка PUT и multipart, список и скачивание")
    func server() async throws {
        let received = ReceivedFiles()
        let bookID = UUID()
        let stored = FileManager.default.temporaryDirectory.appendingPathComponent("wifi-book-\(UUID().uuidString).epub")
        try Data("содержимое книги".utf8).write(to: stored)
        defer { try? FileManager.default.removeItem(at: stored) }
        let library = TransferLibrary(
            books: { [TransferBook(id: bookID, title: "Книга", authors: "Автор", format: "epub", size: 31, downloadable: true)] },
            file: { id in id == bookID ? TransferFile(url: stored, name: "Автор — Книга.epub") : nil },
            importFile: { url in
                let data = (try? Data(contentsOf: url)) ?? Data()
                await received.add(url.lastPathComponent, data)
                return url.lastPathComponent.hasPrefix("bad") ? .failed(message: "битый файл") : .imported(title: url.deletingPathExtension().lastPathComponent)
            }
        )
        var configuration = WiFiTransferServer.Configuration()
        configuration.port = 0
        configuration.advertises = false
        configuration.maxFileSize = 1 << 20
        configuration.uploadDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("wifi-\(UUID().uuidString)")
        let server = WiFiTransferServer(library: library, configuration: configuration, access: TransferAccess(pin: "246810", linkToken: "linktoken"))
        let port = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<UInt16, Error>) in
            let once = OnceFlag()
            server.start { state in
                switch state {
                case .running(let port): if once.claim() { continuation.resume(returning: port) }
                case .failed(let message): if once.claim() { continuation.resume(throwing: TestError(message)) }
                default: break
                }
            }
        }
        defer { server.stop() }
        let base = "http://127.0.0.1:\(port)"
        let sessionConfiguration = URLSessionConfiguration.ephemeral
        sessionConfiguration.timeoutIntervalForRequest = 10
        let session = URLSession(configuration: sessionConfiguration)

        // Без входа — страница кода и 401 у API.
        let (loginPage, _) = try await session.data(from: URL(string: base + "/")!)
        #expect(String(decoding: loginPage, as: UTF8.self).contains("name=\"pin\""))
        let (_, denied) = try await session.data(from: URL(string: base + "/api/books")!)
        #expect((denied as? HTTPURLResponse)?.statusCode == 401)
        var anonymousPut = URLRequest(url: URL(string: base + "/upload?name=a.txt")!)
        anonymousPut.httpMethod = "PUT"
        let (_, anonymous) = try await session.upload(for: anonymousPut, from: Data("x".utf8))
        #expect((anonymous as? HTTPURLResponse)?.statusCode == 401)

        // Неверный код, потом верный — кука сессии.
        var wrong = URLRequest(url: URL(string: base + "/login")!)
        wrong.httpMethod = "POST"
        wrong.httpBody = Data("pin=111111".utf8)
        let (wrongPage, _) = try await session.data(for: wrong)
        #expect(String(decoding: wrongPage, as: UTF8.self).contains("4"))
        var login = wrong
        login.httpBody = Data("pin=246810".utf8)
        let (mainPage, _) = try await session.data(for: login)
        #expect(String(decoding: mainPage, as: UTF8.self).contains("/api/books"))

        // PUT: файл целиком доходит до импорта под своим именем.
        let payload = Data((0..<200_000).map { UInt8($0 % 251) })
        var put = URLRequest(url: URL(string: base + "/upload?name=" + "Война и мир.txt".addingPercentEncoding(withAllowedCharacters: .alphanumerics)!)!)
        put.httpMethod = "PUT"
        let (putBody, putResponse) = try await session.upload(for: put, from: payload)
        #expect((putResponse as? HTTPURLResponse)?.statusCode == 200)
        #expect(String(decoding: putBody, as: UTF8.self).contains("\"status\":\"imported\""))
        #expect(await received.data(for: "Война и мир.txt") == payload)

        // Путь в имени отбрасывается, не книга — 415, больше лимита — 413.
        var traversal = URLRequest(url: URL(string: base + "/upload?name=..%2F..%2Fevil.txt")!)
        traversal.httpMethod = "PUT"
        _ = try await session.upload(for: traversal, from: Data("x".utf8))
        #expect(await received.data(for: "evil.txt") == Data("x".utf8))
        var notBook = URLRequest(url: URL(string: base + "/upload?name=run.sh")!)
        notBook.httpMethod = "PUT"
        let (_, notBookResponse) = try await session.upload(for: notBook, from: Data("x".utf8))
        #expect((notBookResponse as? HTTPURLResponse)?.statusCode == 415)
        var tooBig = URLRequest(url: URL(string: base + "/upload?name=big.txt")!)
        tooBig.httpMethod = "PUT"
        let bigResult = try? await session.upload(for: tooBig, from: Data(count: (1 << 20) + 1))
        #expect((bigResult?.1 as? HTTPURLResponse)?.statusCode ?? 413 == 413)
        #expect(await received.data(for: "big.txt") == nil)

        // Ошибка импорта — 422 с сообщением.
        var bad = URLRequest(url: URL(string: base + "/upload?name=bad.epub")!)
        bad.httpMethod = "PUT"
        let (badBody, badResponse) = try await session.upload(for: bad, from: Data("x".utf8))
        #expect((badResponse as? HTTPURLResponse)?.statusCode == 422)
        #expect(String(decoding: badBody, as: UTF8.self).contains("битый файл"))

        // multipart, как у curl -F.
        let boundary = "XyZ"
        var form = URLRequest(url: URL(string: base + "/upload")!)
        form.httpMethod = "POST"
        form.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        let body = multipartBody(boundary: boundary, files: [("one.fb2", Data("первая".utf8)), ("two.txt", Data("вторая".utf8))])
        let (formBody, _) = try await session.upload(for: form, from: body)
        #expect(String(decoding: formBody, as: UTF8.self).contains("one.fb2"))
        #expect(await received.data(for: "one.fb2") == Data("первая".utf8))
        #expect(await received.data(for: "two.txt") == Data("вторая".utf8))

        // Список и скачивание исходного файла.
        let (list, _) = try await session.data(from: URL(string: base + "/api/books")!)
        let books = try JSONDecoder().decode([TransferBook].self, from: list)
        #expect(books.map(\.title) == ["Книга"])
        let (file, fileResponse) = try await session.data(from: URL(string: base + "/books/\(bookID)/file")!)
        #expect(file == Data("содержимое книги".utf8))
        #expect((fileResponse as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Disposition")?.contains("filename*=UTF-8''") == true)
        let (_, missing) = try await session.data(from: URL(string: base + "/books/\(UUID())/file")!)
        #expect((missing as? HTTPURLResponse)?.statusCode == 404)

        // Временные файлы убраны.
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: configuration.uploadDirectory.path)) ?? []
        #expect(leftovers.isEmpty)
    }

    @Test("Ссылка из QR-кода пускает без кода")
    func linkLogin() async throws {
        var configuration = WiFiTransferServer.Configuration()
        configuration.port = 0
        configuration.advertises = false
        configuration.uploadDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("wifi-\(UUID().uuidString)")
        let server = WiFiTransferServer(
            library: TransferLibrary(books: { [] }, file: { _ in nil }, importFile: { _ in .failed(message: "") }),
            configuration: configuration, access: TransferAccess(pin: "111111", linkToken: "qr")
        )
        let port = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<UInt16, Error>) in
            let once = OnceFlag()
            server.start { state in
                if case .running(let port) = state, once.claim() { continuation.resume(returning: port) }
                if case .failed(let message) = state, once.claim() { continuation.resume(throwing: TestError(message)) }
            }
        }
        defer { server.stop() }
        let session = URLSession(configuration: .ephemeral)
        let (page, _) = try await session.data(from: URL(string: "http://127.0.0.1:\(port)/?t=qr")!)
        #expect(String(decoding: page, as: UTF8.self).contains("/api/books"))
        let (list, response) = try await session.data(from: URL(string: "http://127.0.0.1:\(port)/api/books")!)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        #expect(String(decoding: list, as: UTF8.self) == "[]")
    }
}

private actor ReceivedFiles {
    private var files: [String: Data] = [:]
    func add(_ name: String, _ data: Data) { files[name] = data }
    func data(for name: String) -> Data? { files[name] }
}

private final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false
    func claim() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if claimed { return false }
        claimed = true
        return true
    }
}

private struct TestError: Error {
    let message: String
    init(_ message: String) { self.message = message }
}
