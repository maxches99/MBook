import CoreGraphics
import Foundation
import MBookLibrary
import MBookTypeset

/// Настройки клуба на этом устройстве (ADR-098): папка (закладка с правом доступа,
/// как у синхронизации и общей полки), кто я и делюсь ли цитатами. Живут в
/// UserDefaults; закладка на папку в резервную копию не попадает (ADR-095 — ключи
/// с «bookmark» не переносятся).
public enum BookClubSettings {
    enum Keys {
        static let folder = "club.folderBookmark"
        static let member = "club.member"
        static let shareMine = "club.shareMine"
        /// Тот же id устройства, что у синхронизации ADR-027 и общей полки.
        static let device = "sync.deviceID"
    }

    public static func folderURL(defaults: UserDefaults = .standard) -> URL? {
        guard let data = defaults.data(forKey: Keys.folder) else { return nil }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &stale) else { return nil }
        if stale, let fresh = try? url.bookmarkData() { defaults.set(fresh, forKey: Keys.folder) }
        return url
    }

    /// false — закладку на папку сделать не удалось.
    @discardableResult
    public static func setFolder(_ url: URL, defaults: UserDefaults = .standard) -> Bool {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        #if os(macOS)
        let options: URL.BookmarkCreationOptions = []
        #else
        let options: URL.BookmarkCreationOptions = .minimalBookmark
        #endif
        guard let bookmark = try? url.bookmarkData(options: options, includingResourceValuesForKeys: nil, relativeTo: nil) else { return false }
        defaults.set(bookmark, forKey: Keys.folder)
        return true
    }

    public static func leave(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: Keys.folder)
    }

    public static func isConfigured(defaults: UserDefaults = .standard) -> Bool {
        defaults.data(forKey: Keys.folder) != nil
    }

    /// Кто я в клубе. Первый раз — имя из «Обмена заметками» (ADR-063) или `fallbackName`.
    public static func me(fallbackName: String = "", defaults: UserDefaults = .standard) -> ClubMember {
        if let data = defaults.data(forKey: Keys.member), let member = try? JSONDecoder.clubISO.decode(ClubMember.self, from: data) {
            return member
        }
        let member = ClubMember(name: SharingProfile.senderName(defaults: defaults) ?? fallbackName)
        setMe(member, defaults: defaults)
        return member
    }

    public static func setMe(_ member: ClubMember, defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder.clubISO.encode(member) { defaults.set(data, forKey: Keys.member) }
    }

    /// Делиться цитатами и заметками закладок. По умолчанию — да: вступить в клуб
    /// и значит делиться. Ответы и реакции уходят всегда.
    public static func shareMine(defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: Keys.shareMine) as? Bool ?? true
    }

    public static func setShareMine(_ value: Bool, defaults: UserDefaults = .standard) {
        defaults.set(value, forKey: Keys.shareMine)
    }

    public static func deviceID(defaults: UserDefaults = .standard) -> String {
        if let id = defaults.string(forKey: Keys.device) { return id }
        let id = UUID().uuidString
        defaults.set(id, forKey: Keys.device)
        return id
    }

    /// Проход с доступом к папке; папки нет — nil. Настройки читаются на главном
    /// потоке, сам проход — в фоне.
    @MainActor
    public static func withEngine<T: Sendable>(
        store: LibraryStore, defaults: UserDefaults = .standard, _ work: @escaping @Sendable (BookClubEngine) async throws -> T
    ) async throws -> T? {
        guard let folder = folderURL(defaults: defaults) else { return nil }
        let engine = BookClubEngine(store: store, transport: FolderBookClubTransport(root: folder), me: me(defaults: defaults),
                                    deviceID: deviceID(defaults: defaults), shareMine: shareMine(defaults: defaults))
        return try await Task.detached {
            let accessed = folder.startAccessingSecurityScopedResource()
            defer { if accessed { folder.stopAccessingSecurityScopedResource() } }
            return try await work(engine)
        }.value
    }
}

/// Цвет друга на странице: те же восемь оттенков, что у кружков общей полки;
/// на тёмном фоне светлее.
public enum ClubPalette {
    static let light: [(CGFloat, CGFloat, CGFloat)] = [
        (0.0, 0.48, 1.0), (0.2, 0.7, 0.3), (1.0, 0.58, 0.0), (1.0, 0.18, 0.33),
        (0.69, 0.32, 0.87), (0.19, 0.69, 0.78), (0.95, 0.23, 0.19), (0.35, 0.34, 0.84),
    ]

    public static func color(_ index: Int, in theme: ReaderTheme, alpha: CGFloat = 1) -> CGColor {
        let rgb = light[((index % light.count) + light.count) % light.count]
        if theme.isDarkContent {
            return CGColor(red: rgb.0 + (1 - rgb.0) * 0.3, green: rgb.1 + (1 - rgb.1) * 0.3, blue: rgb.2 + (1 - rgb.2) * 0.3, alpha: alpha)
        }
        return CGColor(red: rgb.0, green: rgb.1, blue: rgb.2, alpha: alpha)
    }
}

extension JSONDecoder {
    static var clubISO: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

extension JSONEncoder {
    static var clubISO: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }
}
