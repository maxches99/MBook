import MBookLibrary
import Observation
import SwiftUI

/// «Читаю бумагу» (ADR-119): один таймер на приложение. Хранится в настройках устройства —
/// переживает уход в фон и перезапуск; на iPhone — Live Activity со счётчиком, пока идёт.
@MainActor
@Observable
public final class PaperReadingCenter {
    public static let shared = PaperReadingCenter()

    /// Идущий таймер и что показывать о книге.
    public struct Active: Codable, Hashable, Sendable {
        public var timer: PaperTimer
        public var title: String
        public var author: String
        public var pageCount: Int?
    }

    public private(set) var active: Active?
    private let defaults: UserDefaults
    private static let key = "paper.timer"
    #if os(iOS)
    private let activity = ReadingActivityController()
    #endif

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.key) {
            active = try? JSONDecoder().decode(Active.self, from: data)
        }
    }

    public func isActive(_ bookID: UUID) -> Bool { active?.timer.bookID == bookID }

    /// Начать: другая книга с идущим таймером — сначала её остановить (это решает экран).
    public func start(_ book: PaperBook, now: Date = Date()) {
        active = Active(timer: PaperTimer(bookID: book.id, startPage: PaperReading.startPage(of: book), now: now),
                        title: book.title, author: book.authorLine, pageCount: book.pageCount)
        persist()
        #if os(iOS)
        activity.end()
        activity.start(bookID: book.id, title: book.title, author: book.authorLine, state: activityState(now: now))
        #endif
    }

    public func pause(now: Date = Date()) {
        active?.timer.pause(at: now)
        persist()
        updateActivity(now: now)
    }

    public func resume(now: Date = Date()) {
        active?.timer.resume(at: now)
        persist()
        updateActivity(now: now)
    }

    /// Сбросить без записи: включили по ошибке.
    public func discard() {
        active = nil
        persist()
        #if os(iOS)
        activity.end()
        #endif
    }

    /// Остановить и записать: сессия — в статистику, страница — в книгу. Возвращает книгу после сессии.
    @discardableResult
    public func finish(endPage: Int?, pageCount: Int?, seconds: Double?, store: LibraryStore, now: Date = Date()) async -> PaperBook? {
        guard let active else { return nil }
        let session = PaperReading.session(timer: active.timer, endPage: endPage, pageCount: pageCount, seconds: seconds, now: now)
        discard()
        guard let session else { return nil }
        let book = try? await store.recordPaperSession(session)
        Self.announce(session, title: active.title, store: store)
        return book ?? nil
    }

    /// Сессия записана: дневник решает, напомнить ли о паре слов (ADR-094), виджеты и цель — обновляются.
    static func announce(_ session: ReadingSession, title: String, store: LibraryStore) {
        NotificationCenter.default.post(name: .readingSessionEnded, object: nil, userInfo: [
            "seconds": session.activeSeconds, "bookID": session.bookID, "title": title,
        ])
        Task { await WidgetPublisher.publish(store) }
    }

    private func persist() {
        if let active, let data = try? JSONEncoder().encode(active) {
            defaults.set(data, forKey: Self.key)
        } else {
            defaults.removeObject(forKey: Self.key)
        }
    }

    private func updateActivity(now: Date) {
        #if os(iOS)
        activity.update(activityState(now: now), force: true)
        #endif
    }

    #if os(iOS)
    private func activityState(now: Date) -> ReadingActivityAttributes.ContentState {
        let timer = active?.timer
        let page = timer?.startPage
        let total = active?.pageCount
        return ReadingActivityAttributes.ContentState(
            chapter: String(localized: "Читаю бумагу"),
            progression: page.flatMap { page in total.map { Double(page) / Double(max($0, 1)) } } ?? 0,
            minutesLeftInChapter: nil, isSpeaking: false,
            paper: timer.map {
                PaperActivityState(timerStart: $0.isRunning ? $0.timerStart(at: now) : nil, elapsed: $0.elapsed(at: now),
                                   page: page, pageCount: total)
            }
        )
    }
    #endif

    /// «1:05:09» / «12:34» — для паузы, когда счётчик стоит.
    public static func clock(_ seconds: Double) -> String {
        let total = Int(seconds.rounded(.down))
        let (hours, minutes, rest) = (total / 3600, total % 3600 / 60, total % 60)
        return hours > 0 ? String(format: "%d:%02d:%02d", hours, minutes, rest) : String(format: "%d:%02d", minutes, rest)
    }
}

// MARK: - Таймер

/// Лист таймера: время идёт, пауза, «Закончить» — спросит страницу.
public struct PaperTimerView: View {
    let store: LibraryStore
    @State private var center = PaperReadingCenter.shared
    @State private var finishing = false
    @Environment(\.dismiss) private var dismiss

    public init(store: LibraryStore) {
        self.store = store
    }

