import Foundation
import MBookDomain
import MBookLibrary
import MBookReader
import SwiftUI
import UserNotifications

/// «Книга в реальном времени» (ADR-102): уведомления скользящим окном, лист включения
/// с предпросмотром, закрытая страница в читалке, плашка «Сегодня в книге» на полке.
/// Всё общее для iOS и Mac.

// MARK: - Уведомления

/// Уведомления о фрагментах: ближайшие `RealTimeNotices.window` по всем книгам. Окно
/// переставляется при каждой публикации виджетов (запуск полки, уход в фон, закрытие
/// книги) и при включении режима — очередь не упирается в предел iOS в 64 ожидающих.
@MainActor
public enum RealTimeReminders {
    public static var isEnabled: Bool {
        get { UserDefaults.standard.object(forKey: "realtime.notify") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "realtime.notify") }
    }

    /// Минуты от полуночи; по умолчанию 8:00 — письмо к утреннему кофе.
    public static var minutes: Int {
        get { UserDefaults.standard.object(forKey: "realtime.minutes") as? Int ?? 8 * 60 }
        set { UserDefaults.standard.set(newValue, forKey: "realtime.minutes") }
    }

    public static func refresh(_ store: LibraryStore, now: Date = Date()) async {
        guard ReturnReminder.isAvailable else { return }
        let center = UNUserNotificationCenter.current()
        let pending = await center.pendingNotificationRequests().map(\.identifier)
        var wanted: [RealTimeNotice] = []
        if isEnabled {
            let books = await store.realTimeBooks(today: DayStamp(now))
            let pace = ReadingStats.charactersPerSecond(await store.readingSessions()) ?? ReadingProfile.defaultPace
            wanted = RealTimeNotices.plan(books.map { .init(id: $0.book.id, title: $0.book.title, edition: $0.edition) },
                                          minutes: minutes, now: now, charactersPerSecond: pace)
        }
        let diff = RealTimeNotices.diff(pending: pending, wanted: wanted)
        if !diff.remove.isEmpty { center.removePendingNotificationRequests(withIdentifiers: diff.remove) }
        for notice in diff.add {
            let content = UNMutableNotificationContent()
            content.title = notice.title
            content.body = notice.body
            content.sound = .default
            content.userInfo = [
                "realtimeBook": notice.bookID.uuidString,
                "realtimeSpine": notice.locator.spineIndex,
                "realtimeOffset": notice.locator.characterOffset,
            ]
            let parts = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: notice.fireDate)
            let request = UNNotificationRequest(identifier: notice.id, content: content,
                                                trigger: UNCalendarNotificationTrigger(dateMatching: parts, repeats: false))
            try? await center.add(request)
        }
    }

    /// Нажали на уведомление: книга открывается на фрагменте.
    nonisolated static func handle(_ info: [AnyHashable: Any]) async -> Bool {
        guard let id = (info["realtimeBook"] as? String).flatMap(UUID.init(uuidString:)) else { return false }
        let spine = info["realtimeSpine"] as? Int ?? 0
        let offset = info["realtimeOffset"] as? Int ?? 0
        await MainActor.run {
            IntentRouter.shared.handoff = HandoffJump(bookID: id, locator: ReadingLocator(spineIndex: spine, characterOffset: offset))
            IntentRouter.shared.openBook = id
        }
        return true
    }
}

/// Время доставки и выключатель уведомлений — в настройках и в листе включения.
public struct RealTimeReminderSettings: View {
    let store: LibraryStore
    @State private var enabled = RealTimeReminders.isEnabled
    @State private var time = QuoteDigestSettingsSection.date(minutes: RealTimeReminders.minutes)
    @State private var denied = false

    public init(store: LibraryStore) {
        self.store = store
    }

