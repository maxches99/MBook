import CryptoKit
import Foundation
import MBookXML

/// Обфускация встроенных шрифтов (`META-INF/encryption.xml`). Это не DRM: ключ
/// выводится из идентификатора книги, чтобы шрифт нельзя было просто вынуть из
/// архива и поставить в систему. Оба алгоритма — XOR начала файла с ключом;
/// XOR симметричен, так что одна функция и прячет, и открывает.
///
/// - IDPF (`http://www.idpf.org/2008/embedding`): первые 1040 байт, ключ — SHA-1
///   от unique-identifier без пробельных символов (20 байт).
/// - Adobe (`http://ns.adobe.com/pdf/enc#RC`): первые 1024 байта, ключ — 16 байт
///   UUID из идентификатора `urn:uuid:…`.
public enum FontObfuscation {
    public enum Algorithm: Sendable, Hashable {
        case idpf, adobe

        public var uri: String {
            switch self {
            case .idpf: "http://www.idpf.org/2008/embedding"
            case .adobe: "http://ns.adobe.com/pdf/enc#RC"
            }
        }

        /// Сколько байт в начале файла перемешано.
        public var length: Int {
            switch self {
            case .idpf: 1040
            case .adobe: 1024
            }
        }

        init?(uri: String) {
            switch uri.trimmingCharacters(in: .whitespacesAndNewlines) {
            case Algorithm.idpf.uri: self = .idpf
            case Algorithm.adobe.uri: self = .adobe
            default: return nil
            }
        }
    }

    /// Ключ IDPF: SHA-1 от идентификатора без U+0020, U+0009, U+000A, U+000D.
    public static func idpfKey(uniqueIdentifier: String) -> [UInt8] {
        let stripped = uniqueIdentifier.unicodeScalars.filter { !["\u{20}", "\u{09}", "\u{0A}", "\u{0D}"].contains($0) }
        return Array(Insecure.SHA1.hash(data: Data(String(String.UnicodeScalarView(stripped)).utf8)))
    }

    /// Ключ Adobe: 16 байт UUID из `urn:uuid:…` (дефисы не считаются); nil — не UUID.
    public static func adobeKey(identifier: String) -> [UInt8]? {
        var hex = identifier.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if hex.hasPrefix("urn:uuid:") { hex.removeFirst("urn:uuid:".count) }
        hex = hex.replacingOccurrences(of: "-", with: "")
        guard hex.count == 32 else { return nil }
        var key: [UInt8] = []
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            key.append(byte)
            index = next
        }
        return key
    }

    /// XOR первых `length` байт с ключом по кругу. Файл короче — перемешан весь.
    public static func apply(_ data: Data, key: [UInt8], length: Int) -> Data {
        guard !key.isEmpty else { return data }
        var bytes = [UInt8](data)
        for index in 0..<min(length, bytes.count) {
            bytes[index] ^= key[index % key.count]
        }
        return Data(bytes)
    }

    /// Что и как обфусцировано в книге: путь в архиве → (ключ, длина).
    struct Table: Sendable {
        var entries: [String: (key: [UInt8], length: Int)] = [:]

        static let empty = Table()

        func reveal(_ data: Data, path: String) -> Data {
            guard let entry = entries[path] else { return data }
            return FontObfuscation.apply(data, key: entry.key, length: entry.length)
        }
    }

    /// Разбор `encryption.xml`: пути из `CipherReference` — от корня контейнера.
    /// Идентификаторы нужны из OPF: unique-identifier для IDPF и `urn:uuid` для Adobe.
    static func table(encryptionXML: MarkupElement, uniqueIdentifier: String?, identifiers: [String]) -> Table {
        var table = Table()
        let idpf = uniqueIdentifier.map { Self.idpfKey(uniqueIdentifier: $0) }
        // Adobe берёт UUID книги: сначала unique-identifier, если он UUID, иначе
        // первый идентификатор `urn:uuid:` — так делают и другие читалки.
        let candidates = [uniqueIdentifier].compactMap { $0 } + identifiers.filter { $0.lowercased().contains("urn:uuid:") }
        let adobe = candidates.lazy.compactMap { Self.adobeKey(identifier: $0) }.first
        for data in encryptionXML.descendants(named: "encrypteddata") {
            guard let method = data.firstDescendant(named: "encryptionmethod")?["algorithm"],
                  let algorithm = Algorithm(uri: method),
                  let uri = data.firstDescendant(named: "cipherreference")?["uri"]
            else { continue }
            let key: [UInt8]? = algorithm == .idpf ? idpf : adobe
            guard let key else { continue }
            table.entries[EPUBPath.resolve(uri, relativeTo: "")] = (key, algorithm.length)
        }
        return table
    }
}
