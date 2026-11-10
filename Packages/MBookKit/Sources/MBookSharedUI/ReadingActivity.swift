#if os(iOS)
import ActivityKit
import Foundation

/// Live Activity «Читаю»: книга, глава, сколько до конца главы — на экране
/// блокировки и в Dynamic Island, пока книга открыта. Удобно при чтении вслух.
public struct ReadingActivityAttributes: ActivityAttributes {
    public struct ContentState: Codable, Hashable, Sendable {
        public var chapter: String
        public var progression: Double
        public var minutesLeftInChapter: Int?
        public var isSpeaking: Bool
        /// Бумажная книга по таймеру (ADR-119): счётчик вместо главы.
        public var paper: PaperActivityState?

        public init(chapter: String, progression: Double, minutesLeftInChapter: Int?, isSpeaking: Bool,
                    paper: PaperActivityState? = nil) {
            self.chapter = chapter
            self.progression = progression
            self.minutesLeftInChapter = minutesLeftInChapter
            self.isSpeaking = isSpeaking
            self.paper = paper
        }
    }

    public let bookID: UUID
    public let title: String
    public let author: String

    public init(bookID: UUID, title: String, author: String) {
        self.bookID = bookID
        self.title = title
        self.author = author
    }
}

/// Таймер «Читаю бумагу» в Live Activity: идёт — счётчик от `timerStart` считает система,
/// обновлять активность каждую секунду не нужно; на паузе — стоящее время числом.
public struct PaperActivityState: Codable, Hashable, Sendable {
    public var timerStart: Date?
    public var elapsed: Double
    public var page: Int?
    public var pageCount: Int?

    public init(timerStart: Date?, elapsed: Double, page: Int?, pageCount: Int?) {
        self.timerStart = timerStart
        self.elapsed = elapsed
        self.page = page
        self.pageCount = pageCount
    }
}

/// Одна активность на открытую книгу. Обновления — не чаще раза в 15 секунд:
/// у системы на них бюджет.
@MainActor
public final class ReadingActivityController {
    private var activity: Activity<ReadingActivityAttributes>?
    private var lastUpdate = Date.distantPast
    private var pending: ReadingActivityAttributes.ContentState?

    public init() {}

    public static var isEnabled: Bool {
        get { UserDefaults.standard.object(forKey: "liveActivity.enabled") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "liveActivity.enabled") }
    }

    public func start(bookID: UUID, title: String, author: String, state: ReadingActivityAttributes.ContentState) {
        guard Self.isEnabled, activity == nil, ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        activity = try? Activity.request(
            attributes: ReadingActivityAttributes(bookID: bookID, title: title, author: author),
            content: .init(state: state, staleDate: nil)
        )
        lastUpdate = Date()
    }

    public func update(_ state: ReadingActivityAttributes.ContentState, force: Bool = false) {
        guard let activity else { return }
        guard force || Date().timeIntervalSince(lastUpdate) >= 15 else {
            pending = state
            return
        }
        lastUpdate = Date()
        pending = nil
        // Activity в этом SDK не помечена Sendable, но обновлять её можно из любого потока.
        nonisolated(unsafe) let target = activity
        Task.detached { await target.update(.init(state: state, staleDate: nil)) }
    }

    public func end() {
        guard let activity else { return }
        let final = pending
        self.activity = nil
        nonisolated(unsafe) let target = activity
        Task.detached { await target.end(final.map { .init(state: $0, staleDate: nil) }, dismissalPolicy: .immediate) }
    }
}
#endif
