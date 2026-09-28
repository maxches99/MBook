import Foundation

/// Начало запроса HTTP/1.x: строка запроса и заголовки. Тело читается отдельно,
/// потоком — книга на сотни мегабайт в память не попадает.
public struct HTTPRequestHead: Sendable, Equatable {
    public var method: String
    /// Путь без запроса, уже раскодированный из %XX.
    public var path: String
    public var query: [String: String]
    public var version: String
    /// Имена — строчными; повторы склеены через «, ».
    public var headers: [String: String]

    public func header(_ name: String) -> String? { headers[name.lowercased()] }

    /// Длина тела; nil — заголовка нет.
    public var contentLength: Int64? {
        header("content-length").flatMap { Int64($0) }
    }

    /// Тело кусками (`Transfer-Encoding: chunked`) — не поддерживаем: и браузер,
    /// и curl шлют файл с длиной.
    public var isChunked: Bool {
        header("transfer-encoding").map { !$0.trimmingCharacters(in: .whitespaces).lowercased().hasSuffix("identity") } ?? false
    }

    public var expectsContinue: Bool {
        header("expect")?.lowercased() == "100-continue"
    }

    public var cookies: [String: String] {
        guard let raw = header("cookie") else { return [:] }
        var result: [String: String] = [:]
        for pair in raw.split(separator: ";") {
            let parts = pair.split(separator: "=", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let name = parts[0].trimmingCharacters(in: .whitespaces)
            if result[name] == nil { result[name] = parts[1].trimmingCharacters(in: .whitespaces) }
        }
        return result
    }

    /// Языки из `Accept-Language` по убыванию веса: «ru-RU,ru;q=0.9,en;q=0.8» → [ru-ru, ru, en].
    public var preferredLanguages: [String] {
        guard let raw = header("accept-language") else { return [] }
        let weighted = raw.split(separator: ",").enumerated().compactMap { index, item -> (String, Double, Int)? in
            let parts = item.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }
            guard let tag = parts.first, !tag.isEmpty else { return nil }
            var weight = 1.0
            for parameter in parts.dropFirst() where parameter.hasPrefix("q=") {
                weight = Double(parameter.dropFirst(2)) ?? 0
            }
            return (tag.lowercased(), weight, index)
        }
        return weighted.filter { $0.1 > 0 }.sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.2 < $1.2 }.map(\.0)
    }
}

public enum HTTPParseError: Error, Equatable {
    case malformed
    case headTooLarge
    case unsupportedVersion
    case badContentLength
}

public enum HTTPHeadParser {
    /// Больше не ждём: столько заголовков честному браузеру не нужно.
    public static let maxHeadSize = 16 * 1024

    private static let terminator = Data("\r\n\r\n".utf8)

    /// Разобрать начало запроса. nil — пришло ещё не всё; иначе — заголовок и
    /// смещение, с которого в буфере начинается тело.
    public static func parse(_ buffer: Data) throws -> (head: HTTPRequestHead, bodyOffset: Int)? {
        let searchEnd = min(buffer.count, maxHeadSize + terminator.count)
        let window = buffer.startIndex..<(buffer.startIndex + searchEnd)
        guard let end = buffer.range(of: terminator, in: window) else {
            if buffer.count > maxHeadSize { throw HTTPParseError.headTooLarge }
            return nil
        }
        let headData = buffer[buffer.startIndex..<end.lowerBound]
        // Заголовки — ASCII; имя файла в них не передаём (оно в запросе, %XX).
        guard let text = String(data: headData, encoding: .utf8) ?? String(data: headData, encoding: .isoLatin1) else {
            throw HTTPParseError.malformed
        }
        let lines = text.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { throw HTTPParseError.malformed }
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count == 3 else { throw HTTPParseError.malformed }
        let method = String(parts[0])
        let target = String(parts[1])
        let version = String(parts[2])
        guard !method.isEmpty, method.allSatisfy({ $0.isASCII && $0.isUppercase }) else { throw HTTPParseError.malformed }
        guard version == "HTTP/1.1" || version == "HTTP/1.0" else { throw HTTPParseError.unsupportedVersion }
        guard target.hasPrefix("/") else { throw HTTPParseError.malformed }

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            // Перенос заголовка на следующую строку (obs-fold) давно запрещён.
            guard let first = line.first, first != " ", first != "\t" else { throw HTTPParseError.malformed }
            guard let colon = line.firstIndex(of: ":") else { throw HTTPParseError.malformed }
            let name = line[..<colon].lowercased()
            guard !name.isEmpty, name.allSatisfy(isTokenCharacter) else { throw HTTPParseError.malformed }
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if let existing = headers[name] {
                // Две разные длины тела — классическая контрабанда запросов.
                if name == "content-length" {
                    guard existing == value else { throw HTTPParseError.badContentLength }
                    continue
                }
                headers[name] = existing + ", " + value
            } else {
                headers[name] = value
            }
        }
        if let length = headers["content-length"] {
            guard !length.isEmpty, length.count <= 18, length.allSatisfy(\.isASCIIDigit) else { throw HTTPParseError.badContentLength }
        }

