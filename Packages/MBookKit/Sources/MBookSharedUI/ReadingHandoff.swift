import Foundation
import MBookDomain
import MBookLibrary

/// Handoff: открытая книга объявляет себя, и на другом устройстве её можно
/// продолжить с того же места — из Dock на Mac или переключателя приложений.
///
/// id книги в библиотеках разный (каждое устройство заводит свой при импорте),
/// поэтому книга опознаётся по SHA-256 файла, как в синхронизации (ADR-027).
/// Место — наш `ReadingLocator`: у одного и того же файла главы и смещения
/// одинаковые на всех устройствах.
public enum ReadingHandoff {
    /// Объявлен в `NSUserActivityTypes` обоих приложений.
    public static let activityType = "com.maxchesnikov.mbook.reading"

    public struct Payload: Hashable, Sendable {
        public var bookID: UUID
        public var bookHash: String
        public var title: String
        public var locator: ReadingLocator

        public init(bookID: UUID, bookHash: String, title: String, locator: ReadingLocator) {
            self.bookID = bookID
            self.bookHash = bookHash
            self.title = title
            self.locator = locator
        }
    }

    private enum Keys {
        static let version = "v"
        static let bookID = "bookID"
        static let bookHash = "bookHash"
        static let title = "title"
        static let locator = "locator"
    }

    /// userInfo — только типы списка свойств: строки, числа, данные. Место —
    /// JSON того же `ReadingLocator`, что пишется в библиотеку.
    public static func userInfo(_ payload: Payload) -> [String: Any] {
        var info: [String: Any] = [
            Keys.version: 1,
            Keys.bookID: payload.bookID.uuidString,
            Keys.bookHash: payload.bookHash,
            Keys.title: payload.title,
        ]
        if let data = try? JSONEncoder().encode(payload.locator) { info[Keys.locator] = data }
        return info
    }

    public static func payload(from userInfo: [AnyHashable: Any]?) -> Payload? {
        guard let userInfo,
              let hash = userInfo[Keys.bookHash] as? String,
              let data = userInfo[Keys.locator] as? Data,
              let locator = try? JSONDecoder().decode(ReadingLocator.self, from: data) else { return nil }
        let id = (userInfo[Keys.bookID] as? String).flatMap(UUID.init(uuidString:)) ?? UUID()
        return Payload(bookID: id, bookHash: hash, title: userInfo[Keys.title] as? String ?? "", locator: locator)
    }

    /// Заполнить активность: SwiftUI зовёт это при каждом сдвиге места.
    public static func update(_ activity: NSUserActivity, with payload: Payload) {
        activity.title = payload.title
        activity.isEligibleForHandoff = true
        // В поиск и подсказки Siri не нужно: для этого есть Spotlight-индекс.
        activity.isEligibleForSearch = false
        activity.addUserInfoEntries(from: userInfo(payload))
        activity.requiredUserInfoKeys = [Keys.bookHash, Keys.locator]
        activity.needsSave = true
    }

    /// Книга на этом устройстве: по хешу файла, а если не нашлась — по id
    /// (тот же id бывает у книги, перенесённой вместе с библиотекой).
    public static func book(for payload: Payload, in books: [BookRecord]) -> BookRecord? {
        books.first { $0.contentHash == payload.bookHash } ?? books.first { $0.id == payload.bookID }
    }

    /// Книги нет — что сказать.
    public static func missingMessage(_ payload: Payload) -> String {
        let hint = String(localized: "Добавьте тот же файл — или включите «Переносить файлы книг» в настройках синхронизации.")
        let missing = payload.title.isEmpty
            ? String(localized: "Этой книги нет на этом устройстве.")
            : String(localized: "Книги «\(payload.title)» нет на этом устройстве.")
        return missing + " " + hint
    }
}

/// Переход по Handoff в уже открытую книгу — или в ту, что сейчас откроется.
public struct HandoffJump: Equatable, Sendable {
    public let id = UUID()
    public let bookID: UUID
    public let locator: ReadingLocator

    public init(bookID: UUID, locator: ReadingLocator) {
        self.bookID = bookID
        self.locator = locator
    }
}
