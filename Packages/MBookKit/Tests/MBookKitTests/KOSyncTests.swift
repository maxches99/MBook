import CryptoKit
import Foundation
import MBookDomain
import Testing
@testable import MBookSync

/// Заглушка сервера kosync: отвечает по пути, запоминает запросы.
final class KOSyncStub: URLProtocol, @unchecked Sendable {
    struct Call {
        var method: String
        var path: String
        var headers: [String: String]
        var body: [String: Any]
    }

    nonisolated(unsafe) static var calls: [Call] = []
    /// Путь → (код, тело ответа).
    nonisolated(unsafe) static var responses: [String: (Int, String)] = [:]

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        var data = request.httpBody ?? Data()
        if data.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 65536)
            while stream.hasBytesAvailable {
                let read = stream.read(&buffer, maxLength: buffer.count)
                if read <= 0 { break }
                data.append(buffer, count: read)
            }
            stream.close()
        }
        let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        let path = request.url?.path ?? ""
        Self.calls.append(Call(method: request.httpMethod ?? "", path: path, headers: request.allHTTPHeaderFields ?? [:], body: body))
        let (status, text) = Self.responses[path] ?? (404, #"{"code":404,"message":"нет"}"#)
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(text.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@Suite("KOReader Sync", .serialized)
struct KOSyncTests {
    // MARK: - partial MD5

    /// Эталон — построчно по `Document:fastDigest` KOReader, с семантикой
    /// `bit.lshift` LuaJIT: 32-битное число, счётчик сдвига по модулю 32.
    static func referenceDigest(_ data: Data) -> String {
        func lshift(_ x: Int32, _ n: Int) -> Int32 { x << Int32(n & 31) }
        let step: Int32 = 1024, size = 1024
        var md5 = Insecure.MD5()
        for i in -1...10 {
            let offset = Int(lshift(step, 2 * i))
            // file:read у конца файла возвращает nil — цикл обрывается.
            guard offset < data.count else { break }
            md5.update(data: data.subdata(in: offset ..< min(offset + size, data.count)))
        }
        return md5.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func synthetic(_ count: Int) -> Data {
        var generator = SystemRandomNumberGenerator()
        var seed = UInt64.random(in: 1...UInt64.max, using: &generator)
        return Data((0..<count).map { _ in
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return UInt8(truncatingIfNeeded: seed >> 33)
        })
    }

    @Test("Смещения: первый кусок с нуля (lshift на -2 в LuaJIT даёт 0), дальше 1 КБ, 4 КБ…")
    func offsets() {
        #expect(KOReaderDigest.sampleOffsets.prefix(5) == [0, 1024, 4096, 16384, 65536])
        #expect(KOReaderDigest.sampleOffsets.last == 1 << 30)
        #expect(KOReaderDigest.sampleOffsets.count == 12)
        #expect(Int32(1024) << Int32(-2 & 31) == 0)
    }

    @Test("partial MD5 совпадает с эталоном на файлах разного размера", arguments: [
        0, 100, 1023, 1024, 1025, 2047, 4096, 5000, 16_385, 70_000, 300_000, 1_100_000, 4_200_000,
    ])
    func partialMD5(size: Int) throws {
        let data = Self.synthetic(size)
        let digest = KOReaderDigest.partialMD5(of: data)
        #expect(digest == Self.referenceDigest(data))
        // С диска — то же, читая только куски.
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("kosync-\(UUID().uuidString).epub")
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(try KOReaderDigest.partialMD5(ofFile: url) == digest)
    }

    @Test("partial MD5 берёт именно куски 0, 1024 и 4096 у файла в 5000 байт")
    func explicitChunks() {
        let data = Self.synthetic(5000)
        var joined = Data()
        joined.append(data.subdata(in: 0..<1024))
        joined.append(data.subdata(in: 1024..<2048))
        joined.append(data.subdata(in: 4096..<5000))
        #expect(KOReaderDigest.partialMD5(of: data) == Insecure.MD5.hash(data: joined).map { String(format: "%02x", $0) }.joined())
    }

    @Test("MD5 пароля и имени файла")
    func plainMD5() {
        #expect(KOReaderDigest.md5("password") == "5f4dcc3b5aa765d61d8327deb882cf99")
        #expect(KOReaderDigest.md5("") == "d41d8cd98f00b204e9800998ecf8427e")
        #expect(KOReaderDigest.fileNameMD5("/mnt/us/documents/Книга.epub") == KOReaderDigest.md5("Книга.epub"))
    }

    // MARK: - xpointer

    @Test("xpointer → глава")
    func parseXPointer() {
        #expect(KOReaderXPointer.spineIndex(from: "/body/DocFragment[12]/body/p[33]/text().145") == 11)
        #expect(KOReaderXPointer.spineIndex(from: "/body/DocFragment[1].0") == 0)
        #expect(KOReaderXPointer.spineIndex(from: "/body/DocFragment[3]") == 2)
        #expect(KOReaderXPointer.spineIndex(from: "/FictionBook/body/section[2]/p[4]/text().0") == nil)
        #expect(KOReaderXPointer.spineIndex(from: "/body/DocFragment[0]/body") == nil)
        #expect(KOReaderXPointer.spineIndex(from: "/body/DocFragment[x]") == nil)
        #expect(KOReaderXPointer.spineIndex(from: "/body/DocFragment[7") == nil)
        #expect(KOReaderXPointer.spineIndex(from: "42") == nil)
    }

    @Test("Глава → xpointer и обратно; progress по формату")
    func makeXPointer() {
        #expect(KOReaderXPointer.make(spineIndex: 4) == "/body/DocFragment[5].0")
        for index in [0, 1, 9, 120] {
            #expect(KOReaderXPointer.spineIndex(from: KOReaderXPointer.make(spineIndex: index)) == index)
        }
        #expect(KOReaderXPointer.progress(format: .epub, spineIndex: 2, percentage: 0.4) == "/body/DocFragment[3].0")
        #expect(KOReaderXPointer.progress(format: .pdf, spineIndex: 9, percentage: 0.4) == "10")
        #expect(KOReaderXPointer.progress(format: .fb2, spineIndex: 2, percentage: 0.63) == "0.6300")
    }

    @Test("Место с сервера → цель: глава из xpointer, доля прижата к 0…1")
    func target() {
        let epub = KOSyncProgress(document: "d", progress: "/body/DocFragment[8]/body/div/p[2]/text().10", percentage: 0.63, device: "Kindle", deviceID: "x")
        #expect(epub.target == KOSyncTarget(spineIndex: 7, percentage: 0.63))
        let pdf = KOSyncProgress(document: "d", progress: "17", percentage: 1.2, device: "Kobo", deviceID: "x")
        #expect(pdf.target == KOSyncTarget(spineIndex: nil, percentage: 1))
    }

    // MARK: - Клиент

    static func client() -> KOSyncClient {
        KOSyncStub.calls = []
        KOSyncStub.responses = [:]
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [KOSyncStub.self]
        return KOSyncClient(
            server: KOSyncClient.serverURL(from: "sync.example.org/")!, username: "reader",
            userKey: KOReaderDigest.md5("secret"), session: URLSession(configuration: configuration)
        )
    }

    @Test("Адрес сервера: схема по умолчанию https, хвостовой слеш убран, мусор — nil")
    func serverURL() {
        #expect(KOSyncClient.serverURL(from: " sync.koreader.rocks/ ")?.absoluteString == "https://sync.koreader.rocks")
        #expect(KOSyncClient.serverURL(from: "http://192.168.1.5:7200")?.absoluteString == "http://192.168.1.5:7200")
        #expect(KOSyncClient.serverURL(from: "") == nil)
        #expect(KOSyncClient.serverURL(from: "ftp://host") == nil)
    }

    @Test("Регистрация и вход: пароль уходит только MD5, заголовки KOReader")
    func registerAndAuth() async throws {
        let client = Self.client()
        KOSyncStub.responses["/users/create"] = (201, #"{"username":"reader"}"#)
        KOSyncStub.responses["/users/auth"] = (200, #"{"authorized":"OK"}"#)
        try await client.register()
        try await client.authorize()
        let create = try #require(KOSyncStub.calls.first)
        #expect(create.method == "POST")
        #expect(create.body["username"] as? String == "reader")
        #expect(create.body["password"] as? String == KOReaderDigest.md5("secret"))
        #expect(create.headers["x-auth-key"] == nil)
        #expect(create.headers["Accept"] == "application/vnd.koreader.v1+json")
        let auth = KOSyncStub.calls[1]
        #expect(auth.method == "GET")
        #expect(auth.headers["x-auth-user"] == "reader")
        #expect(auth.headers["x-auth-key"] == "5ebe2294ecd0e0f08eab7690d2a6ee69")
        #expect(!KOSyncStub.calls.contains { call in call.body.values.contains { "\($0)" == "secret" } })
    }

    @Test("Ошибки: занятый логин, неверный пароль, сообщение сервера")
    func errors() async {
        let client = Self.client()
        KOSyncStub.responses["/users/create"] = (402, #"{"code":2002,"message":"Username is already registered."}"#)
        KOSyncStub.responses["/users/auth"] = (401, #"{"code":2001,"message":"Unauthorized"}"#)
        KOSyncStub.responses["/syncs/progress"] = (500, #"{"code":2000,"message":"Unknown server error."}"#)
        await #expect(throws: KOSyncError.userExists) { try await client.register() }
        await #expect(throws: KOSyncError.unauthorized) { try await client.authorize() }
        await #expect(throws: KOSyncError.server(500, "Unknown server error.")) {
            try await client.push(KOSyncProgress(document: "d", progress: "p", percentage: 0.1, device: "iPhone", deviceID: "id"))
        }
    }

    @Test("Отправка места: PUT /syncs/progress с полями KOReader")
    func push() async throws {
        let client = Self.client()
        KOSyncStub.responses["/syncs/progress"] = (200, #"{"document":"abc","timestamp":1790000000}"#)
        try await client.push(KOSyncProgress(
            document: "abc", progress: "/body/DocFragment[3].0", percentage: 0.4321, device: "iPhone", deviceID: "0123abcd"
        ))
        let call = try #require(KOSyncStub.calls.first)
        #expect(call.method == "PUT")
        #expect(call.path == "/syncs/progress")
        #expect(call.headers["Content-Type"] == "application/json")
        #expect(call.headers["x-auth-user"] == "reader")
        #expect(call.body["document"] as? String == "abc")
        #expect(call.body["progress"] as? String == "/body/DocFragment[3].0")
        #expect(call.body["percentage"] as? Double == 0.4321)
        #expect(call.body["device"] as? String == "iPhone")
        #expect(call.body["device_id"] as? String == "0123abcd")
        #expect(call.body["timestamp"] == nil)
    }

    @Test("Получение места: разбор ответа, пустой ответ — места нет")
    func pull() async throws {
        let client = Self.client()
        KOSyncStub.responses["/syncs/progress/abc"] = (200, """
        {"document":"abc","progress":"/body/DocFragment[8]/body/p[2]/text().4","percentage":0.63,\
        "device":"Kindle","device_id":"FEED","timestamp":1790000000}
        """)
        KOSyncStub.responses["/syncs/progress/new"] = (200, "{}")
        let progress = try #require(try await client.progress(document: "abc"))
        #expect(progress.percentage == 0.63)
        #expect(progress.device == "Kindle")
        #expect(progress.deviceID == "FEED")
        #expect(progress.timestamp == 1_790_000_000)
        #expect(progress.target.spineIndex == 7)
        #expect(KOSyncStub.calls.first?.method == "GET")
        #expect(try await client.progress(document: "new") == nil)
        // Старые серверы отдают долю строкой.
        let legacy = KOSyncClient.decodeProgress(Data(#"{"percentage":"0.5","progress":"12"}"#.utf8), document: "z")
        #expect(legacy?.percentage == 0.5)
        #expect(legacy?.document == "z")
    }
}
