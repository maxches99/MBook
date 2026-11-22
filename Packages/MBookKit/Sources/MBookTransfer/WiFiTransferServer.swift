import Foundation
import Network

/// Что происходит на сервере — для экрана на телефоне.
public enum TransferEvent: Sendable, Equatable {
    case uploadStarted(id: UUID, name: String, size: Int64)
    case uploadProgress(id: UUID, received: Int64, total: Int64)
    case uploadFinished(id: UUID, name: String, result: TransferImportResult)
    /// Файл не принят: не книга, слишком большой, оборвалась связь.
    case uploadRejected(id: UUID?, name: String, reason: String)
    /// Код сменился после неверных попыток.
    case pinChanged(String)
}

/// Встроенный HTTP-сервер передачи книг (ADR-057): `NWListener`, HTTP/1.1 без
/// keep-alive, тело — потоком на диск. Всё состояние — на своей очереди.
public final class WiFiTransferServer: @unchecked Sendable {
    public struct Configuration: Sendable {
        /// Порт, который пробуем первым; занят — берём любой свободный.
        public var port: UInt16 = 8421
        public var maxFileSize: Int64 = TransferSecurity.maxFileSize
        /// Заголовки запроса должны прийти за это время (медленный клиент держит соединение).
        public var headTimeout: TimeInterval = 15
        /// Тишина посреди тела или отдачи файла.
        public var idleTimeout: TimeInterval = 60
        public var maxConnections = 16
        /// Объявлять сервис `_http._tcp` в Bonjour.
        public var advertises = true
        public var uploadDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("WiFiTransfer", isDirectory: true)

        public init() {}
    }

    public enum State: Sendable, Equatable {
        case stopped
        case starting
        case running(port: UInt16)
        case failed(String)
    }

    let configuration: Configuration
    let library: TransferLibrary
    let onEvent: @Sendable (TransferEvent) -> Void
    let queue = DispatchQueue(label: "com.maxchesnikov.mbook.wifi-transfer")

    private var listener: NWListener?
    private var connections: [ObjectIdentifier: TransferConnection] = [:]
    private var onState: (@Sendable (State) -> Void)?
    var access: TransferAccess

    public init(
        library: TransferLibrary,
        configuration: Configuration = Configuration(),
        access: TransferAccess = TransferAccess(),
        onEvent: @escaping @Sendable (TransferEvent) -> Void = { _ in }
    ) {
        self.library = library
        self.configuration = configuration
        self.access = access
        self.onEvent = onEvent
    }

    public var pin: String { queue.sync { access.pin } }
    public var linkToken: String { queue.sync { access.linkToken } }

    public func start(onState: @escaping @Sendable (State) -> Void) {
        queue.async {
            self.onState = onState
            // Недокачанное с прошлого раза (приложение закрыли посреди загрузки).
            try? FileManager.default.removeItem(at: self.configuration.uploadDirectory)
            try? FileManager.default.createDirectory(at: self.configuration.uploadDirectory, withIntermediateDirectories: true)
            self.listen(port: self.configuration.port)
        }
    }

    public func stop() {
        queue.async {
            self.listener?.cancel()
            self.listener = nil
            for connection in self.connections.values { connection.close() }
            self.connections.removeAll()
            self.onState?(.stopped)
            self.onState = nil
        }
    }

    private func listen(port: UInt16) {
        onState?(.starting)
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        parameters.includePeerToPeer = false
        // Только своя сеть: через сотовую связь сервер не виден.
        parameters.prohibitedInterfaceTypes = [.cellular]
        let listener: NWListener
        do {
            listener = try NWListener(using: parameters, on: port == 0 ? .any : NWEndpoint.Port(rawValue: port) ?? .any)
        } catch {
            if port != 0 { listen(port: 0) } else { onState?(.failed(error.localizedDescription)) }
            return
        }
        if configuration.advertises {
            listener.service = NWListener.Service(name: "MBook", type: "_http._tcp")
        }
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self, let listener, self.listener === listener else { return }
            switch state {
            case .ready:
                self.onState?(.running(port: listener.port?.rawValue ?? port))
            case .failed(let error):
                listener.cancel()
                self.listener = nil
                // Порт занят (или его не дали) — берём любой.
                if port != 0 { self.listen(port: 0) } else { self.onState?(.failed(error.localizedDescription)) }
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }
        self.listener = listener
        listener.start(queue: queue)
    }

