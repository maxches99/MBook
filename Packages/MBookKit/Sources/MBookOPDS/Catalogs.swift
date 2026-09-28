import Foundation
import Security

/// Каталог в списке пользователя. Пароль сюда не попадает — он в Связке ключей.
public struct OPDSCatalog: Codable, Hashable, Identifiable, Sendable {
    public let id: UUID
    public var title: String
    public var url: URL
    public var username: String?
    public let addedAt: Date
    public var lastUsedAt: Date?

    public init(id: UUID = UUID(), title: String, url: URL, username: String? = nil, addedAt: Date = Date()) {
        self.id = id
        self.title = title
        self.url = url
        self.username = username
        self.addedAt = addedAt
    }

    /// Каталог по http: логин, пароль и книги идут по сети открытым текстом.
    public var isInsecure: Bool { url.scheme?.lowercased() == "http" }
}

public actor CatalogStore {
    /// Папка данных: рядом живут и другие списки источников.
    public nonisolated let root: URL
    private let fileURL: URL
    private var cache: [OPDSCatalog]?
    private let keychain: KeychainStore

    public init(root: URL, keychain: KeychainStore = KeychainStore(service: "MBook.OPDS")) {
        self.root = root
        fileURL = root.appendingPathComponent("catalogs.json")
        self.keychain = keychain
    }

    public func catalogs() -> [OPDSCatalog] {
        if let cache { return cache }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let loaded = (try? Data(contentsOf: fileURL)).flatMap { try? decoder.decode([OPDSCatalog].self, from: $0) } ?? []
        cache = loaded
        return loaded
    }

    public func save(_ catalog: OPDSCatalog, password: String?) throws {
        var list = catalogs()
        if let index = list.firstIndex(where: { $0.id == catalog.id }) {
            list[index] = catalog
        } else {
            list.append(catalog)
        }
        try write(list)
        if catalog.username == nil {
            keychain.delete(account: catalog.id.uuidString)
        } else if let password {
            try keychain.set(password, account: catalog.id.uuidString)
        }
    }

    public func delete(_ catalog: OPDSCatalog) throws {
        try write(catalogs().filter { $0.id != catalog.id })
        keychain.delete(account: catalog.id.uuidString)
    }

    public func touch(_ catalog: OPDSCatalog) {
        var list = catalogs()
        guard let index = list.firstIndex(where: { $0.id == catalog.id }) else { return }
        list[index].lastUsedAt = Date()
        try? write(list)
    }

    /// Пароль для фоновой загрузки: там известен только идентификатор каталога.
    public func credentials(forCatalogID id: UUID) -> OPDSClient.Credentials? {
        catalogs().first { $0.id == id }.flatMap { credentials(for: $0) }
    }

    public func credentials(for catalog: OPDSCatalog) -> OPDSClient.Credentials? {
        guard let user = catalog.username, let password = keychain.get(account: catalog.id.uuidString) else { return nil }
        return OPDSClient.Credentials(user: user, password: password)
    }

    private func write(_ list: [OPDSCatalog]) throws {
        cache = list
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoder.encode(list).write(to: fileURL, options: .atomic)
    }
}

/// Пароли каталогов в Связке ключей: только на этом устройстве, доступны после
/// первой разблокировки (чтобы фоновая загрузка могла ими воспользоваться).
public struct KeychainStore: Sendable {
    public let service: String

    public init(service: String) { self.service = service }

    public func set(_ value: String, account: String) throws {
        delete(account: account)
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
            kSecValueData: Data(value.utf8),
            kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let status = SecItemAdd(query as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
    }

    public func get(account: String) -> String? {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
            kSecReturnData: true,
            kSecMatchLimit: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else {
            return nil
        }
        return String(decoding: data, as: UTF8.self)
    }

    public func delete(account: String) {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
        ]
        SecItemDelete(query as CFDictionary)
    }
}
