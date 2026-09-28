import Foundation

/// Заголовки одной части `multipart/form-data`.
public struct MultipartPartHead: Sendable, Equatable {
    public var headers: [String: String]
    /// `name` из `Content-Disposition` — имя поля формы.
    public var name: String?
    /// Имя файла, как его прислал браузер (ещё не проверенное).
    public var filename: String?

    public init(headers: [String: String]) {
        self.headers = headers
        let disposition = MultipartParser.dispositionParameters(headers["content-disposition"] ?? "")
        name = disposition["name"]
        filename = disposition["filename*"] ?? disposition["filename"]
    }
}

public enum MultipartEvent: Sendable, Equatable {
    case begin(MultipartPartHead)
    case data(Data)
    case end
}

public enum MultipartError: Error, Equatable {
    case malformed
    case headersTooLarge
    case truncated
}

/// Потоковый разбор `multipart/form-data`: тело приходит кусками как угодно
/// нарезанными, наружу — «часть началась», «вот ещё байты», «часть кончилась».
/// В буфере держится только хвост длиной с разделитель — файл идёт сразу на диск.
public struct MultipartParser: Sendable {
    private enum State { case preamble, afterBoundary, headers, body, done }

    private var state = State.preamble
    private var buffer = Data()
    /// `--граница` для первой строки и `\r\n--граница` для остальных.
    private let opening: Data
    private let delimiter: Data

    public static let maxPartHeadersSize = 8 * 1024
    private static let maxPreambleSize = 64 * 1024

    public var isComplete: Bool { state == .done }

    public init(boundary: String) {
        opening = Data("--\(boundary)".utf8)
        delimiter = Data("\r\n--\(boundary)".utf8)
    }

    /// Граница из `Content-Type: multipart/form-data; boundary=…`.
    public static func boundary(fromContentType value: String) -> String? {
        let parts = value.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.first?.lowercased() == "multipart/form-data" else { return nil }
        for parameter in parts.dropFirst() {
            let pair = parameter.split(separator: "=", maxSplits: 1)
            guard pair.count == 2, pair[0].lowercased() == "boundary" else { continue }
            var boundary = String(pair[1])
            if boundary.hasPrefix("\""), boundary.hasSuffix("\""), boundary.count >= 2 {
                boundary = String(boundary.dropFirst().dropLast())
            }
            // RFC 2046: 1–70 символов.
            guard (1...70).contains(boundary.utf8.count), !boundary.contains("\r"), !boundary.contains("\n") else { return nil }
            return boundary
        }
        return nil
    }

    public mutating func feed(_ data: Data) throws -> [MultipartEvent] {
        buffer.append(data)
        var events: [MultipartEvent] = []
        while true {
            switch state {
            case .preamble:
                if let range = buffer.range(of: opening) {
                    drop(through: range.upperBound)
                    state = .afterBoundary
                    continue
                }
                if buffer.count > Self.maxPreambleSize { throw MultipartError.malformed }
                return events
            case .afterBoundary:
                // После границы — либо «--» (конец), либо перевод строки (заголовки части).
                while let first = buffer.first, first == 0x20 || first == 0x09 { drop(first: 1) }
                guard buffer.count >= 2 else { return events }
                let marker = Array(buffer.prefix(2))
                if marker == [0x2D, 0x2D] {
                    state = .done
                    buffer = Data()
                    return events
                }
                guard marker == [0x0D, 0x0A] else { throw MultipartError.malformed }
                drop(first: 2)
                state = .headers
            case .headers:
                let head: Data
                if buffer.starts(with: [0x0D, 0x0A]) {
                    head = Data()
                    drop(first: 2)
                } else if let range = buffer.range(of: Data("\r\n\r\n".utf8)) {
                    head = buffer.subdata(in: buffer.startIndex..<range.lowerBound)
                    drop(through: range.upperBound)
                } else {
                    if buffer.count > Self.maxPartHeadersSize { throw MultipartError.headersTooLarge }
                    return events
                }
                events.append(.begin(MultipartPartHead(headers: try Self.parseHeaders(head))))
                state = .body
            case .body:
                if let range = buffer.range(of: delimiter) {
                    let length = range.lowerBound - buffer.startIndex
                    if length > 0 { events.append(.data(buffer.subdata(in: buffer.startIndex..<range.lowerBound))) }
                    events.append(.end)
                    drop(through: range.upperBound)
                    state = .afterBoundary
                    continue
                }
                // Хвост короче разделителя может оказаться его началом — придержим.
                let safe = buffer.count - (delimiter.count - 1)
                if safe > 0 {
                    events.append(.data(buffer.subdata(in: buffer.startIndex..<(buffer.startIndex + safe))))
                    drop(first: safe)
                }
                return events
            case .done:
                // Эпилог после последней границы игнорируется.
                buffer = Data()
                return events
            }
        }
    }

