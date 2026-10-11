import MBookLibrary
import SwiftUI
import UserNotifications

/// «Дочитать к дате» (ADR-088): напоминание, редактор срока, строка в карточке,
/// плашка «Сегодня» на полке и её лист. Всё общее для iOS и Mac.

// MARK: - Напоминания

/// Напоминание в выбранное время, если план к сроку на сегодня не выполнен. Проверить
/// это в момент срабатывания нельзя (приложение не работает), поэтому неделя вперёд
/// переставляется при каждой публикации виджетов: дочитали сегодняшнее — сегодняшнее
/// напоминание снимается.
@MainActor
public enum DeadlineReminders {
    private static let prefix = "deadline-"

    public static var isEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: "deadline.notify") }
        set { UserDefaults.standard.set(newValue, forKey: "deadline.notify") }
    }

    /// Минуты от полуночи; по умолчанию 20:00 — вечером ещё есть время дочитать.
    public static var minutes: Int {
        get { UserDefaults.standard.object(forKey: "deadline.minutes") as? Int ?? 20 * 60 }
        set { UserDefaults.standard.set(newValue, forKey: "deadline.minutes") }
    }

    /// Пересчитать планы и переставить напоминания. Возвращает планы — для виджетов.
    @discardableResult
    public static func refresh(_ store: LibraryStore, now: Date = Date()) async -> DeadlineToday {
        let today = await store.deadlineToday(now: now)
        await reschedule(today, now: now)
        return today
    }

    static func reschedule(_ today: DeadlineToday, now: Date) async {
        let center = UNUserNotificationCenter.current()
        let old = await center.pendingNotificationRequests().map(\.identifier).filter { $0.hasPrefix(prefix) }
        if !old.isEmpty { center.removePendingNotificationRequests(withIdentifiers: old) }
        guard isEnabled, !today.active.isEmpty else { return }
        let calendar = Calendar.current
        for notice in DeadlineReminderPlan.notices(today, minutes: minutes, now: now, calendar: calendar) {
            let content = UNMutableNotificationContent()
            content.title = String(localized: "Чтение к сроку")
            content.body = notice.body
            content.userInfo = ["deadlineBook": notice.bookID.uuidString]
            let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: notice.fireDate)
            let request = UNNotificationRequest(
                identifier: prefix + notice.day, content: content,
                trigger: UNCalendarNotificationTrigger(dateMatching: parts, repeats: false)
            )
            try? await center.add(request)
        }
    }
}

/// Включить напоминание и выбрать время.
public struct DeadlineReminderSettings: View {
    let store: LibraryStore
    @State private var enabled = DeadlineReminders.isEnabled
    @State private var time = QuoteDigestSettingsSection.date(minutes: DeadlineReminders.minutes)
    @State private var denied = false

    public init(store: LibraryStore) {
        self.store = store
    }

    public var body: some View {
        Toggle("Напоминать, если не дочитали за день", isOn: $enabled)
            .onChange(of: enabled) { _, value in
                Task {
                    if value, !(await QuoteDigestNotifier.requestPermission()) {
                        denied = true
                        enabled = false
                        return
                    }
                    DeadlineReminders.isEnabled = value
                    await DeadlineReminders.refresh(store)
                }
            }
        if enabled {
            DatePicker("Время", selection: $time, displayedComponents: .hourAndMinute)
                .onChange(of: time) { _, value in
                    let parts = Calendar.current.dateComponents([.hour, .minute], from: value)
                    DeadlineReminders.minutes = (parts.hour ?? 20) * 60 + (parts.minute ?? 0)
                    Task { await DeadlineReminders.refresh(store) }
                }
        }
        if denied {
            Text("Уведомления для MBook выключены в настройках системы.").font(.caption).foregroundStyle(.secondary)
        }
    }
}

// MARK: - Редактор срока