    public var body: some View {
        Toggle("Присылать уведомления", isOn: $enabled)
            .onChange(of: enabled) { _, value in
                Task {
                    if value, !(await QuoteDigestNotifier.requestPermission()) {
                        denied = true
                        enabled = false
                        return
                    }
                    RealTimeReminders.isEnabled = value
                    await RealTimeReminders.refresh(store)
                }
            }
        if enabled {
            DatePicker("Время доставки", selection: $time, displayedComponents: .hourAndMinute)
                .onChange(of: time) { _, value in
                    let parts = Calendar.current.dateComponents([.hour, .minute], from: value)
                    RealTimeReminders.minutes = (parts.hour ?? 8) * 60 + (parts.minute ?? 0)
                    Task { await RealTimeReminders.refresh(store) }
                }
        }
        if denied {
            Text("Уведомления для MBook выключены в настройках системы.").font(.caption).foregroundStyle(.secondary)
        }
    }
}

extension DayStamp {
    /// «5 мая», а не в этом году — «5 мая 2027».
    func label(today: DayStamp) -> String {
        guard let date = date(minutes: 12 * 60) else { return key }
        return year == today.year
            ? date.formatted(.dateTime.day().month(.wide))
            : date.formatted(.dateTime.day().month(.wide).year())
    }
}

// MARK: - Лист включения

/// Найти даты, выбрать, как приходить, посмотреть расписание, включить.
public struct RealTimeSetupView: View {
    let controller: RealTimeController
    let store: LibraryStore
    @State private var mode: RealTimeMode = .today
    @State private var picked = false
    @Environment(\.dismiss) private var dismiss

    public init(controller: RealTimeController, store: LibraryStore) {
        self.controller = controller
        self.store = store
    }