        let (rawPath, rawQuery) = splitTarget(target)
        guard let path = rawPath.removingPercentEncoding else { throw HTTPParseError.malformed }
        let head = HTTPRequestHead(
            method: method, path: path, query: parseQuery(rawQuery), version: version, headers: headers
        )
        return (head, end.upperBound - buffer.startIndex)
    }

    private static func splitTarget(_ target: String) -> (String, String) {
        guard let mark = target.firstIndex(of: "?") else { return (target, "") }
        return (String(target[..<mark]), String(target[target.index(after: mark)...]))
    }

    /// `a=1&b=%D0%BA%D0%BD` — и строка запроса, и тело формы.
    public static func parseQuery(_ raw: String) -> [String: String] {
        var result: [String: String] = [:]
        for pair in raw.split(separator: "&") {
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard let name = decodeFormComponent(parts[0]), !name.isEmpty else { continue }
            let value = parts.count > 1 ? decodeFormComponent(parts[1]) ?? "" : ""
            if result[name] == nil { result[name] = value }
        }
        return result
    }

    private static func decodeFormComponent(_ part: Substring) -> String? {
        part.replacingOccurrences(of: "+", with: " ").removingPercentEncoding
    }

    private static func isTokenCharacter(_ character: Character) -> Bool {
        guard character.isASCII, let scalar = character.unicodeScalars.first else { return false }
        if character.isLetter || character.isNumber { return true }
        return "!#$%&'*+-.^_`|~".unicodeScalars.contains(scalar)
    }
}

private extension Character {
    var isASCIIDigit: Bool { isASCII && isNumber }
}

/// Ответ целиком (страница, JSON, ошибка). Файл книги отдаётся потоком — см. сервер.
public struct HTTPResponse: Sendable {
    public var status: Int
    public var headers: [(String, String)]
    public var body: Data

    public init(status: Int, headers: [(String, String)] = [], body: Data = Data()) {
        self.status = status
        self.headers = headers
        self.body = body
    }

    public static func html(_ text: String, status: Int = 200) -> HTTPResponse {
        HTTPResponse(status: status, headers: [("Content-Type", "text/html; charset=utf-8")], body: Data(text.utf8))
    }

    public static func json(_ object: some Encodable, status: Int = 200) -> HTTPResponse {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let body = (try? encoder.encode(object)) ?? Data("{}".utf8)
        return HTTPResponse(status: status, headers: [("Content-Type", "application/json; charset=utf-8")], body: body)
    }

    public static func text(_ text: String, status: Int) -> HTTPResponse {
        HTTPResponse(status: status, headers: [("Content-Type", "text/plain; charset=utf-8")], body: Data(text.utf8))
    }

    public static func redirect(to location: String, headers: [(String, String)] = []) -> HTTPResponse {
        HTTPResponse(status: 303, headers: [("Location", location)] + headers)
    }

    /// Строка статуса и заголовки; тело — следом (или потоком, если его здесь нет).
    public func headData(contentLength: Int64? = nil) -> Data {
        var text = "HTTP/1.1 \(status) \(Self.reason(status))\r\n"
        var all = headers
        all.append(("Content-Length", String(contentLength ?? Int64(body.count))))
        all.append(("Connection", "close"))
        all.append(("Cache-Control", "no-store"))
        all.append(("X-Content-Type-Options", "nosniff"))
        all.append(("Referrer-Policy", "no-referrer"))
        for (name, value) in all {
            // Перевод строки в значении — это чужой заголовок; не пропускаем.
            let clean = value.replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\n", with: "")
            text += "\(name): \(clean)\r\n"
        }
        text += "\r\n"
        return Data(text.utf8)
    }

    public var serialized: Data { headData() + body }

    static func reason(_ status: Int) -> String {
        switch status {
        case 100: "Continue"
        case 200: "OK"
        case 303: "See Other"
        case 400: "Bad Request"
        case 401: "Unauthorized"
        case 403: "Forbidden"
        case 404: "Not Found"
        case 405: "Method Not Allowed"
        case 408: "Request Timeout"
        case 411: "Length Required"
        case 413: "Content Too Large"
        case 415: "Unsupported Media Type"
        case 422: "Unprocessable Content"
        case 429: "Too Many Requests"
        case 431: "Request Header Fields Too Large"
        case 503: "Service Unavailable"
        case 507: "Insufficient Storage"
        default: "Error"
        }
    }
}
