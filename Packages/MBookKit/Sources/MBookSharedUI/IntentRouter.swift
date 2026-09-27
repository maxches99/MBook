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
    /// Цитата, к которой перейти, когда книга откроется (из Spotlight).
    public var highlight: UUID?
    /// Место из Handoff: читалка этой книги переходит к нему, когда откроется
    /// (или сразу, если уже открыта).
    public var handoff: HandoffJump?
    /// Слово словарика, к которому перейти, когда книга откроется.
    public var word: UUID?
    /// Открыть «Подборку дня» — нажали на уведомление.
    public var showDigest = false

    public init() {}

    public func takeOpenBook() -> UUID? {
        defer { openBook = nil }
        return openBook
    }

    public func takeHighlight() -> UUID? {
        defer { highlight = nil }
        return highlight
    }

    public func takeWord() -> UUID? {
        defer { word = nil }
        return word
    }

    public func takeShowDigest() -> Bool {
        defer { showDigest = false }
        return showDigest
    }

    /// Найденное в Spotlight: открыть книгу, а цитату — когда та загрузится.
    public func open(_ target: SpotlightIndexer.Target) {
        highlight = target.highlightID
        openBook = target.bookID
    }

    /// Забрать место из Handoff, если оно для этой книги.
    public func takeHandoff(for bookID: UUID) -> HandoffJump? {
        guard let jump = handoff, jump.bookID == bookID else { return nil }
        handoff = nil
        return jump
    }

    public func takeReadAloud() -> Int? {
        defer { readAloudMinutes = nil }
        return readAloudMinutes
    }
}
