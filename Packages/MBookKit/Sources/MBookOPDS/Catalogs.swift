import Foundation
import MBookDomain
import Security

/// Каталог в списке пользователя. Пароль сюда не попадает — он в Связке ключей.
public struct OPDSCatalog: Codable, Hashable, Identifiable, Sendable {
    public let id: UUID
    public var title: String
    public var url: URL
    public var username: String?
    public let addedAt: Date
    public var lastUsedAt: Date?
    /// Последняя правка (название, адрес, логин) — для синхронизации профиля (ADR-074).
    /// `lastUsedAt` правкой не считается: это своё у каждого устройства.
    public var modifiedAt: Date?

    public init(id: UUID = UUID(), title: String, url: URL, username: String? = nil, addedAt: Date = Date()) {
        self.id = id
        self.title = title
        self.url = url
        self.username = username
        self.addedAt = addedAt
    }

    public var updatedAt: Date { modifiedAt ?? addedAt }

    /// Каталог по http: логин, пароль и книги идут по сети открытым текстом.
    public var isInsecure: Bool { url.scheme?.lowercased() == "http" }
}

public actor CatalogStore {
    /// Папка данных: рядом живут и другие списки источников.
    public nonisolated let root: URL
    private let fileURL: URL
    private let deletedURL: URL
    private var cache: [OPDSCatalog]?

    /// Файл подменили в обход хранилища (восстановление резервной копии, ADR-095):
    /// перечитать его при следующем обращении.
    public func dropCache() {
        cache = nil
    }
    private let keychain: KeychainStore

    public init(root: URL, keychain: KeychainStore = KeychainStore(service: "MBook.OPDS")) {
        self.root = root
        fileURL = root.appendingPathComponent("catalogs.json")
        deletedURL = root.appendingPathComponent("catalogs-deleted.json")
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
        var catalog = catalog
        catalog.modifiedAt = Date()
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
        ProfileFiles.announce()
    }

    public func delete(_ catalog: OPDSCatalog, at date: Date = Date()) throws {
        try write(catalogs().filter { $0.id != catalog.id })
        keychain.delete(account: catalog.id.uuidString)
        var deleted = deleted()
        deleted[catalog.id] = date
        try ProfileFiles.write(deleted, to: deletedURL)
        ProfileFiles.announce()
    }

    /// Удалённые каталоги: id → когда. Иначе каталог вернулся бы с другого устройства.
    public func deleted() -> [UUID: Date] {
        ProfileFiles.read([UUID: Date].self, from: deletedURL) ?? [:]
    }

    /// Логин есть, а пароля в Связке ключей этого устройства нет: каталог пришёл с
    /// другого устройства (пароли не синхронизируются) — его надо спросить.
    public func needsPassword(_ catalog: OPDSCatalog) -> Bool {
        catalog.username != nil && keychain.get(account: catalog.id.uuidString) == nil
    }

    /// Итог слияния с другими устройствами (ADR-074). `lastUsedAt` остаётся своим;
    /// пароль каталога, слитого с таким же под другим id (`aliases`: старый → новый),
    /// переезжает к новому id; у пропавших каталогов пароль удаляется.
    public func replace(_ list: [OPDSCatalog], deleted: [UUID: Date], aliases: [UUID: UUID] = [:]) throws {
        let local = Dictionary(catalogs().map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for (old, new) in aliases where local[old] != nil {
            if keychain.get(account: new.uuidString) == nil, let password = keychain.get(account: old.uuidString) {
                try? keychain.set(password, account: new.uuidString)
            }
        }
        let merged = list.map { catalog -> OPDSCatalog in
            var catalog = catalog
            catalog.lastUsedAt = local[catalog.id]?.lastUsedAt
                ?? aliases.filter { $0.value == catalog.id }.compactMap { local[$0.key]?.lastUsedAt }.max()
            return catalog
        }
        let kept = Set(merged.map(\.id))
        for id in local.keys where !kept.contains(id) { keychain.delete(account: id.uuidString) }
        // Логина больше нет — и пароль не нужен.
        for catalog in merged where catalog.username == nil { keychain.delete(account: catalog.id.uuidString) }
        try write(merged)
        try ProfileFiles.write(deleted, to: deletedURL)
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
