import CryptoKit
import MBookDomain
import Foundation

// Совместимость с сервером синхронизации KOReader (kosync): sync.koreader.rocks
// или свой koreader-sync-server. Место чтения там — доля книги плюс «progress»
// в понятиях KOReader: xpointer для текста, номер страницы для PDF.

/// Как KOReader называет документ на сервере.
public enum KOReaderDigest {
    /// Способ из настроек KOReader: «Binary» (по умолчанию) или «Filename».
    public enum Method: String, CaseIterable, Sendable {
        case binary
        case fileName
    }

    /// Смещения кусков для «partial MD5» — как в `Document:fastDigest` KOReader
    /// (frontend/document/document.lua, util.partialMD5):
    ///
    ///     for i = -1, 10 do
    ///         file:seek("set", lshift(1024, 2*i)); sample = file:read(1024)
    ///         if sample then update(sample) else break end
    ///     end
    ///
    /// `lshift` — это `bit.lshift` LuaJIT: 32-битный сдвиг, счётчик берётся по
    /// модулю 32. Поэтому при i = -1 сдвиг на -2 — это сдвиг на 30, и 1024 << 30
    /// переполняет 32 бита в ноль: первый кусок — с начала файла (а не с 256, как
    /// хочется прочитать). Дальше 1 КБ, 4 КБ, 16 КБ… 1 ГБ. Кусок у конца файла
    /// короче 1024 — берётся как есть; смещение за концом файла — стоп.
    public static let sampleOffsets: [Int] = (-1...10).map { i in
        i < 0 ? 0 : 1024 << (2 * i)
    }

    /// MD5 кусков файла: так KOReader опознаёт книгу, даже если её переименовали.
    public static func partialMD5(of data: Data) -> String {
        var md5 = Insecure.MD5()
        for offset in sampleOffsets {
            guard offset < data.count else { break }
            let end = min(offset + 1024, data.count)
            md5.update(data: data[data.startIndex + offset ..< data.startIndex + end])
        }
        return hex(md5.finalize())
    }

    /// То же для файла на диске: читаем только нужные куски, не всю книгу.
    public static func partialMD5(ofFile url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var md5 = Insecure.MD5()
        for offset in sampleOffsets {
            try handle.seek(toOffset: UInt64(offset))
            guard let sample = try handle.read(upToCount: 1024), !sample.isEmpty else { break }
            md5.update(data: sample)
        }
        return hex(md5.finalize())
    }

    /// Способ «Filename»: MD5 имени файла вместе с расширением, без папок.
    public static func fileNameMD5(_ name: String) -> String {
        let base = (name as NSString).lastPathComponent
        return md5(base)
    }

    /// Пароль на сервер не уходит: KOReader шлёт `x-auth-key` = MD5 пароля.
    public static func md5(_ string: String) -> String {
        hex(Insecure.MD5.hash(data: Data(string.utf8)))
    }

    private static func hex<D: Sequence>(_ digest: D) -> String where D.Element == UInt8 {
        digest.map { String(format: "%02x", $0) }.joined()
    }
}

/// Xpointer KOReader для книг, которые он верстает сам (crengine):
/// `/body/DocFragment[12]/body/p[33]/text().145`. DocFragment — файл spine
/// EPUB, счёт с единицы. Глубже фрагмента путь — по DOM исходного XHTML,
/// которого у нас после разбора нет, поэтому отправляем начало главы, а
/// принимаем главу и долю книги.
public enum KOReaderXPointer {
    /// Глава spine из xpointer (с нуля) — или nil, если это не `DocFragment[N]`.
    public static func spineIndex(from xpointer: String) -> Int? {
        guard let range = xpointer.range(of: "DocFragment[") else { return nil }
        let digits = xpointer[range.upperBound...].prefix { $0.isNumber }
        guard let number = Int(digits), number >= 1,
              xpointer[range.upperBound...].dropFirst(digits.count).first == "]" else { return nil }
        return number - 1
    }

    /// Начало главы: KOReader переходит к нему, как к пункту своего оглавления.
    public static func make(spineIndex: Int) -> String {
        "/body/DocFragment[\(spineIndex + 1)].0"
    }
}

/// Место чтения на сервере kosync.
public struct KOSyncProgress: Codable, Hashable, Sendable {
    public var document: String
    /// xpointer, номер страницы PDF — что угодно, что понимает читалка-источник.
    public var progress: String
    /// Доля книги, 0…1.
    public var percentage: Double
    public var device: String
    public var deviceID: String
    /// Когда сервер принял место (секунды Unix). В запросе не отправляется.
    public var timestamp: Int?

    enum CodingKeys: String, CodingKey {
        case document, progress, percentage, device, timestamp
        case deviceID = "device_id"
    }

    public init(document: String, progress: String, percentage: Double, device: String, deviceID: String, timestamp: Int? = nil) {
        self.document = document
        self.progress = progress
        self.percentage = percentage
        self.device = device
        self.deviceID = deviceID
        self.timestamp = timestamp
    }

    /// Куда перейти у нас: глава из xpointer, если он из EPUB; иначе только доля.
    public var target: KOSyncTarget {
        KOSyncTarget(spineIndex: KOReaderXPointer.spineIndex(from: progress), percentage: min(max(percentage, 0), 1))
    }
}

