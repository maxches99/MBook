import Foundation
import Observation

/// Команды и Siri → интерфейс: что открыть и надо ли сразу читать вслух.
/// Команда выполняется в процессе приложения, кладёт сюда намерение, а полка
/// и читалка его забирают — в том числе при холодном запуске.
@MainActor
@Observable
public final class IntentRouter {
    public static let shared = IntentRouter()

    /// Книга, которую попросили открыть.
    public var openBook: UUID?
    /// Читать вслух, как только книга откроется; значение — таймер сна в
    /// минутах (0 — без таймера).
    public var readAloudMinutes: Int?

    public init() {}

    public func takeOpenBook() -> UUID? {
        defer { openBook = nil }
        return openBook
    }

    public func takeReadAloud() -> Int? {
        defer { readAloudMinutes = nil }
        return readAloudMinutes
    }
}
