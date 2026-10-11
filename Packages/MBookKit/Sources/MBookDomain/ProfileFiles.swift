import Foundation

extension Notification.Name {
    /// Изменилось что-то из профиля (ADR-074): каталоги, источники, подписки, пресеты,
    /// место в потоковом комиксе. Синхронизация профиля ждёт несколько секунд и идёт.
    /// Слияние с другими устройствами само его не шлёт — иначе проходы шли бы по кругу.
    public static let profileStoreChanged = Notification.Name("MBookProfileStoreChanged")
}

/// Файлы хранилищ профиля: JSON с датами ISO 8601 и метки удаления рядом со списком.
public enum ProfileFiles {
    public static func read<T: Decodable>(_ type: T.Type, from url: URL) -> T? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(type, from: data)
    }

    public static func write<T: Encodable>(_ value: T, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoder.encode(value).write(to: url, options: .atomic)
    }

    /// Правка пользователя — синхронизации профиля пора пройти.
    public static func announce() {
        NotificationCenter.default.post(name: .profileStoreChanged, object: nil)
    }

    /// Папка данных приложения — та же, что `LibraryStore.defaultRoot()`: для хранилищ
    /// профиля, которые о библиотеке не знают.
    public static func defaultRoot() -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MBook", isDirectory: true)
    }
}
