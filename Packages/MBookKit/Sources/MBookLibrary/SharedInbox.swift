import Foundation

/// Входящие от расширения «Поделиться»: расширение кладёт сюда файл или ссылку,
/// приложение забирает при следующем открытии. Живёт в общем контейнере App
/// Group — без него (сборка без подписи) входящих просто нет.
public enum SharedInbox {
    public static let groupID = "group.com.maxchesnikov.mbook"

    public enum Item: Sendable, Equatable {
        case file(URL)
        case link(URL)
        /// Ссылка на книгу «в „Хочу прочитать“»: не скачивать, а записать.
        case wish(URL)
    }

    public static var directory: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupID)?
            .appendingPathComponent("Inbox", isDirectory: true)
    }

    /// Ссылка — текстовым файлом `<id>.url`.
    public static func add(link: URL, in root: URL? = directory) throws {
        guard let root else { return }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data(link.absoluteString.utf8).write(to: root.appendingPathComponent("\(UUID().uuidString).url"))
    }

    /// Ссылка для «Хочу прочитать» — файлом `<id>.wish`.
    public static func add(wish: URL, in root: URL? = directory) throws {
        guard let root else { return }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data(wish.absoluteString.utf8).write(to: root.appendingPathComponent("\(UUID().uuidString).wish"))
    }

    /// Файл — копией в свою папку: имя сохраняем, по нему определяется формат.
    /// `name` — другое имя, если у копии от системы временное или не то расширение.
    public static func add(file: URL, named name: String? = nil, in root: URL? = directory) throws {
        guard let root else { return }
        let folder = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: file, to: folder.appendingPathComponent(name ?? file.lastPathComponent))
    }

    /// Всё, что лежит во входящих. Разобранное удаляется `remove(_:)`.
    public static func pending(in root: URL? = directory) -> [Item] {
        guard let root, let entries = try? FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.isDirectoryKey, .creationDateKey]
        ) else { return [] }
        let sorted = entries.sorted {
            let a = (try? $0.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
            let b = (try? $1.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
            return a < b
        }
        return sorted.compactMap { entry in
            if entry.pathExtension == "url" || entry.pathExtension == "wish" {
                guard let text = try? String(contentsOf: entry, encoding: .utf8), let url = URL(string: text) else { return nil }
                return entry.pathExtension == "wish" ? .wish(url) : .link(url)
            }
            if (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
               let file = try? FileManager.default.contentsOfDirectory(at: entry, includingPropertiesForKeys: nil).first {
                return .file(file)
            }
            return nil
        }
    }

    public static func remove(_ item: Item, in root: URL? = directory) {
        guard let root else { return }
        switch item {
        case .file(let url):
            try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
        case .link(let url), .wish(let url):
            let ext = if case .wish = item { "wish" } else { "url" }
            let entries = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
            for entry in entries where entry.pathExtension == ext {
                if (try? String(contentsOf: entry, encoding: .utf8)) == url.absoluteString {
                    try? FileManager.default.removeItem(at: entry)
                }
            }
        }
    }
}
