import Foundation
import Observation

/// «Что почитать» (ADR-121) → полка и читалка: открыть лист подбора (Siri, Команды, меню
/// Mac) и какие книги открыть с карточкой «Напомнить перед чтением» (ADR-089). Отдельно от
/// `IntentRouter`: у подбора свои команды, а читалка спрашивает только про напоминание.
@MainActor
@Observable
public final class ReadNextRouter {
    public static let shared = ReadNextRouter()

    /// Показать лист «Что почитать».
    public var showSheet = false
    /// Брошенные книги, открытые из подбора: читалка покажет напоминание, даже если
    /// перерыв короче порога из настроек.
    @ObservationIgnored private var reminders: Set<UUID> = []

    public init() {}

    public func takeShowSheet() -> Bool {
        defer { showSheet = false }
        return showSheet
    }

    public func remindBeforeReading(_ bookID: UUID) {
        reminders.insert(bookID)
    }

    /// Открыть ли эту книгу с напоминанием — один раз.
    public func takeReminder(for bookID: UUID) -> Bool {
        reminders.remove(bookID) != nil
    }
}