    /// Тело кончилось: если последней границы не было, файл пришёл не целиком.
    public func finish() throws {
        guard state == .done else { throw MultipartError.truncated }
    }

    /// Выбросить из буфера начало; индексы буфера всегда с нуля.
    private mutating func drop(first count: Int) {
        buffer = count >= buffer.count ? Data() : buffer.subdata(in: (buffer.startIndex + count)..<buffer.endIndex)
    }

    private mutating func drop(through index: Data.Index) {
        drop(first: index - buffer.startIndex)
    }

    static func parseHeaders(_ data: Data) throws -> [String: String] {
        guard !data.isEmpty else { return [:] }
        // Браузеры шлют имя файла в UTF-8 как есть, без кодирования.
        guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
            throw MultipartError.malformed
        }
        var headers: [String: String] = [:]
        for line in text.components(separatedBy: "\r\n") where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":") else { throw MultipartError.malformed }
            headers[line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()] =
                line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        return headers
    }

    /// `form-data; name="file"; filename="Война и мир.fb2"; filename*=UTF-8''%D0%92…`
    static func dispositionParameters(_ value: String) -> [String: String] {
        var result: [String: String] = [:]
        var index = value.startIndex
        // Первое слово — тип (form-data), до «;».
        guard let firstSemicolon = value.firstIndex(of: ";") else { return result }
        index = value.index(after: firstSemicolon)
        while index < value.endIndex {
            while index < value.endIndex, value[index] == " " || value[index] == ";" || value[index] == "\t" {
                index = value.index(after: index)
            }
            guard let equals = value[index...].firstIndex(of: "=") else { break }
            let name = value[index..<equals].trimmingCharacters(in: .whitespaces).lowercased()
            index = value.index(after: equals)
            var parameter = ""
            if index < value.endIndex, value[index] == "\"" {
                index = value.index(after: index)
                while index < value.endIndex, value[index] != "\"" {
                    if value[index] == "\\", value.index(after: index) < value.endIndex {
                        index = value.index(after: index)
                    }
                    parameter.append(value[index])
                    index = value.index(after: index)
                }
                if index < value.endIndex { index = value.index(after: index) }
            } else {
                let end = value[index...].firstIndex(of: ";") ?? value.endIndex
                parameter = value[index..<end].trimmingCharacters(in: .whitespaces)
                index = end
            }
            if name == "filename*" {
                // RFC 5987: charset'язык'%XX — берём только UTF-8.
                let pieces = parameter.split(separator: "'", maxSplits: 2, omittingEmptySubsequences: false)
                if pieces.count == 3, pieces[0].lowercased() == "utf-8", let decoded = pieces[2].removingPercentEncoding {
                    result[name] = decoded
                }
            } else if !name.isEmpty {
                // Chrome и Safari кодируют кавычку в имени как %22.
                result[name] = name == "filename" ? parameter.replacingOccurrences(of: "%22", with: "\"") : parameter
            }
        }
        return result
    }
}
