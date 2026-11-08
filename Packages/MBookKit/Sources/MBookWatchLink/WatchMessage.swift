import Foundation

/// Команда пульта с часов. Уходит через `sendMessage`, только когда iPhone
/// доступен: «пауза» через десять минут хуже, чем никакой.
public enum WatchCommand: Codable, Hashable, Sendable {
    case togglePlay
    /// Аудиокнига — на 30 секунд, чтение вслух — на предложение.
    case skip(forward: Bool)
    /// Глава аудиокниги: назад — в начало главы, а если она только началась, в предыдущую.
    case chapter(forward: Bool)
    case setRate(Double)
    case sleep(SleepRequest)
    /// Ничего не делать, только прислать свежий снимок в ответ.
    case refresh
    /// «Отметить момент» (ADR-117): закладка на звучащем и, по настройке, диктовка
    /// заметки; во время диктовки — закончить её. Прежний iPhone команду не разберёт
    /// и пропустит — кнопку часы показывают, только если снимок говорит `canMarkMoment`.
    case markMoment

    public enum SleepRequest: Codable, Hashable, Sendable {
        case minutes(Int)
        case endOfChapter
        case off
    }

    /// Шаг перемотки аудиокниги с часов — в обе стороны: на запястье мелкий
    /// шаг назад не нужен, а одинаковые кнопки легче запомнить.
    public static let skipSeconds: Double = 30
}

/// Ответ на слово дня: «помню» или «не помню». Идёт через `transferUserInfo` —
/// очередь доставит его, даже если iPhone сейчас далеко.
public struct WatchAnswer: Codable, Hashable, Sendable {
    public var wordID: UUID
    public var remembered: Bool
    /// Когда ответили — по нему iPhone не засчитает один ответ дважды.
    public var at: Date

    public init(wordID: UUID, remembered: Bool, at: Date) {
        self.wordID = wordID
        self.remembered = remembered
        self.at = at
    }
}

/// Словари WatchConnectivity: в них только plist-типы, поэтому всё содержимое —
/// JSON в `Data` под одним ключом, плюс номер версии. Часы и iPhone обновляются
/// не одновременно: сообщение чужой версии не разбираем, а не падаем на нём.
public enum WatchMessage: Equatable, Sendable {
    case snapshot(WatchSnapshot)
    case command(WatchCommand)
    case answer(WatchAnswer)
    /// Минуты с запястья, пока идёт «Следить за сном» (ADR-096). Новый вид:
    /// прежняя версия iPhone его не разберёт и просто пропустит.
    case sleep([WatchSleepSample])

    public static let version = 1

    private enum Key {
        static let version = "v"
        static let kind = "kind"
        static let body = "body"
    }

    private var kind: String {
        switch self {
        case .snapshot: "snapshot"
        case .command: "command"
        case .answer: "answer"
        case .sleep: "sleep"
        }
    }

    public func encoded() throws -> [String: Any] {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        let body: Data
        switch self {
        case .snapshot(let snapshot): body = try encoder.encode(snapshot)
        case .command(let command): body = try encoder.encode(command)
        case .answer(let answer): body = try encoder.encode(answer)
        case .sleep(let samples): body = try encoder.encode(samples)
        }
        return [Key.version: Self.version, Key.kind: kind, Key.body: body]
    }

    /// nil — не наше сообщение, чужая версия или испорченное содержимое.
    public static func decode(_ dictionary: [String: Any]) -> WatchMessage? {
        guard dictionary[Key.version] as? Int == version, let kind = dictionary[Key.kind] as? String,
              let body = dictionary[Key.body] as? Data else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        switch kind {
        case "snapshot": return (try? decoder.decode(WatchSnapshot.self, from: body)).map(WatchMessage.snapshot)
        case "command": return (try? decoder.decode(WatchCommand.self, from: body)).map(WatchMessage.command)
        case "answer": return (try? decoder.decode(WatchAnswer.self, from: body)).map(WatchMessage.answer)
        case "sleep": return (try? decoder.decode([WatchSleepSample].self, from: body)).map(WatchMessage.sleep)
        default: return nil
        }
    }

    /// Снимок в словарь контекста, не больше `limit` байт: если не влезает, сначала
    /// уходит обложка, потом цитаты дней после сегодняшнего. Лимит
    /// WatchConnectivity — около 65 КБ на сообщение; берём с запасом.
    public static func fitted(_ snapshot: WatchSnapshot, limit: Int = 48_000) throws -> [String: Any] {
        var snapshot = snapshot
        var message = try WatchMessage.snapshot(snapshot).encoded()
        func size(_ message: [String: Any]) -> Int { (message[Key.body] as? Data)?.count ?? 0 }
        if size(message) > limit, snapshot.playback?.cover != nil {
            snapshot.playback?.cover = nil
            message = try WatchMessage.snapshot(snapshot).encoded()
        }
        while size(message) > limit, snapshot.picks.count > 1 {
            snapshot.picks.removeLast()
            message = try WatchMessage.snapshot(snapshot).encoded()
        }
        return message
    }
}
