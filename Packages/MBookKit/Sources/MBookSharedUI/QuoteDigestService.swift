import Foundation
import MBookDomain
import MBookLibrary
import UserNotifications

/// «Подборка дня» из цитат библиотеки: сегодняшняя (записывается как показанная),
/// план на неделю — для виджета и уведомлений, «реже» и «никогда». История
/// показов — файл этого устройства рядом с библиотекой; с включённой
/// синхронизацией она сливается с историей других устройств профилем (ADR-074).
@MainActor
public enum QuoteDigestService {
    public struct Item: Identifiable, Hashable, Sendable {
        public let highlight: Highlight
        public let book: BookRecord
        public var id: UUID { highlight.id }
    }

    public struct Day: Sendable {
        public let key: String
        public let items: [Item]
    }

    static var historyURL: URL { LibraryStore.defaultRoot().appendingPathComponent("quote-digest.json") }

    private static func pool(_ store: LibraryStore) async -> (candidates: [QuoteDigest.Candidate], items: [UUID: Item]) {
        var candidates: [QuoteDigest.Candidate] = []
        var items: [UUID: Item] = [:]
        for book in await store.books() {
            for highlight in await store.annotations(for: book.id).highlights where highlight.text.count <= QuoteDigest.maxLength {
                candidates.append(QuoteDigest.Candidate(highlight, bookID: book.id))
                items[highlight.id] = Item(highlight: highlight, book: book)
            }
        }
        return (QuoteDigest.filtered(candidates, tags: tags), items)
    }

    /// Подборка только из цитат с этими тегами (ADR-072); пусто — из всех. Настройка
    /// устройства, как и время уведомления.
    public static var tags: [String] {
        get { UserDefaults.standard.stringArray(forKey: "digest.tags") ?? [] }
        set {
            let normalized = HighlightTags.normalized(newValue)
            guard normalized != tags else { return }
            UserDefaults.standard.set(normalized, forKey: "digest.tags")
            // Сегодняшняя подборка собрана из прежнего набора — соберётся заново.
            var history = QuoteDigest.load(from: historyURL)
            history.days[QuoteDigest.dayKey(Date())] = nil
            try? QuoteDigest.save(history, to: historyURL)
        }
    }

    /// Подборка на сегодня; первый вызов за день записывает её в историю.
    public static func today(_ store: LibraryStore, now: Date = Date()) async -> [Item] {
        await plan(store, days: 1, now: now).first?.items ?? []
    }

    /// Сегодня (записывается) и следующие дни (только расчёт).
    public static func plan(_ store: LibraryStore, days: Int, now: Date = Date()) async -> [Day] {
        let (candidates, items) = await pool(store)
        var history = QuoteDigest.load(from: historyURL)
        let key = QuoteDigest.dayKey(now)
        if history.days[key] == nil, !candidates.isEmpty {
            history.record(QuoteDigest.select(candidates, history: history, on: now), day: key)
            try? QuoteDigest.save(history, to: historyURL)
        }
        return QuoteDigest.plan(candidates, history: history, from: now, days: days).map { day in
            Day(key: day.day, items: day.ids.compactMap { items[$0] })
        }
    }

    public static func frequency(of id: UUID) -> QuoteDigest.Frequency {
        QuoteDigest.load(from: historyURL).frequency(of: id)
    }

    public static func setFrequency(_ frequency: QuoteDigest.Frequency, for id: UUID) {
        var history = QuoteDigest.load(from: historyURL)
        history.setFrequency(frequency, for: id)
        try? QuoteDigest.save(history, to: historyURL)
        ProfileFiles.announce()
    }

    /// Пересчитать план и переставить уведомления — после правки цитат, смены
    /// настройки, при уходе приложения в фон.
    @discardableResult
    public static func refresh(_ store: LibraryStore) async -> [Day] {
        let days = await plan(store, days: QuoteDigestNotifier.daysAhead)
        await QuoteDigestNotifier.reschedule(days)
        return days
    }
}

/// Уведомление «Подборка дня» в выбранное время. По умолчанию выключено.
/// Содержимое у каждого дня своё (первая цитата подборки), поэтому это не одно
/// повторяющееся уведомление, а неделя вперёд — план переставляется при каждом
/// открытии и уходе в фон.
@MainActor
public enum QuoteDigestNotifier {
    static let daysAhead = 7
    private static let prefix = "quote-digest-"