    public var body: some View {
        NavigationStack {
            Group {
                if let active = center.active {
                    VStack(spacing: 24) {
                        VStack(spacing: 4) {
                            Text(active.title).font(.title3.weight(.semibold)).multilineTextAlignment(.center)
                            Text(active.author).font(.subheadline).foregroundStyle(.secondary)
                        }
                        TimelineView(.periodic(from: .now, by: 1)) { context in
                            Text(PaperReadingCenter.clock(active.timer.elapsed(at: context.date)))
                                .font(.system(size: 64, weight: .light, design: .rounded).monospacedDigit())
                                .foregroundStyle(active.timer.isRunning ? .primary : .secondary)
                        }
                        if let page = active.timer.startPage {
                            Text("Начали со страницы \(page)").font(.footnote).foregroundStyle(.secondary)
                        }
                        HStack(spacing: 16) {
                            if active.timer.isRunning {
                                Button { center.pause() } label: { Label("Пауза", systemImage: "pause.fill") }
                            } else {
                                Button { center.resume() } label: { Label("Продолжить", systemImage: "play.fill") }
                            }
                            Button { finishing = true } label: { Label("Закончить", systemImage: "stop.fill") }
                                .buttonStyle(.borderedProminent)
                        }
                        .controlSize(.large)
                        Text("Можно закрыть этот экран и даже приложение — время идёт, пока не нажмёте «Закончить».")
                            .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    }
                    .padding()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ContentUnavailableView("Таймер не идёт", systemImage: "timer",
                                           description: Text("Начните чтение из карточки бумажной книги."))
                }
            }
            .navigationTitle("Читаю бумагу")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Свернуть") { dismiss() } }
                if center.active != nil {
                    ToolbarItem(placement: .destructiveAction) {
                        Button("Сбросить", role: .destructive) { center.discard(); dismiss() }
                    }
                }
            }
            .sheet(isPresented: $finishing) {
                if let active = center.active {
                    PaperFinishSheet(active: active) { page, total, seconds in
                        Task {
                            await center.finish(endPage: page, pageCount: total, seconds: seconds, store: store)
                            finishing = false
                            dismiss()
                        }
                    }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 380, minHeight: 420)
        #endif
    }
}

/// Конец сессии: на какой странице остановились и сколько их в книге. Забыли
/// остановить таймер — время можно поправить.
struct PaperFinishSheet: View {
    let active: PaperReadingCenter.Active
    let onFinish: (_ page: Int?, _ total: Int?, _ seconds: Double?) -> Void
    @State private var page = ""
    @State private var total = ""
    @State private var minutes = ""
    @State private var now = Date()
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("Время", value: ReadingStats.duration(active.timer.elapsed(at: now)))
                    if active.timer.isSuspicious(at: now) {
                        TextField("Сколько минут читали на самом деле", text: $minutes)
                            .numberKeyboard()
                        Text("Таймер шёл больше четырёх часов — может быть, его забыли остановить.")
                            .font(.footnote).foregroundStyle(.orange)
                    }
                }
                Section {
                    TextField("Остановился на странице", text: $page).numberKeyboard()
                    TextField("Всего страниц в книге", text: $total).numberKeyboard()
                } footer: {
                    if let start = active.timer.startPage {
                        Text("Начинали со страницы \(start). По страницам считается прогресс книги.")
                    } else {
                        Text("По страницам считается прогресс книги. Можно не заполнять — время всё равно запишется.")
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Закончить чтение")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Отмена") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Записать") {
                        let corrected = Int(minutes.trimmingCharacters(in: .whitespaces)).map { Double($0) * 60 }
                        onFinish(Int(page.trimmingCharacters(in: .whitespaces)), Int(total.trimmingCharacters(in: .whitespaces)), corrected)
                    }
                }
            }
            .onAppear {
                now = Date()
                if let count = active.pageCount { total = String(count) }
            }
        }
        #if os(macOS)
        .frame(minWidth: 360, minHeight: 320)
        #endif
    }
}

/// Чтение задним числом: «вчера вечером сорок минут, со 120-й по 160-ю».
struct PaperManualSessionView: View {
    let book: PaperBook
    let onSave: (ReadingSession) -> Void
    @State private var date = Date().addingTimeInterval(-3600)
    @State private var minutes = 30
    @State private var from = ""
    @State private var to = ""
    @State private var total = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    DatePicker("Когда начали", selection: $date, in: ...Date())
                    Stepper("Минут: \(minutes)", value: $minutes, in: 1...600, step: 5)
                }
                Section {
                    TextField("С какой страницы", text: $from).numberKeyboard()
                    TextField("По какую", text: $to).numberKeyboard()
                    TextField("Всего страниц", text: $total).numberKeyboard()
                } footer: {
                    Text("Закладка книги сдвинется, только если это чтение свежее последнего записанного.")
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Прошедшее чтение")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Отмена") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Добавить") {
                        if let session = PaperReading.manualSession(
                            bookID: book.id, startedAt: date, minutes: minutes, fromPage: Int(from), toPage: Int(to) ?? Int(from),
                            pageCount: Int(total)
                        ) {
                            onSave(session)
                        }
                        dismiss()
                    }
                }
            }
            .onAppear {
                if let page = book.currentPage { from = String(page) }
                if let count = book.pageCount { total = String(count) }
            }
        }
        #if os(macOS)
        .frame(minWidth: 380, minHeight: 360)
        #endif
    }
}

/// Таймер идёт — полоса над бумажной полкой: время и «Открыть».
struct PaperTimerBanner: View {
    let active: PaperReadingCenter.Active
    let onOpen: () -> Void

    var body: some View {
        Button(action: onOpen) {
            HStack(spacing: 12) {
                Image(systemName: active.timer.isRunning ? "timer" : "pause.circle").font(.title3).foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text(active.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        Text(active.timer.isRunning
                             ? String(localized: "Читаю бумагу · \(PaperReadingCenter.clock(active.timer.elapsed(at: context.date)))")
                             : String(localized: "На паузе · \(PaperReadingCenter.clock(active.timer.elapsed(at: context.date)))"))
                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Image(systemName: "chevron.right").foregroundStyle(.tertiary)
            }
            .padding(12)
            .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
    }
}

extension View {
    /// Поле числа: на iPhone — цифровая клавиатура.
    func numberKeyboard() -> some View {
        #if os(iOS)
        keyboardType(.numberPad)
        #else
        self
        #endif
    }
}
