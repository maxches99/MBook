import Foundation
import MBookTypeset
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
    /// Умная полка, которую открыть на полке (команда «Открыть умную полку», ADR-082).
    public var openSmartShelf: UUID?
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
    /// Место из поиска по библиотеке: книга открывается на нём, совпадение
    /// подсвечено, как у поиска внутри книги.
    public var textJump: LibrarySearchJump?
    /// Открыть «Подборку дня» — нажали на уведомление.
    public var showDigest = false
    /// Открыть словарик — нажали на виджет «Слово дня».
    public var showVocabulary = false
    /// Открыть поиск по тексту книг — ⌘⇧F на Mac.
    public var showTextSearch = false
    /// Открыть «Новое для вас» — нажали на уведомление о новинках (ADR-116).
    public var showNewReleases = false

    public init() {}

    public func takeOpenBook() -> UUID? {
        defer { openBook = nil }
        return openBook
    }

    public func takeOpenSmartShelf() -> UUID? {
        defer { openSmartShelf = nil }
        return openSmartShelf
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

    public func takeShowVocabulary() -> Bool {
        defer { showVocabulary = false }
        return showVocabulary
    }

    public func takeShowTextSearch() -> Bool {
        defer { showTextSearch = false }
        return showTextSearch
    }

    public func takeShowNewReleases() -> Bool {
        defer { showNewReleases = false }
        return showNewReleases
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

    /// Забрать место из поиска по библиотеке, если оно для этой книги.
    public func takeTextJump(for bookID: UUID) -> LibrarySearchJump? {
        guard let jump = textJump, jump.bookID == bookID else { return nil }
        textJump = nil
        return jump
    }

    public func takeReadAloud() -> Int? {
        defer { readAloudMinutes = nil }
        return readAloudMinutes
    }
}

/// Куда открыть книгу из поиска по библиотеке.
public struct LibrarySearchJump: Equatable, Sendable {
    public let id = UUID()
    public let bookID: UUID
    /// Место в тексте главы — для обычной читалки.
    public let hit: SearchHit
    /// Найденное слово как в книге: DjVu и PDF подсвечивают его на странице.
    public let text: String

    public init(bookID: UUID, hit: SearchHit, text: String) {
        self.bookID = bookID
        self.hit = hit
        self.text = text
    }
}