    private func accept(_ connection: NWConnection) {
        guard Self.isLocal(connection.endpoint), connections.count < configuration.maxConnections else {
            connection.cancel()
            return
        }
        let handler = TransferConnection(connection: connection, server: self)
        connections[ObjectIdentifier(handler)] = handler
        handler.start()
    }

    func finished(_ handler: TransferConnection) {
        connections[ObjectIdentifier(handler)] = nil
    }

    static func isLocal(_ endpoint: NWEndpoint) -> Bool {
        guard case .hostPort(let host, _) = endpoint else { return false }
        switch host {
        case .ipv4(let address): return TransferSecurity.isLocal(ipv4: [UInt8](address.rawValue))
        case .ipv6(let address): return TransferSecurity.isLocal(ipv6: [UInt8](address.rawValue))
        case .name(let name, _): return TransferSecurity.isLocal(name)
        @unknown default: return false
        }
    }
}

/// Одно соединение: заголовки → маршрут → тело (если есть) → ответ → закрыть.
final class TransferConnection: @unchecked Sendable {
    private enum Phase { case head, body, processing, responding, closed }

    private let connection: NWConnection
    private weak var server: WiFiTransferServer?
    private let queue: DispatchQueue
    private let configuration: WiFiTransferServer.Configuration
    private var phase = Phase.head
    private var buffer = Data()
    private let openedAt = Date()
    private var lastActivity = Date()
    private var timer: DispatchSourceTimer?

    /// Тело запроса: сколько ещё ждём байт и куда их деть.
    private var remaining: Int64 = 0
    private var consume: ((Data) throws -> Void)?
    private var complete: (() -> Void)?
    /// Папка принимаемого файла — удаляется, если соединение оборвалось.
    private var uploadFolders: [URL] = []
    private var abandoned: (() -> Void)?