    public var body: some View {
        NavigationStack {
            Form {
                if let analysis = controller.analysis {
                    Section {
                        Text(analysis.message)
                            .fixedSize(horizontal: false, vertical: true)
                    } footer: {
                        Text("Романы в письмах и дневниках приходят частями в те дни, которыми помечены. Страницы из будущего закрыты до своего дня.")
                    }
                    if !modes(analysis).isEmpty {
                        Section("Как приходить") {
                            Picker("Как приходить", selection: $mode) {
                                ForEach(modes(analysis), id: \.self) { mode in
                                    Text(title(mode)).tag(mode)
                                }
                            }
                            .pickerStyle(.inline)
                            .labelsHidden()
                        }
                        if let preview = controller.preview(mode) {
                            Section("Расписание") { previewRows(preview) }
                        }
                        Section("Уведомления") { RealTimeReminderSettings(store: store) }
                    }
                    if controller.isOn {
                        Section {
                            Button("Выключить", role: .destructive) {
                                Task {
                                    await controller.stop()
                                    await RealTimeReminders.refresh(store)
                                    dismiss()
                                }
                            }
                        } footer: {
                            Text("Книга откроется вся; уведомления о ней больше не придут.")
                        }
                    }
                } else {
                    HStack(spacing: 12) {
                        ProgressView()
                        Text("Ищу даты в тексте…").foregroundStyle(.secondary)
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Книга в реальном времени")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Отмена") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(controller.isOn ? String(localized: "Сохранить") : String(localized: "Начать")) {
                        Task {
                            await controller.start(mode)
                            await RealTimeReminders.refresh(store)
                            dismiss()
                        }
                    }
                    .disabled(controller.fragments(for: mode) == nil)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 520)
        #endif
        .task {
            let analysis = await controller.analyze()
            guard !picked else { return }
            picked = true
            if let edition = controller.edition {
                mode = edition.mode
            } else {
                mode = analysis.suggestsDates ? .today : (analysis.canUseChapters ? .chapters : .today)
            }
        }
    }

    private func modes(_ analysis: RealTimeAnalysis) -> [RealTimeMode] {
        var modes: [RealTimeMode] = []
        if analysis.canUseDates {
            modes += [.calendar]
            if controller.canCatchUp() { modes.append(.catchUp) }
            modes.append(.today)
        }
        if analysis.canUseChapters { modes.append(.chapters) }
        return modes
    }

    private func title(_ mode: RealTimeMode) -> String {
        switch mode {
        case .calendar: String(localized: "По календарю книги")
        case .catchUp: String(localized: "По календарю, с того, что уже наступило")
        case .today: String(localized: "Начать сегодня")
        case .chapters: String(localized: "По главе в день")
        }
    }

    @ViewBuilder
    private func previewRows(_ preview: RealTimePreview) -> some View {
        let today = controller.today
        LabeledContent("Фрагментов", value: "\(preview.fragments)")
        LabeledContent("Дней", value: "\(preview.days)")
        if preview.first > today {
            LabeledContent("Первый", value: String(localized: "\(preview.first.label(today: today)), через \(today.days(to: preview.first)) дн."))
        } else if preview.openToday > 0 {
            LabeledContent("Открыто сразу", value: "\(preview.openToday)")
        }
        if let index = preview.nextIndex, let day = preview.nextDay, day != preview.first,
           let fragment = controller.fragments(for: mode)?[index] {
            LabeledContent("Ближайший", value: day.label(today: today))
            if !fragment.label.isEmpty {
                Text(fragment.label).font(.caption).foregroundStyle(.secondary)
            }
        }
        LabeledContent("Последний", value: preview.last.label(today: today))
    }
}

// MARK: - Закрытая страница

/// Поверх страницы дальше открытого: «Откроется 5 мая», «Не ждать», «Вернуться».
public struct RealTimeLockView: View {
    let lock: RealTimeController.Lock
    let today: DayStamp
    let onOpen: () -> Void
    let onBack: (() -> Void)?

    public init(lock: RealTimeController.Lock, today: DayStamp, onOpen: @escaping () -> Void, onBack: (() -> Void)?) {
        self.lock = lock
        self.today = today
        self.onOpen = onOpen
        self.onBack = onBack
    }

    public var body: some View {
        ZStack {
            Rectangle().fill(.regularMaterial).ignoresSafeArea()
            VStack(spacing: 14) {
                Image(systemName: "envelope.badge.clock")
                    .font(.system(size: 40))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text("Откроется \(lock.day.label(today: today))")
                    .font(.title3.weight(.semibold))
                    .multilineTextAlignment(.center)
                if !lock.label.isEmpty {
                    Text(lock.label)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .lineLimit(3)
                }
                Text("Книга идёт в реальном времени: дальше — то, что ещё не наступило.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                VStack(spacing: 8) {
                    if let onBack {
                        Button(action: onBack) {
                            Text("Вернуться к открытому").frame(maxWidth: 260)
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    Button("Не ждать", action: onOpen)
                        .buttonStyle(.bordered)
                }
                .padding(.top, 6)
            }
            .padding(28)
            .frame(maxWidth: 420)
        }
        .transition(.opacity)
        .accessibilityAddTraits(.isModal)
    }
}

// MARK: - «Сегодня в книге» на полке

/// Плашка на полке, пока сегодня пришёл фрагмент: «Сегодня в „Дракуле“: Mina Murray's
/// Journal · 4 мин». Нажатие открывает книгу на фрагменте.
public struct RealTimeTodayBanner: View {
    let store: LibraryStore
    let insets: EdgeInsets
    let onOpen: (BookRecord) -> Void
    @State private var today = RealTimeToday(items: [])

    public init(store: LibraryStore, insets: EdgeInsets = EdgeInsets(), onOpen: @escaping (BookRecord) -> Void) {
        self.store = store
        self.insets = insets
        self.onOpen = onOpen
    }

    public var body: some View {
        // Стек есть всегда, даже пустой: у пустого `Group` задача не запустилась бы (ADR-083).
        VStack(spacing: 8) {
            ForEach(today.items) { item in
                Button {
                    if let first = item.fragments.first {
                        IntentRouter.shared.handoff = HandoffJump(bookID: item.book.id, locator: first.locator)
                    }
                    onOpen(item.book)
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "envelope.open")
                            .font(.title3)
                            .foregroundStyle(Color.accentColor)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Сегодня в «\(item.book.title)»").font(.subheadline.weight(.semibold)).lineLimit(1)
                            Text(item.text).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer(minLength: 8)
                        Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                    }
                    .padding(12)
                    .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(today.items.isEmpty ? EdgeInsets() : insets)
        .task { await load() }
        .onReceive(NotificationCenter.default.publisher(for: .libraryBookStateChanged)) { _ in Task { await load() } }
    }

    private func load() async {
        today = await store.realTimeToday()
    }
}