/// Место из KOReader в наших понятиях: глава (если известна) и доля книги.
public struct KOSyncTarget: Hashable, Sendable {
    public var spineIndex: Int?
    public var percentage: Double

    public init(spineIndex: Int?, percentage: Double) {
        self.spineIndex = spineIndex
        self.percentage = percentage
    }
}

public enum KOSyncError: LocalizedError, Equatable {
    case unauthorized
    case userExists
    case server(Int, String)
    case badServer

    public var errorDescription: String? {
        switch self {
        case .unauthorized: String(localized: "Неверный логин или пароль")
        case .userExists: String(localized: "Такой пользователь уже зарегистрирован — войдите")
        case .server(let code, let message):
            message.isEmpty ? String(localized: "Сервер ответил ошибкой \(code)") : message
        case .badServer: String(localized: "Адрес сервера не похож на ссылку")
        }
    }
}

/// Клиент API kosync. Сессия подменяется в тестах.
public struct KOSyncClient: Sendable {
    public let server: URL
    public let username: String
    /// MD5 пароля — то, что KOReader называет userkey.
    public let userKey: String
    private let session: URLSession

    public init(server: URL, username: String, userKey: String, session: URLSession = .shared) {
        self.server = server
        self.username = username
        self.userKey = userKey
        self.session = session
    }

    /// «sync.koreader.rocks» → https://sync.koreader.rocks; хвостовой «/» убираем.
    public static func serverURL(from text: String) -> URL? {
        var trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if !trimmed.contains("://") { trimmed = "https://" + trimmed }
        while trimmed.hasSuffix("/") { trimmed.removeLast() }
        guard let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http", url.host != nil else { return nil }
        return url
    }

    /// `POST /users/create`.
    public func register() async throws {
        let body = try JSONSerialization.data(withJSONObject: ["username": username, "password": userKey])
        let (status, data) = try await send("users/create", method: "POST", body: body, authorized: false)
        switch status {
        case 200, 201: return
        case 402, 409: throw KOSyncError.userExists
        default: throw Self.error(status, data)
        }
    }

    /// `GET /users/auth` — проверить логин и пароль.
    public func authorize() async throws {
        let (status, data) = try await send("users/auth", method: "GET")
        guard status == 200 else { throw status == 401 ? KOSyncError.unauthorized : Self.error(status, data) }
    }

    /// `PUT /syncs/progress`.
    public func push(_ progress: KOSyncProgress) async throws {
        let object: [String: Any] = [
            "document": progress.document, "progress": progress.progress, "percentage": progress.percentage,
            "device": progress.device, "device_id": progress.deviceID,
        ]
        let body = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        let (status, data) = try await send("syncs/progress", method: "PUT", body: body)
        guard status == 200 || status == 201 else { throw status == 401 ? KOSyncError.unauthorized : Self.error(status, data) }
    }

    /// `GET /syncs/progress/:document`. Пустой ответ `{}` — книгу там ещё не читали.
    public func progress(document: String) async throws -> KOSyncProgress? {
        let (status, data) = try await send("syncs/progress/\(document)", method: "GET")
        guard status == 200 else { throw status == 401 ? KOSyncError.unauthorized : Self.error(status, data) }
        return Self.decodeProgress(data, document: document)
    }

    /// Разбор ответа: у старых серверов percentage бывает строкой, а прогресса
    /// нет совсем — тогда и места нет.
    static func decodeProgress(_ data: Data, document: String) -> KOSyncProgress? {
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        let percentage = (json["percentage"] as? NSNumber)?.doubleValue ?? (json["percentage"] as? String).flatMap(Double.init)
        guard let percentage else { return nil }
        let progress = (json["progress"] as? String) ?? (json["progress"] as? NSNumber)?.stringValue ?? ""
        return KOSyncProgress(
            document: json["document"] as? String ?? document,
            progress: progress,
            percentage: percentage,
            device: json["device"] as? String ?? "",
            deviceID: json["device_id"] as? String ?? "",
            timestamp: (json["timestamp"] as? NSNumber)?.intValue
        )
    }

    private func send(_ path: String, method: String, body: Data? = nil, authorized: Bool = true) async throws -> (Int, Data) {
        var request = URLRequest(url: server.appendingPathComponent(path))
        request.httpMethod = method
        request.timeoutInterval = 20
        request.setValue("application/vnd.koreader.v1+json", forHTTPHeaderField: "Accept")
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        if authorized {
            request.setValue(username, forHTTPHeaderField: "x-auth-user")
            request.setValue(userKey, forHTTPHeaderField: "x-auth-key")
        }
        let (data, response) = try await session.data(for: request)
        return ((response as? HTTPURLResponse)?.statusCode ?? 0, data)
    }

    private static func error(_ status: Int, _ data: Data) -> KOSyncError {
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        return .server(status, json?["message"] as? String ?? "")
    }
}

extension KOReaderXPointer {
    /// Что положить в `progress`: у EPUB — xpointer начала главы, у PDF — номер
    /// страницы (так его пишет KOReader), у остальных — доля строкой: их
    /// разметку KOReader строит по-своему, и наш xpointer там никуда не ведёт.
    public static func progress(format: BookFormat, spineIndex: Int, percentage: Double) -> String {
        switch format {
        case .epub: make(spineIndex: spineIndex)
        case .pdf: String(spineIndex + 1)
        default: String(format: "%.4f", percentage)
        }
    }
}