    init(connection: NWConnection, server: WiFiTransferServer) {
        self.connection = connection
        self.server = server
        queue = server.queue
        configuration = server.configuration
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.close()
            default: break
            }
        }
        connection.start(queue: queue)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(250))
        timer.setEventHandler { [weak self] in self?.checkTimeouts() }
        timer.resume()
        self.timer = timer
        receive()
    }

    private func checkTimeouts() {
        let now = Date()
        switch phase {
        case .head where now.timeIntervalSince(openedAt) > configuration.headTimeout:
            respond(.text("Request Timeout", status: 408))
        case .body where now.timeIntervalSince(lastActivity) > configuration.idleTimeout,
             .responding where now.timeIntervalSince(lastActivity) > configuration.idleTimeout:
            close()
        default:
            break
        }
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [weak self] data, _, isComplete, error in
            guard let self, self.phase == .head || self.phase == .body else { return }
            if let data, !data.isEmpty {
                self.lastActivity = Date()
                self.handle(data)
            }
            guard self.phase == .head || self.phase == .body else { return }
            if error != nil || isComplete {
                // Клиент ушёл, не дослав запрос.
                self.close()
                return
            }
            self.receive()
        }
    }

    private func handle(_ data: Data) {
        switch phase {
        case .head:
            buffer.append(data)
            let parsed: (head: HTTPRequestHead, bodyOffset: Int)?
            do {
                parsed = try HTTPHeadParser.parse(buffer)
            } catch HTTPParseError.headTooLarge {
                respond(.text("Request Header Fields Too Large", status: 431))
                return
            } catch {
                respond(.text("Bad Request", status: 400))
                return
            }
            guard let parsed else { return }
            let rest = buffer.subdata(in: (buffer.startIndex + parsed.bodyOffset)..<buffer.endIndex)
            buffer = Data()
            route(parsed.head)
            if phase == .body, !rest.isEmpty { feedBody(rest) }
        case .body:
            feedBody(data)
        default:
            break
        }
    }

    private func feedBody(_ data: Data) {
        let take = Int(min(Int64(data.count), remaining))
        do {
            if take > 0 { try consume?(take == data.count ? data : data.prefix(take)) }
        } catch let error as TransferRejection {
            abandon()
            respond(error.response)
            return
        } catch is MultipartError {
            abandon()
            respond(.text("Bad Request", status: 400))
            return
        } catch {
            abandon()
            respond(.json(UploadReply(status: "failed", message: error.localizedDescription), status: 507))
            return
        }
        remaining -= Int64(take)
        if remaining == 0 {
            phase = .processing
            let complete = self.complete
            self.consume = nil
            self.complete = nil
            complete?()
        }
    }

    /// Ждём тело длиной `length`; `complete` — всё пришло (на очереди сервера).
    private func expectBody(length: Int64, head: HTTPRequestHead, consume: @escaping (Data) throws -> Void, complete: @escaping () -> Void) {
        remaining = length
        self.consume = consume
        self.complete = complete
        phase = .body
        if length == 0 {
            phase = .processing
            complete()
            return
        }
        // curl ждёт разрешения, прежде чем слать большой файл.
        if head.expectsContinue {
            connection.send(content: Data("HTTP/1.1 100 Continue\r\n\r\n".utf8), completion: .contentProcessed { _ in })
        }
    }

    // MARK: - Маршруты

    private func route(_ head: HTTPRequestHead) {
        guard let server else { close(); return }
        let language = TransferPage.language(for: head)
        let authorized = server.access.isAuthorized(head)
        let segments = head.path.split(separator: "/").map(String.init)

        switch (head.method, segments) {
        case ("GET", []):
            if let token = head.query["t"] {
                // Ссылка из QR-кода: пускаем и убираем ключ из адресной строки.
                if let session = server.access.login(linkToken: token) {
                    respond(.redirect(to: "/", headers: [Self.cookie(session)]))
                } else {
                    respond(page(TransferPage.login(language), status: 401))
                }
            } else if authorized {
                respond(page(TransferPage.main(language, maxFileSize: configuration.maxFileSize)))
            } else {
                respond(page(TransferPage.login(language)))
            }
        case ("POST", ["login"]):
            readForm(head) { [weak self] form in
                guard let self, let server = self.server else { return }
                switch server.access.login(pin: form["pin"] ?? "") {
                case .success(let session):
                    self.respond(.redirect(to: "/", headers: [Self.cookie(session)]))
                case .wrong(let left):
                    self.respond(self.page(TransferPage.login(language, message: TransferPage.wrongPIN(language, attemptsLeft: left)), status: 401))
                case .pinChanged:
                    server.onEvent(.pinChanged(server.access.pin))
                    self.respond(self.page(TransferPage.login(language, message: TransferPage.pinChanged(language)), status: 401))
                }
            }
        case (_, _) where !authorized:
            respond(.json(UploadReply(status: "unauthorized"), status: 401))
        case ("GET", ["api", "books"]):
            let library = server.library
            Task {
                let books = await library.books()
                self.queue.async { self.respond(.json(books)) }
            }
        case ("GET", let parts) where parts.count == 3 && parts[0] == "books" && parts[2] == "file":
            guard let id = UUID(uuidString: parts[1]) else { respond(.text("Not Found", status: 404)); return }
            let library = server.library
            Task {
                let file = await library.file(id)
                self.queue.async {
                    if let file { self.send(file) } else { self.respond(.text("Not Found", status: 404)) }
                }
            }
        case ("PUT", ["upload"]):
            receiveUpload(head)
        case ("POST", ["upload"]):
            receiveMultipart(head)
        case ("GET", _), ("PUT", _), ("POST", _):
            respond(.text("Not Found", status: 404))
        default:
            respond(.text("Method Not Allowed", status: 405))
        }
    }

    private func page(_ html: String, status: Int = 200) -> HTTPResponse {
        var response = HTTPResponse.html(html, status: status)
        response.headers.append(("Content-Security-Policy", TransferPage.contentSecurityPolicy))
        response.headers.append(("X-Frame-Options", "DENY"))
        return response
    }

    private static func cookie(_ session: String) -> (String, String) {
        ("Set-Cookie", "\(TransferAccess.cookieName)=\(session); Path=/; HttpOnly; SameSite=Strict")
    }

    /// Форма входа: маленькое тело `pin=123456`.
    private func readForm(_ head: HTTPRequestHead, then handler: @escaping ([String: String]) -> Void) {
        guard let length = head.contentLength, !head.isChunked else { respond(.text("Length Required", status: 411)); return }
        guard length <= 4096 else { respond(.text("Content Too Large", status: 413)); return }
        var body = Data()
        expectBody(length: length, head: head, consume: { body.append($0) }) {
            handler(HTTPHeadParser.parseQuery(String(decoding: body, as: UTF8.self)))
        }
    }

    // MARK: - Приём файла

    /// PUT /upload?name=… — тело и есть файл. Так шлёт страница (прогресс
    /// у XMLHttpRequest) и `curl -T`.
    private func receiveUpload(_ head: HTTPRequestHead) {
        guard let server else { close(); return }
        let rawName = head.query["name"] ?? head.header("x-file-name")?.removingPercentEncoding ?? ""
        guard let name = TransferSecurity.safeFileName(rawName), TransferSecurity.isAcceptedBook(name) else {
            server.onEvent(.uploadRejected(id: nil, name: rawName, reason: "not-a-book"))
            respond(.json(UploadReply(status: "rejected", name: rawName, message: "not a book"), status: 415))
            return
        }
        guard !head.isChunked, let length = head.contentLength else { respond(.text("Length Required", status: 411)); return }
        guard length <= configuration.maxFileSize else {
            server.onEvent(.uploadRejected(id: nil, name: name, reason: "too-large"))
            respond(.json(UploadReply(status: "rejected", name: name, message: "too large"), status: 413))
            return
        }
        guard length > 0 else { respond(.json(UploadReply(status: "rejected", name: name, message: "empty"), status: 400)); return }
        guard Self.hasSpace(for: length, at: configuration.uploadDirectory) else {
            respond(.json(UploadReply(status: "rejected", name: name, message: "no space"), status: 507))
            return
        }
        let id = UUID()
        let sink: FileSink
        do {
            sink = try FileSink(name: name, in: configuration.uploadDirectory)
        } catch {
            respond(.json(UploadReply(status: "failed", name: name, message: error.localizedDescription), status: 507))
            return
        }
        uploadFolders.append(sink.folder)
        server.onEvent(.uploadStarted(id: id, name: name, size: length))
        abandoned = { [weak server] in server?.onEvent(.uploadRejected(id: id, name: name, reason: "interrupted")) }
        var received: Int64 = 0
        var reported = Date.distantPast
        expectBody(length: length, head: head, consume: { data in
            try sink.write(data)
            received += Int64(data.count)
            if Date().timeIntervalSince(reported) > 0.25 {
                reported = Date()
                server.onEvent(.uploadProgress(id: id, received: received, total: length))
            }
        }, complete: { [weak self] in
            self?.abandoned = nil
            sink.close()
            self?.importFiles([(id, name, sink)]) { replies in
                let reply = replies[0]
                self?.respond(.json(reply, status: reply.status == "failed" ? 422 : 200))
            }
        })
    }

    /// POST /upload с `multipart/form-data` — `curl -F file=@book.epub` и формы без скрипта.
    private func receiveMultipart(_ head: HTTPRequestHead) {
        guard let server else { close(); return }
        guard let boundary = head.header("content-type").flatMap(MultipartParser.boundary(fromContentType:)) else {
            respond(.text("Bad Request", status: 400))
            return
        }
        guard !head.isChunked, let length = head.contentLength else { respond(.text("Length Required", status: 411)); return }
        guard length <= configuration.maxFileSize + 1 << 20 else {
            respond(.json(UploadReply(status: "rejected", message: "too large"), status: 413))
            return
        }
        guard Self.hasSpace(for: length, at: configuration.uploadDirectory) else {
            respond(.json(UploadReply(status: "rejected", message: "no space"), status: 507))
            return
        }
        var parser = MultipartParser(boundary: boundary)
        var current: (id: UUID, name: String, sink: FileSink)?
        var skipping = false
        var files: [(UUID, String, FileSink)] = []
        var rejected: [UploadReply] = []
        let directory = configuration.uploadDirectory
        let maxFileSize = configuration.maxFileSize
        var written: Int64 = 0
        expectBody(length: length, head: head, consume: { [weak self] data in
            for event in try parser.feed(data) {
                switch event {
                case .begin(let part):
                    guard let raw = part.filename else { skipping = true; continue }
                    guard let name = TransferSecurity.safeFileName(raw), TransferSecurity.isAcceptedBook(name) else {
                        rejected.append(UploadReply(status: "rejected", name: raw, message: "not a book"))
                        server.onEvent(.uploadRejected(id: nil, name: raw, reason: "not-a-book"))
                        skipping = true
                        continue
                    }
                    let sink = try FileSink(name: name, in: directory)
                    self?.uploadFolders.append(sink.folder)
                    let id = UUID()
                    current = (id, name, sink)
                    written = 0
                    server.onEvent(.uploadStarted(id: id, name: name, size: length))
                case .data(let chunk):
                    guard !skipping, let file = current else { continue }
                    written += Int64(chunk.count)
                    guard written <= maxFileSize else { throw TransferRejection.tooLarge }
                    try file.sink.write(chunk)
                case .end:
                    if let file = current {
                        file.sink.close()
                        files.append(file)
                    }
                    current = nil
                    skipping = false
                }
            }
        }, complete: { [weak self] in
            guard let self else { return }
            do {
                try parser.finish()
            } catch {
                self.abandon()
                self.respond(.text("Bad Request", status: 400))
                return
            }
            self.importFiles(files) { replies in
                self.respond(.json(MultipartReply(results: replies + rejected)))
            }
        })
    }

    /// Принятые файлы — по одному в импорт; папки файлов удаляются после.
    private func importFiles(_ files: [(UUID, String, FileSink)], then reply: @escaping ([UploadReply]) -> Void) {
        guard let server else { return }
        let library = server.library
        let onEvent = server.onEvent
        // Ответ зовётся только на очереди сервера — там же, где его собирали.
        nonisolated(unsafe) let reply = reply
        let items = files.map { (id: $0.0, name: $0.1, url: $0.2.url, folder: $0.2.folder) }
        uploadFolders.removeAll { folder in items.contains { $0.folder == folder } }
        Task {
            var replies: [UploadReply] = []
            for item in items {
                let result = await library.importFile(item.url)
                try? FileManager.default.removeItem(at: item.folder)
                onEvent(.uploadFinished(id: item.id, name: item.name, result: result))
                replies.append(UploadReply(item.name, result))
            }
            let collected = replies
            self.queue.async { reply(collected) }
        }
    }

    /// Соединение оборвалось или запрос отвергнут посреди тела: недокачанное — в корзину.
    private func abandon() {
        for folder in uploadFolders { try? FileManager.default.removeItem(at: folder) }
        uploadFolders.removeAll()
        abandoned?()
        abandoned = nil
    }

    private static func hasSpace(for length: Int64, at directory: URL) -> Bool {
        let values = try? directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        guard let available = values?.volumeAvailableCapacityForImportantUsage else { return true }
        // Файл ещё и копируется в папку книги — нужно место на две копии.
        return available > length * 2 + 50 << 20
    }

    // MARK: - Ответы

    func respond(_ response: HTTPResponse) {
        guard phase != .closed, phase != .responding else { return }
        phase = .responding
        lastActivity = Date()
        connection.send(content: response.serialized, completion: .contentProcessed { [weak self] _ in
            self?.close()
        })
    }

    /// Исходный файл книги — кусками по 256 КБ: следующий уходит, когда
    /// предыдущий принят сетью, и в памяти не бывает больше одного.
    private func send(_ file: TransferFile) {
        guard phase != .closed else { return }
        guard let handle = try? FileHandle(forReadingFrom: file.url),
              let size = (try? FileManager.default.attributesOfItem(atPath: file.url.path)[.size] as? NSNumber)?.int64Value else {
            respond(.text("Not Found", status: 404))
            return
        }
        phase = .responding
        lastActivity = Date()
        let head = HTTPResponse(status: 200, headers: [
            ("Content-Type", "application/octet-stream"),
            ("Content-Disposition", Self.contentDisposition(file.name)),
        ]).headData(contentLength: size)
        connection.send(content: head, completion: .contentProcessed { [weak self] error in
            guard error == nil else { try? handle.close(); self?.close(); return }
            self?.sendChunk(from: handle)
        })
    }

    private func sendChunk(from handle: FileHandle) {
        guard phase == .responding else { try? handle.close(); return }
        guard let chunk = try? handle.read(upToCount: 256 * 1024), !chunk.isEmpty else {
            try? handle.close()
            close()
            return
        }
        connection.send(content: chunk, completion: .contentProcessed { [weak self] error in
            self?.lastActivity = Date()
            guard error == nil else { try? handle.close(); self?.close(); return }
            self?.sendChunk(from: handle)
        })
    }

    /// Имя для «Сохранить как»: ASCII-запасное и настоящее в UTF-8 (RFC 6266).
    static func contentDisposition(_ name: String) -> String {
        let ascii = String(name.unicodeScalars.map { scalar -> Character in
            scalar.isASCII && scalar.value >= 0x20 && scalar != "\"" && scalar != "\\" ? Character(scalar) : "_"
        })
        var allowed = CharacterSet.alphanumerics.intersection(CharacterSet(charactersIn: Unicode.Scalar(0)...Unicode.Scalar(127)))
        allowed.insert(charactersIn: "-._~")
        let encoded = name.addingPercentEncoding(withAllowedCharacters: allowed) ?? ascii
        return "attachment; filename=\"\(ascii)\"; filename*=UTF-8''\(encoded)"
    }

    func close() {
        guard phase != .closed else { return }
        if phase == .head || phase == .body { abandon() }
        phase = .closed
        timer?.cancel()
        timer = nil
        consume = nil
        complete = nil
        connection.stateUpdateHandler = nil
        connection.cancel()
        server?.finished(self)
    }
}

