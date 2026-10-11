import Foundation
import MBookDictionary
import MBookDomain
#if canImport(Darwin)
import Darwin
#endif

/// Проверки передачи по Wi-Fi: чьи запросы принимать, какие имена файлов
/// пускать на диск, код доступа.
public enum TransferSecurity {
    /// Больше одного файла такого размера телефону не нужно: самая толстая
    /// аудиокнига M4B — пара гигабайт.
    public static let maxFileSize: Int64 = 4 << 30
    /// Имя файла на диске — не длиннее этого в байтах UTF-8 (APFS держит 255).
    static let maxNameBytes = 200

    // MARK: - Имена файлов

    /// Имя, под которым файл ляжет во временную папку: только последний
    /// компонент пути, без управляющих символов, без ведущих точек («..»,
    /// скрытые файлы), не длиннее 200 байт. nil — от имени ничего не осталось.
    public static func safeFileName(_ raw: String) -> String? {
        // Старые браузеры Windows присылают полный путь «C:\Users\…\book.epub».
        let unified = raw.replacingOccurrences(of: "\\", with: "/")
        guard let last = unified.split(separator: "/", omittingEmptySubsequences: true).last else { return nil }
        var name = String(last.unicodeScalars.filter { scalar in
            !(scalar.value < 0x20 || scalar.value == 0x7F || (0x80...0x9F).contains(scalar.value)
                || scalar.properties.generalCategory == .format && scalar.value != 0x200D)
        }.map(Character.init))
        name = name.replacingOccurrences(of: ":", with: "_")
        name = name.trimmingCharacters(in: .whitespaces)
        while name.hasPrefix(".") { name.removeFirst() }
        name = name.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return nil }
        return truncated(name)
    }

    /// Обрезать длинное имя, сохранив расширение (по нему определяется формат).
    private static func truncated(_ name: String) -> String {
        guard name.utf8.count > maxNameBytes else { return name }
        let url = URL(fileURLWithPath: name)
        // Двойное расширение книги в архиве: «.fb2.zip».
        var ext = url.pathExtension
        let inner = url.deletingPathExtension().pathExtension
        if !inner.isEmpty, BookFormat.fileExtensions.contains(inner.lowercased()) { ext = "\(inner).\(ext)" }
        let suffix = ext.isEmpty ? "" : ".\(ext)"
        var stem = String(name.dropLast(suffix.count))
        while (stem + suffix).utf8.count > maxNameBytes, !stem.isEmpty { stem.removeLast() }
        return stem + suffix
    }

    /// Книга ли это по имени: форматы читалки, книга в архиве и просто ZIP
    /// (EPUB без расширения, комикс, MP3 в архиве) — разберётся импорт.
    /// И словари (ADR-086): части StarDict, DSL, архивы tar.gz и 7z.
    public static func isAcceptedBook(_ name: String) -> Bool {
        let url = URL(fileURLWithPath: name)
        return BookFormat.isBookFile(url) || url.pathExtension.lowercased() == "zip"
            || DictionaryFiles.part(of: name) != nil || DictionaryFiles.isArchive(url)
    }

    /// Файл остаётся внутри своей папки — страховка поверх `safeFileName`.
    public static func isInside(_ file: URL, directory: URL) -> Bool {
        let base = directory.standardizedFileURL.path
        let target = file.standardizedFileURL.path
        return target.hasPrefix(base.hasSuffix("/") ? base : base + "/")
    }

    // MARK: - Адреса

    /// Запрос из домашней сети: частные адреса IPv4, link-local, локальные IPv6
    /// и сам телефон. Всё остальное — не из «той же сети Wi-Fi».
    public static func isLocal(_ address: String) -> Bool {
        var host = address
        if let percent = host.firstIndex(of: "%") { host = String(host[..<percent]) }   // fe80::1%en0
        var v4 = in_addr()
        if inet_pton(AF_INET, host, &v4) == 1 {
            return isLocal(ipv4: withUnsafeBytes(of: &v4) { Array($0) })
        }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, host, &v6) == 1 {
            return isLocal(ipv6: withUnsafeBytes(of: &v6) { Array($0) })
        }
        return false
    }

    /// Четыре байта адреса IPv4 в сетевом порядке.
    public static func isLocal(ipv4 bytes: [UInt8]) -> Bool {
        guard bytes.count == 4 else { return false }
        switch (bytes[0], bytes[1]) {
        case (10, _): return true                           // 10.0.0.0/8
        case (172, 16...31): return true                    // 172.16.0.0/12
        case (192, 168): return true                        // 192.168.0.0/16
        case (169, 254): return true                        // link-local
        case (127, _): return true                          // сам телефон
        default: return false
        }
    }

    public static func isLocal(ipv6 bytes: [UInt8]) -> Bool {
        guard bytes.count == 16 else { return false }
        if bytes == [UInt8](repeating: 0, count: 15) + [1] { return true }             // ::1
        if bytes[0] == 0xFE, bytes[1] & 0xC0 == 0x80 { return true }                   // fe80::/10
        if bytes[0] & 0xFE == 0xFC { return true }                                      // fc00::/7
        // IPv4 внутри IPv6: ::ffff:192.168.1.5
        if bytes[0..<10].allSatisfy({ $0 == 0 }), bytes[10] == 0xFF, bytes[11] == 0xFF {
            return isLocal(ipv4: Array(bytes[12..<16]))
        }
        return false
    }

    // MARK: - Коды

    /// Шестизначный код на экране телефона.
    public static func makePIN() -> String {
        var generator = SystemRandomNumberGenerator()
        return String(format: "%06d", Int.random(in: 0..<1_000_000, using: &generator))
    }

    /// Случайная строка для ссылки из QR-кода и куки сессии: 128 бит.
    public static func makeToken() -> String {
        var generator = SystemRandomNumberGenerator()
        return (0..<16).map { _ in String(format: "%02x", UInt8.random(in: 0...255, using: &generator)) }.joined()
    }

    /// Сравнение без раннего выхода: время ответа не подсказывает, сколько символов совпало.
    public static func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8), y = Array(b.utf8)
        var difference = UInt8(x.count == y.count ? 0 : 1)
        for index in 0..<max(x.count, y.count) {
            let left = index < x.count ? x[index] : 0
            let right = index < y.count ? y[index] : 0
            difference |= left ^ right
        }
        return difference == 0
    }
}