    public static var isEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: "digest.notify") }
        set { UserDefaults.standard.set(newValue, forKey: "digest.notify") }
    }

    /// Минуты от полуночи; по умолчанию 9:00.
    public static var minutes: Int {
        get { UserDefaults.standard.object(forKey: "digest.minutes") as? Int ?? 9 * 60 }
        set { UserDefaults.standard.set(newValue, forKey: "digest.minutes") }
    }

    public static func requestPermission() async -> Bool {
        (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])) ?? false
    }

    static func reschedule(_ days: [QuoteDigestService.Day], now: Date = Date(), calendar: Calendar = .current) async {
        let center = UNUserNotificationCenter.current()
        let old = await center.pendingNotificationRequests().map(\.identifier).filter { $0.hasPrefix(prefix) }
        center.removePendingNotificationRequests(withIdentifiers: old)
        guard isEnabled else { return }
        for day in days {
            guard let first = day.items.first, let date = fireDate(day.key, calendar: calendar), date > now else { continue }
            let content = UNMutableNotificationContent()
            content.title = String(localized: "Подборка дня")
            let text = first.highlight.text.count > 160 ? String(first.highlight.text.prefix(160)) + "…" : first.highlight.text
            content.body = "«\(text)» — \(first.book.title)"
            if day.items.count > 1 {
                content.subtitle = String(localized: "Цитат в подборке: \(day.items.count)")
            }
            content.userInfo = ["digest": true]
            let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: date)
            let request = UNNotificationRequest(
                identifier: prefix + day.key, content: content,
                trigger: UNCalendarNotificationTrigger(dateMatching: parts, repeats: false)
            )
            try? await center.add(request)
        }
    }

    static func fireDate(_ key: String, calendar: Calendar) -> Date? {
        let parts = key.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        return calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2], hour: minutes / 60, minute: minutes % 60))
    }
}

/// Нажали на уведомление: подборку открывает полка. Уведомления об обновлениях
/// просто открывают приложение, как и раньше; на экране — показываются баннером.
public final class NotificationRouter: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {
    public static let shared = NotificationRouter()

    /// Ставится при запуске: нажатие на уведомление при холодном старте приходит сразу.
    /// Уведомление о новых главах серий — с действием «Догрузить» (ADR-127).
    static let newChaptersCategory = "newChapters"
    static let downloadChaptersAction = "downloadChapters"

    public static func install() {
        UNUserNotificationCenter.current().delegate = shared
        let download = UNNotificationAction(
            identifier: downloadChaptersAction, title: String(localized: "Догрузить"), options: [.foreground]
        )
        UNUserNotificationCenter.current().setNotificationCategories([
            UNNotificationCategory(identifier: newChaptersCategory, actions: [download], intentIdentifiers: []),
        ])
        // Напоминание дневника чтения ждёт конца сессий (ADR-094).
        Task { @MainActor in DiaryReminder.install() }
    }

    public func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let info = response.notification.request.content.userInfo
        // «Догрузить» — новые главы серий в очередь на полку; приложение уже открылось.
        if response.actionIdentifier == Self.downloadChaptersAction, let ids = info["newChapterSeries"] as? [String] {
            await MainActor.run { UpdateCenter.requestChapterDownload(ids.compactMap(UUID.init(uuidString:))) }
            return
        }
        // «Сегодня в книге» (ADR-102) — открыть книгу на пришедшем фрагменте.
        if await RealTimeReminders.handle(info) { return }
        // «Давно не читали…» (ADR-089) — открыть книгу; карточка напомнит, что было.
        if let id = (info["returnBook"] as? String).flatMap(UUID.init(uuidString:)) {
            await MainActor.run { IntentRouter.shared.openBook = id }
            return
        }
        // Напоминание о сроке (ADR-088): открыть книгу, которую ещё не дочитали сегодня.
        if let id = (info["deadlineBook"] as? String).flatMap(UUID.init(uuidString:)) {
            await MainActor.run { IntentRouter.shared.openBook = id }
            return
        }
        // Новинки (ADR-116) — открыть «Новое для вас».
        if info["newReleases"] as? Bool == true {
            await MainActor.run { IntentRouter.shared.showNewReleases = true }
            return
        }
        let isDigest = info["digest"] as? Bool == true
        guard isDigest else { return }
        await MainActor.run { IntentRouter.shared.showDigest = true }
    }

    public func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        // Фокус приглушил этот вид уведомлений: без баннера и звука, в списке — остаётся.
        let kind = (notification.request.content.userInfo["kind"] as? String).flatMap(FocusFilter.Notice.init(rawValue:))
        if let kind, FocusFilterStore.load()?.mutes(kind) == true { return [.list] }
        return [.banner, .list]
    }
}