/// Файл, который пишется во временную папку по кускам.
final class FileSink: @unchecked Sendable {
    let folder: URL
    let url: URL
    private var handle: FileHandle?

    init(name: String, in directory: URL) throws {
        folder = directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        url = folder.appendingPathComponent(name)
        // Страховка поверх проверки имени: файл — строго внутри своей папки.
        guard TransferSecurity.isInside(url, directory: folder) else { throw TransferRejection.badName }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
        handle = try FileHandle(forWritingTo: url)
    }

    func write(_ data: Data) throws {
        try handle?.write(contentsOf: data)
    }

    func close() {
        try? handle?.close()
        handle = nil
    }

    deinit { try? handle?.close() }
}

enum TransferRejection: Error {
    case tooLarge, badName

    var response: HTTPResponse {
        switch self {
        case .tooLarge: .json(UploadReply(status: "rejected", message: "too large"), status: 413)
        case .badName: .json(UploadReply(status: "rejected", message: "bad name"), status: 400)
        }
    }
}

/// Ответ на загрузку одного файла — его читает скрипт страницы.
struct UploadReply: Encodable {
    var status: String
    var name: String?
    var title: String?
    var message: String?

    init(status: String, name: String? = nil, title: String? = nil, message: String? = nil) {
        self.status = status
        self.name = name
        self.title = title
        self.message = message
    }

    init(_ name: String, _ result: TransferImportResult) {
        switch result {
        case .imported(let title): self.init(status: "imported", name: name, title: title)
        case .duplicate(let title): self.init(status: "duplicate", name: name, title: title)
        case .failed(let message): self.init(status: "failed", name: name, message: message)
        }
    }
}

struct MultipartReply: Encodable {
    var results: [UploadReply]
}
