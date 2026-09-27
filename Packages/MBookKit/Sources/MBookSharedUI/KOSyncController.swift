import Foundation
import MBookDomain
import MBookLibrary
import MBookOPDS
import MBookSync
import Observation

/// Синхронизация места чтения с KOReader (Kindle, Kobo, PocketBook) через его
/// сервер kosync. Работает рядом с общей папкой, а не вместо неё: папка — между
/// устройствами MBook, kosync — с читалками KOReader.
///
/// Пароль не хранится: в Связку ключей кладём его MD5 — именно его KOReader и
/// отправляет в `x-auth-key`. Пока пользователь сам не вписал сервер, никуда
/// ничего не уходит.
@MainActor
@Observable
public final class KOSyncController {
    public enum Status: Equatable {
        case idle
        case working
        case done(String)
        case failed(String)
    }

    public private(set) var status: Status = .idle

    /// Адрес сервера — ровно то, что вписали; пусто — выключено.
    public var server: String {
        didSet { defaults.set(server, forKey: Keys.server) }
    }
    /// Под кем вошли; пусто — не вошли.
    public private(set) var username: String
    public private(set) var isLoggedIn: Bool
    /// Отправлять место, когда книгу закрыли или свернули, и забирать при открытии.
    public var autoSync: Bool {
        didSet { defaults.set(autoSync, forKey: Keys.auto) }
    }
    /// Как KOReader опознаёт книги: должен совпадать с настройкой на читалке.
    public var method: KOReaderDigest.Method {
        didSet {
            defaults.set(method.rawValue, forKey: Keys.method)
            digests = [:]
        }
    }

    private let store: LibraryStore
    private let defaults: UserDefaults
    private let keychain: KeychainStore
    private let session: URLSession
    private let device: SyncDevice
    /// id документа по книге — чтобы не читать файл на каждое открытие.
    private var digests: [UUID: String] = [:]

    private enum Keys {
        static let server = "kosync.server"
        static let username = "kosync.username"
        static let auto = "kosync.auto"
        static let method = "kosync.method"
    }

    /// Публичный сервер KOReader — подсказка в настройках, сам не подставляется.
    public static let publicServer = "https://sync.koreader.rocks"

    public init(
        store: LibraryStore,
        defaults: UserDefaults = .standard,
        keychain: KeychainStore = KeychainStore(service: "MBook.KOSync"),
        session: URLSession = .shared
    ) {
        self.store = store
        self.defaults = defaults
        self.keychain = keychain
        self.session = session
        device = SyncDevice.current(name: SyncController.deviceName, defaults: defaults)
        server = defaults.string(forKey: Keys.server) ?? ""
        let user = defaults.string(forKey: Keys.username) ?? ""
        username = user
        isLoggedIn = !user.isEmpty && keychain.get(account: user) != nil
        autoSync = defaults.object(forKey: Keys.auto) as? Bool ?? true
        method = defaults.string(forKey: Keys.method).flatMap(KOReaderDigest.Method.init) ?? .binary
    }

    /// Подпись этого устройства на сервере и его id — 32 hex, как у KOReader.
    public var deviceName: String { device.name }
    var deviceID: String { device.id.replacingOccurrences(of: "-", with: "").lowercased() }

    public var isActive: Bool { isLoggedIn && autoSync && KOSyncClient.serverURL(from: server) != nil }

    // MARK: - Вход

    public func login(username: String, password: String) async {
        await authenticate(username: username, password: password, register: false)
    }

    public func register(username: String, password: String) async {
        await authenticate(username: username, password: password, register: true)
    }

    public func logout() {
        if !username.isEmpty { keychain.delete(account: username) }
        username = ""
        defaults.removeObject(forKey: Keys.username)
        isLoggedIn = false
        status = .idle
    }

    private func authenticate(username rawName: String, password: String, register: Bool) async {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = KOSyncClient.serverURL(from: server) else {
            status = .failed(KOSyncError.badServer.localizedDescription)
            return
        }
        guard !name.isEmpty, !password.isEmpty else { return }
        status = .working
        let client = KOSyncClient(server: url, username: name, userKey: KOReaderDigest.md5(password), session: session)
        do {
            if register { try await client.register() }
            try await client.authorize()
            if !username.isEmpty, username != name { keychain.delete(account: username) }
            try keychain.set(client.userKey, account: name)
            username = name
            defaults.set(name, forKey: Keys.username)
            isLoggedIn = true
            status = .done(register ? String(localized: "Зарегистрировались и вошли") : String(localized: "Вход выполнен"))
        } catch {
            status = .failed(error.localizedDescription)
        }
    }

    /// Проверить вход: пароль мог смениться на другой читалке.
    public func check() async {
        guard let client else { return }
        status = .working
        do {
            try await client.authorize()
            status = .done(String(localized: "Вход в порядке"))
        } catch {
            status = .failed(error.localizedDescription)
        }
    }

    private var client: KOSyncClient? {
        guard isLoggedIn, let url = KOSyncClient.serverURL(from: server),
              let key = keychain.get(account: username) else { return nil }
        return KOSyncClient(server: url, username: username, userKey: key, session: session)
    }

    // MARK: - Место чтения

    /// Место на сервере, если там дальше, чем здесь, и записала его не эта
    /// читалка. Ошибки сети молчат: плашки просто не будет.
    public func pull(_ record: BookRecord, localProgression: Double) async -> (target: KOSyncTarget, device: String)? {
        guard isActive, let client, let document = await documentID(for: record),
              let remote = try? await client.progress(document: document),
              remote.deviceID != deviceID else { return nil }
        let target = remote.target
        guard target.percentage > localProgression + 0.005 else { return nil }
        let name = remote.device.isEmpty ? "KOReader" : "KOReader (\(remote.device))"
        return (target, name)
    }

    /// Отправить место: при закрытии книги и когда приложение уходит в фон.
    public func push(_ record: BookRecord, spineIndex: Int, progression: Double) async {
        guard isActive, let client, let document = await documentID(for: record) else { return }
        let progress = KOSyncProgress(
            document: document,
            progress: KOReaderXPointer.progress(format: record.format, spineIndex: spineIndex, percentage: progression),
            percentage: (progression * 10_000).rounded() / 10_000,
            device: device.name, deviceID: deviceID
        )
        do {
            try await client.push(progress)
        } catch {
            status = .failed(error.localizedDescription)
        }
    }

    /// id документа — как у KOReader: MD5 кусков файла или MD5 имени файла.
    /// Имени нет у книг, добавленных до этой версии, — тогда по содержимому.
    func documentID(for record: BookRecord) async -> String? {
        if let cached = digests[record.id] { return cached }
        let digest: String?
        if method == .fileName, let name = record.originalFileName {
            digest = KOReaderDigest.fileNameMD5(name)
        } else {
            let url = await store.fileURL(for: record)
            digest = await Task.detached(priority: .utility) { try? KOReaderDigest.partialMD5(ofFile: url) }.value
        }
        if let digest { digests[record.id] = digest }
        return digest
    }
}