/// Кто пущен на сервер. Код живёт, пока открыт экран; пять неверных попыток —
/// и код меняется (подбирать миллион вариантов по сети с пятью попытками бессмысленно).
/// Не потокобезопасен сам по себе — сервер обращается к нему со своей очереди.
public struct TransferAccess: Sendable {
    public private(set) var pin: String
    /// Ключ в ссылке из QR-кода: открыл по нему — вошёл без кода.
    public let linkToken: String
    public private(set) var failedAttempts = 0
    private var sessions: Set<String> = []

    public static let maxAttempts = 5
    public static let cookieName = "mbook_session"

    public init(pin: String = TransferSecurity.makePIN(), linkToken: String = TransferSecurity.makeToken()) {
        self.pin = pin
        self.linkToken = linkToken
    }

    public enum LoginResult: Equatable {
        case success(session: String)
        case wrong(attemptsLeft: Int)
        /// Попытки кончились — код сменился, новый на экране телефона.
        case pinChanged
    }

    public mutating func login(pin candidate: String) -> LoginResult {
        let digits = candidate.filter { !$0.isWhitespace }
        if TransferSecurity.constantTimeEquals(digits, pin) {
            failedAttempts = 0
            return .success(session: newSession())
        }
        failedAttempts += 1
        if failedAttempts >= Self.maxAttempts {
            pin = TransferSecurity.makePIN()
            failedAttempts = 0
            return .pinChanged
        }
        return .wrong(attemptsLeft: Self.maxAttempts - failedAttempts)
    }

    public mutating func login(linkToken candidate: String) -> String? {
        TransferSecurity.constantTimeEquals(candidate, linkToken) ? newSession() : nil
    }

    /// Запрос пущен: кука сессии, заголовок `X-MBook-Token` или `?t=` с ключом ссылки (для curl).
    public func isAuthorized(_ head: HTTPRequestHead) -> Bool {
        if let session = head.cookies[Self.cookieName], sessions.contains(session) { return true }
        if let token = head.header("x-mbook-token") ?? head.query["t"] {
            return TransferSecurity.constantTimeEquals(token, linkToken)
        }
        return false
    }

    private mutating func newSession() -> String {
        let session = TransferSecurity.makeToken()
        sessions.insert(session)
        return session
    }
}