/// Поставить, поменять или снять срок. Ниже — каким выйдет план, по своему темпу.
public struct DeadlineEditor: View {
    let store: LibraryStore
    let book: BookRecord
    /// Срок сохранён или снят: новое значение.
    let onChange: (ReadingDeadline?) -> Void

    @State private var date: Date
    @State private var days: Days
    @State private var custom: Set<Int>
    @State private var preview: DeadlinePlan?
    @Environment(\.dismiss) private var dismiss

    enum Days: Hashable { case every, weekdays, custom }

    public init(store: LibraryStore, book: BookRecord, onChange: @escaping (ReadingDeadline?) -> Void) {
        self.store = store
        self.book = book
        self.onChange = onChange
        let calendar = Calendar.current
        let initial = book.deadline?.date(calendar: calendar)
            ?? calendar.date(byAdding: .day, value: 14, to: calendar.startOfDay(for: Date())) ?? Date()
        _date = State(initialValue: initial)
        let weekdays = book.deadline?.weekdays
        _days = State(initialValue: weekdays == nil ? .every : (weekdays == ReadingDeadline.weekdaysOnly ? .weekdays : .custom))
        _custom = State(initialValue: Set(weekdays ?? ReadingDeadline.weekdaysOnly))
    }

    private var weekdays: [Int]? {
        switch days {
        case .every: nil
        case .weekdays: ReadingDeadline.weekdaysOnly
        case .custom: custom.isEmpty ? nil : custom.sorted()
        }
    }

    private var draft: ReadingDeadline {
        ReadingDeadline(date: date, weekdays: weekdays, startProgression: book.progression)
    }

    public var body: some View {
        NavigationStack {
            Form {
                Section {
                    DatePicker("Дочитать к", selection: $date, in: Calendar.current.startOfDay(for: Date())...,
                               displayedComponents: .date)
                    Picker("Читать", selection: $days) {
                        Text("Каждый день").tag(Days.every)
                        Text("По будням").tag(Days.weekdays)
                        Text("В выбранные дни").tag(Days.custom)
                    }
                    if days == .custom { weekdayToggles }
                } footer: {
                    Text("План пересчитывается каждый день от того, где вы на самом деле: отстали — остаток делится на оставшиеся дни.")
                }
                Section("План") {
                    if let preview {
                        LabeledContent("В день", value: DeadlinePlan.plain(preview.dailyText))
                        LabeledContent("Дней чтения", value: "\(preview.readingDaysLeft)")
                        if preview.secondsPerBook == nil {
                            Text("Темп для этой книги пока не известен — план в процентах книги.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    } else {
                        ProgressView()
                    }
                }
                if book.deadline != nil {
                    Section {
                        Button("Снять срок", role: .destructive) {
                            Task {
                                await store.setDeadline(bookID: book.id, nil)
                                onChange(nil)
                                dismiss()
                            }
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle(book.deadline == nil ? String(localized: "Дочитать к сроку") : String(localized: "Срок"))
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Отмена") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Сохранить") {
                        let value = draft
                        Task {
                            await store.setDeadline(bookID: book.id, value)
                            onChange(value)
                            dismiss()
                        }
                    }
                }
            }
            .task(id: "\(date.timeIntervalSince1970)-\(weekdays ?? [])") {
                preview = await store.deadlinePlan(bookID: book.id, deadline: draft)
            }
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 440)
        #endif
    }

    /// Дни недели в порядке календаря пользователя (с понедельника в России).
    private var weekdayToggles: some View {
        let calendar = Calendar.current
        let symbols = calendar.shortWeekdaySymbols
        let order = (0..<7).map { (calendar.firstWeekday - 1 + $0) % 7 + 1 }
        return HStack(spacing: 6) {
            ForEach(order, id: \.self) { day in
                let on = custom.contains(day)
                Button {
                    if on { custom.remove(day) } else { custom.insert(day) }
                } label: {
                    Text(symbols[day - 1])
                        .font(.callout)
                        .frame(maxWidth: .infinity, minHeight: 30)
                        .background(on ? Color.accentColor.opacity(0.2) : Color.clear, in: RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(.borderless)
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
    }
}

// MARK: - Строка в карточке и панели

/// План книги одной-двумя строками: «до 31 октября · ≈23 мин в день · по плану» и
/// «Сегодня ещё 12 мин». Срок прошёл — что дальше: продлить на неделю или снять.
public struct DeadlineSummaryView: View {
    let store: LibraryStore
    let book: BookRecord
    /// Срок поменяли отсюда (продлили, сняли).
    var onChange: ((ReadingDeadline?) -> Void)?
    @State private var plan: DeadlinePlan?

    public init(store: LibraryStore, book: BookRecord, onChange: ((ReadingDeadline?) -> Void)? = nil) {
        self.store = store
        self.book = book
        self.onChange = onChange
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let plan {
                switch plan.status {
                case .overdue:
                    Text(plan.summary).font(.callout.weight(.medium))
                    Text("Прочитано \(Int((plan.progression * 100).rounded())) %. Продлить или снять срок?")
                        .font(.caption).foregroundStyle(.secondary)
                    HStack {
                        Button("Ещё неделя") { extend() }
                        Button("Снять", role: .destructive) { remove() }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                case .finished:
                    Text(DeadlinePlan.finishLine(plan.deadline) ?? plan.summary).font(.callout)
                default:
                    Text("\(plan.deadlineText.capitalizedFirst) · \(plan.dailyText) · \(plan.statusText)")
                        .font(.callout)
                    if plan.todayIsReadingDay {
                        ProgressView(value: plan.todayFraction) {
                            Text(plan.todayText).font(.caption).foregroundStyle(.secondary)
                        }
                        .tint(plan.isTodayDone ? .green : .accentColor)
                    } else {
                        Text(plan.todayText).font(.caption).foregroundStyle(.secondary)
                    }
                }
            } else {
                Text(verbatim: " ").font(.callout)
            }
        }
        .task(id: book) { plan = await store.deadlinePlan(bookID: book.id) }
        .onReceive(NotificationCenter.default.publisher(for: .libraryBookStateChanged)) { _ in
            Task { plan = await store.deadlinePlan(bookID: book.id) }
        }
    }

    private func extend() {
        guard let plan else { return }
        let calendar = Calendar.current
        let date = calendar.date(byAdding: .day, value: 7, to: calendar.startOfDay(for: Date())) ?? Date()
        var value = ReadingDeadline(date: date, weekdays: plan.deadline.weekdays, startProgression: book.progression)
        value.createdAt = plan.deadline.createdAt
        Task {
            await store.setDeadline(bookID: book.id, value)
            onChange?(value)
            self.plan = await store.deadlinePlan(bookID: book.id)
        }
    }

    private func remove() {
        Task {
            await store.setDeadline(bookID: book.id, nil)
            onChange?(nil)
        }
    }
}

extension String {
    /// «до 31 октября» → «До 31 октября» в начале строки.
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}

// MARK: - «Сегодня» на полке

/// Плашка на полке, пока у какой-нибудь книги стоит срок: сколько ещё читать сегодня
/// по всем книгам. Нажатие — лист «Сегодня» со всеми книгами.
public struct DeadlineTodayBanner: View {
    let store: LibraryStore
    let insets: EdgeInsets
    let onOpen: (BookRecord) -> Void
    @State private var today = DeadlineToday([])
    @State private var showsToday = false

    public init(store: LibraryStore, insets: EdgeInsets = EdgeInsets(), onOpen: @escaping (BookRecord) -> Void) {
        self.store = store
        self.insets = insets
        self.onOpen = onOpen
    }

    public var body: some View {
        // Стек есть всегда, даже пустой: у пустого `Group` задача проверки не запустилась бы (ADR-083).
        VStack(spacing: 0) {
            if today.items.contains(where: { $0.plan.status != .finished }) {
                Button { showsToday = true } label: {
                    HStack(spacing: 12) {
                        Image(systemName: today.pending.isEmpty ? "checkmark.circle.fill" : "calendar.badge.clock")
                            .font(.title3)
                            .foregroundStyle(today.pending.isEmpty ? .green : .accentColor)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(today.headline).font(.subheadline.weight(.semibold))
                            Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer(minLength: 8)
                        Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                    }
                    .padding(12)
                    .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(insets)
                .sheet(isPresented: $showsToday) {
                    DeadlineTodayView(store: store) { book in
                        showsToday = false
                        onOpen(book)
                    }
                }
            }
        }
        .task { await load() }
        .onReceive(NotificationCenter.default.publisher(for: .libraryBookStateChanged)) { _ in Task { await load() } }
        .onReceive(NotificationCenter.default.publisher(for: .syncDidUpdateBook)) { _ in Task { await load() } }
    }

    private var subtitle: String {
        today.items.prefix(3).map { "«\($0.book.title)»" }.joined(separator: ", ")
    }

    private func load() async {
        today = await store.deadlineToday()
    }
}

/// «Сегодня»: книги со сроком, у каждой — план на день и статус; внизу — напоминание.
public struct DeadlineTodayView: View {
    let store: LibraryStore
    let onOpen: (BookRecord) -> Void
    @State private var today = DeadlineToday([])
    @State private var editing: BookRecord?
    @Environment(\.dismiss) private var dismiss

    public init(store: LibraryStore, onOpen: @escaping (BookRecord) -> Void) {
        self.store = store
        self.onOpen = onOpen
    }

    public var body: some View {
        NavigationStack {
            List {
                if today.items.isEmpty {
                    Text("Сроков нет. Поставить срок можно в карточке книги или в меню читалки.")
                        .foregroundStyle(.secondary)
                } else {
                    Section { Text(today.headline).font(.headline) }
                    Section("Книги") {
                        ForEach(today.items) { item in row(item) }
                    }
                }
                Section {
                    DeadlineReminderSettings(store: store)
                } header: {
                    Text("Напоминание")
                } footer: {
                    Text("В выбранное время, только в дни чтения и только если сегодняшний план ещё не выполнен.")
                }
            }
            .navigationTitle("Сегодня")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Готово") { dismiss() } }
            }
            .sheet(item: $editing) { book in
                DeadlineEditor(store: store, book: book) { _ in Task { await load() } }
            }
            .task { await load() }
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 480)
        #endif
    }

    private func row(_ item: DeadlineToday.Item) -> some View {
        let plan = item.plan
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(item.book.title).font(.body.weight(.medium)).lineLimit(2)
                Spacer()
                Button("Читать") { onOpen(item.book) }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
            Text(plan.isActive ? "\(plan.deadlineText.capitalizedFirst) · \(plan.dailyText) · \(plan.statusText)" : plan.summary)
                .font(.caption)
                .foregroundStyle(statusColor(plan))
            if plan.isActive, plan.todayIsReadingDay {
                ProgressView(value: plan.todayFraction) {
                    Text(plan.todayText).font(.caption2).foregroundStyle(.secondary)
                }
                .tint(plan.isTodayDone ? .green : .accentColor)
            } else if plan.isActive {
                Text(plan.todayText).font(.caption2).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
        .contextMenu {
            Button("Изменить срок…") { editing = item.book }
            Button("Снять срок", role: .destructive) {
                Task {
                    await store.setDeadline(bookID: item.book.id, nil)
                    await load()
                }
            }
        }
    }

    private func statusColor(_ plan: DeadlinePlan) -> Color {
        switch plan.status {
        case .behind, .overdue: .orange
        case .ahead: .green
        default: .secondary
        }
    }

    private func load() async {
        today = await store.deadlineToday()
    }
}
