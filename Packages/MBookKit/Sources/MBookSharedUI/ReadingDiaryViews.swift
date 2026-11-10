import CoreGraphics
import MBookDomain
import MBookLibrary
import MBookSearch
import SwiftUI
import UserNotifications

/// «Дневник чтения» (ADR-094): месяц сеткой, цвет дня — по минутам чтения; день
/// открывает сессии, цитаты и свою запись. Встроен в статистику iOS и Mac.
public struct ReadingDiaryView: View {
    let store: LibraryStore
    let books: [BookRecord]

    public init(store: LibraryStore, books: [BookRecord]) {
        self.store = store
        self.books = books
    }

    @State private var month = Calendar.current.dateInterval(of: .month, for: Date())?.start ?? Date()
    @State private var sessions: [ReadingSession] = []
    @State private var notes: [DayNote] = []
    @State private var opened: OpenedDay?
    @State private var reminder = DiaryReminder.isEnabled
    @State private var reminderMinutes = DiaryReminder.minutes

    struct OpenedDay: Hashable, Identifiable {
        let date: Date
        var id: Date { date }
    }

    private var calendar: Calendar { .current }

    private var cells: [ReadingDiary.DayCell] {
        let parts = calendar.dateComponents([.year, .month], from: month)
        return ReadingDiary.month(year: parts.year ?? 0, month: parts.month ?? 1, sessions: sessions, notes: notes,
                                  calendar: calendar)
    }

    public var body: some View {
        List {
            Section {
                monthHeader
                grid
                    .listRowInsets(EdgeInsets(top: 8, leading: 12, bottom: 12, trailing: 12))
                legend
            }
            Section {
                summary
            }
            Section {
                Toggle("Напоминать о записи", isOn: $reminder)
                    .onChange(of: reminder) { _, value in
                        DiaryReminder.isEnabled = value
                        if value { Task { _ = await DiaryReminder.requestPermission() } }
                    }
                if reminder {
                    Stepper(value: $reminderMinutes, in: 5...120, step: 5) {
                        LabeledContent("После чтения от", value: String(localized: "\(reminderMinutes) мин"))
                    }
                    .onChange(of: reminderMinutes) { _, value in DiaryReminder.minutes = value }
                }
            } footer: {
                Text("Когда закроете книгу после долгого чтения, придёт уведомление «Запишите пару слов о прочитанном» — не чаще раза в день и только если за сегодня записи ещё нет.")
            }
        }
        .navigationTitle("Дневник чтения")
        .inlineNavigationTitle()
        .navigationDestination(item: $opened) { day in
            DiaryDayView(store: store, books: books, date: day.date)
        }
        .task { await reload() }
        .onReceive(NotificationCenter.default.publisher(for: .readingDiaryChanged)) { _ in
            Task { notes = await store.dayNotes() }
        }
    }

    private func reload() async {
        sessions = await store.readingSessions()
        notes = await store.dayNotes()
    }

    // MARK: - Месяц

    private var monthHeader: some View {
        HStack {
            Button { shift(-1) } label: { Image(systemName: "chevron.left") }
                .accessibilityLabel("Предыдущий месяц")
            Spacer()
            Text(month.formatted(.dateTime.month(.wide).year()).capitalized(with: .current))
                .font(.headline)
            Spacer()
            Button { shift(1) } label: { Image(systemName: "chevron.right") }
                .accessibilityLabel("Следующий месяц")
                .disabled(isCurrentMonth)
        }
        .buttonStyle(.borderless)
    }

    private var isCurrentMonth: Bool {
        calendar.isDate(month, equalTo: Date(), toGranularity: .month)
    }

    private func shift(_ months: Int) {
        guard let next = calendar.date(byAdding: .month, value: months, to: month) else { return }
        withAnimation(.easeOut(duration: 0.15)) { month = next }
    }

    private var weekdaySymbols: [String] {
        let symbols = calendar.veryShortStandaloneWeekdaySymbols
        let first = calendar.firstWeekday - 1
        return Array(symbols[first...] + symbols[..<first])
    }

    private var grid: some View {
        let cells = cells
        let lead = cells.first.map { (calendar.component(.weekday, from: $0.date) - calendar.firstWeekday + 7) % 7 } ?? 0
        let columns = Array(repeating: GridItem(.flexible(), spacing: 4), count: 7)
        return LazyVGrid(columns: columns, spacing: 4) {
            ForEach(Array(weekdaySymbols.enumerated()), id: \.offset) { _, symbol in
                Text(symbol)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            ForEach(0..<lead, id: \.self) { _ in Color.clear.frame(height: 40) }
            ForEach(cells) { cell in
                Button { opened = OpenedDay(date: cell.date) } label: { dayCell(cell) }
                    .buttonStyle(.plain)
                    .disabled(cell.date > Date())
            }
        }
    }

    private func dayCell(_ cell: ReadingDiary.DayCell) -> some View {
        let isToday = calendar.isDateInToday(cell.date)
        return ZStack(alignment: .bottom) {
            RoundedRectangle(cornerRadius: 6)
                .fill(Self.heat(cell.level))
            VStack(spacing: 0) {
                Text("\(calendar.component(.day, from: cell.date))")
                    .font(.callout.monospacedDigit().weight(isToday ? .bold : .regular))
                    .foregroundStyle(cell.level >= 3 ? Color.white : (cell.date > Date() ? Color.secondary : Color.primary))
                Group {
                    if let mood = cell.mood {
                        Text(mood).font(.caption2)
                    } else if cell.hasNote {
                        Image(systemName: "text.alignleft").font(.system(size: 8))
                            .foregroundStyle(cell.level >= 3 ? Color.white : Color.secondary)
                    } else {
                        Text(" ").font(.caption2)
                    }
                }
            }
            .padding(.vertical, 3)
        }
        .frame(height: 40)
        .overlay {
            if isToday { RoundedRectangle(cornerRadius: 6).strokeBorder(Color.accentColor, lineWidth: 1.5) }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(cell.date.formatted(.dateTime.day().month(.wide)))
        .accessibilityValue(Self.accessibilityValue(cell))
    }

    static func accessibilityValue(_ cell: ReadingDiary.DayCell) -> String {
        var parts = [cell.seconds >= 30 ? ReadingStats.duration(cell.seconds) : String(localized: "не читали")]
        if cell.hasNote || cell.mood != nil { parts.append(String(localized: "есть запись")) }
        return parts.joined(separator: ", ")
    }

    /// Краска дня: чем дольше читали, тем гуще. Пустой день — фон без цвета.
    static func heat(_ level: Int) -> Color {
        switch level {
        case 1: Color.orange.opacity(0.22)
        case 2: Color.orange.opacity(0.45)
        case 3: Color.orange.opacity(0.75)
        case 4: Color.orange
        default: Color.platformSecondaryBackground
        }
    }

    private var legend: some View {
        HStack(spacing: 6) {
            Text("Меньше").font(.caption2).foregroundStyle(.secondary)
            ForEach(0..<5, id: \.self) { level in
                RoundedRectangle(cornerRadius: 3).fill(Self.heat(level)).frame(width: 14, height: 14)
            }
            Text("Час и больше").font(.caption2).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Цвет дня: до 15 минут, до получаса, до часа, час и больше")
    }

    private var summary: some View {
        let cells = cells
        let total = cells.reduce(0) { $0 + $1.seconds }
        let days = cells.filter { $0.seconds >= YearRecap.minimumDaySeconds }.count
        let written = cells.filter { $0.hasNote || $0.mood != nil }.count
        return Group {
            LabeledContent("Время за месяц", value: total > 0 ? ReadingStats.duration(total) : "—")
            LabeledContent("Дней с чтением", value: "\(days)")
            LabeledContent("Дней с записью", value: "\(written)")
        }
    }
}

/// Один день дневника: что читали (обложка, время, минуты, страницы), что выделили
/// и своя запись — текст и настроение. Запись сохраняется сама.
public struct DiaryDayView: View {
    let store: LibraryStore
    let books: [BookRecord]
    let date: Date

    public init(store: LibraryStore, books: [BookRecord], date: Date) {
        self.store = store
        self.books = books
        self.date = date
    }

    @State private var day: ReadingDiary.Day?
    @State private var text = ""
    @State private var mood: String?
    @State private var loaded = false
    @State private var saveTask: Task<Void, Never>?
    @State private var covers: [UUID: CGImage] = [:]

    private var key: String { ReadingDiary.key(for: date) }
    private var records: [UUID: BookRecord] {
        Dictionary(books.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    public var body: some View {
        List {
            Section {
                moodPicker
                TextField("Пара слов о прочитанном", text: $text, axis: .vertical)
                    .lineLimit(4...12)
            } header: {
                Text("Запись")
            } footer: {
                Text("Видна только вам; с синхронизацией — на всех ваших устройствах. Попадает в экспорт статистики и в поиск по библиотеке.")
            }
            if let day {
                Section {
                    if day.entries.isEmpty {
                        Text("В этот день не читали").foregroundStyle(.secondary)
                    }
                    ForEach(day.entries) { entry in entryRow(entry) }
                } header: {
                    if day.seconds > 0 {
                        Text("Чтение — \(ReadingStats.duration(day.seconds))")
                    } else {
                        Text("Чтение")
                    }
                }
                if !day.highlights.isEmpty {
                    Section("Цитаты этого дня") {
                        ForEach(day.highlights) { item in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(item.highlight.text)
                                    .font(.system(.callout, design: .serif))
                                    .lineLimit(6)
                                if let note = item.highlight.note, !note.isEmpty {
                                    Text(note).font(.callout).foregroundStyle(.secondary).lineLimit(3)
                                }
                                Text(records[item.bookID]?.title ?? String(localized: "Книга удалена"))
                                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }
            } else {
                Section { ProgressView() }
            }
        }
        .navigationTitle(date.formatted(.dateTime.weekday(.wide).day().month(.wide)))
        .inlineNavigationTitle()
        .task { await load() }
        .onChange(of: text) { scheduleSave() }
        .onChange(of: mood) { scheduleSave() }
        .onDisappear { save() }
    }

    private func load() async {
        let note = await store.dayNote(for: key)
        text = note?.text ?? ""
        mood = note?.mood
        let sessions = await store.readingSessions()
        var annotations: [UUID: BookAnnotations] = [:]
        for book in books { annotations[book.id] = await store.annotations(for: book.id) }
        // Бумажные книги (ADR-119): у их сессий — название и пометка «на бумаге».
        let known = Set(books.map(\.id))
        let paper = await store.paperBooks().filter { !known.contains($0.id) }.map(\.placeholderRecord)
        day = ReadingDiary.day(date, sessions: sessions, books: books + paper, annotations: annotations)
        // Правки после загрузки — уже читателя, их и сохраняем.
        try? await Task.sleep(for: .milliseconds(50))
        loaded = true
    }

    private func scheduleSave() {
        guard loaded else { return }
        saveTask?.cancel()
        saveTask = Task {
            try? await Task.sleep(for: .milliseconds(700))
            guard !Task.isCancelled else { return }
            save()
        }
    }

    private func save() {
        guard loaded else { return }
        saveTask?.cancel()
        let store = store, key = key, text = text, mood = mood
        Task { _ = try? await store.saveDayNote(day: key, text: text, mood: mood) }
    }

    private var moodPicker: some View {
        HStack(spacing: 4) {
            ForEach(ReadingDiary.moods, id: \.self) { item in
                Button {
                    mood = mood == item ? nil : item
                } label: {
                    Text(item)
                        .font(.title3)
                        .frame(maxWidth: .infinity, minHeight: 36)
                        .background(mood == item ? Color.accentColor.opacity(0.2) : Color.clear,
                                    in: RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(item)
                .accessibilityAddTraits(mood == item ? .isSelected : [])
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Настроение")
    }

    private func entryRow(_ entry: ReadingDiary.Entry) -> some View {
        let record = records[entry.bookID]
        return HStack(spacing: 12) {
            cover(record)
            VStack(alignment: .leading, spacing: 3) {
                Text(record?.title ?? String(localized: "Книга удалена"))
                    .font(.subheadline.weight(.medium))
                    .lineLimit(2)
                Text("\(entry.start.formatted(date: .omitted, time: .shortened))–\(entry.end.formatted(date: .omitted, time: .shortened))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                HStack(spacing: 10) {
                    Label(ReadingStats.duration(entry.seconds), systemImage: "clock")
                    if entry.pages >= 0.5 {
                        Label("≈ \(Int(entry.pages.rounded())) стр.", systemImage: "book.pages")
                    }
                    if let kind = Self.kindLabel(entry.kind) {
                        Text(kind)
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .labelStyle(.titleAndIcon)
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }

    static func kindLabel(_ kind: ReadingSession.Kind) -> String? {
        switch kind {
        case .reading: nil
        case .listening: String(localized: "слушали")
        case .rsvp: String(localized: "по слову")
        case .readAloud: String(localized: "вслух")
        case .paper: String(localized: "на бумаге")
        }
    }

    private func cover(_ record: BookRecord?) -> some View {
        ZStack {
            if let record, let image = covers[record.id] {
                Color.clear.overlay { Image(decorative: image, scale: 1).resizable().aspectRatio(contentMode: .fill) }
            } else {
                LinearGradient(colors: [.indigo.opacity(0.85), .teal.opacity(0.75)], startPoint: .topLeading, endPoint: .bottomTrailing)
            }
        }
        .frame(width: 36, height: 54)
        .clipShape(RoundedRectangle(cornerRadius: 4))
        .task(id: record?.id) {
            guard let record, covers[record.id] == nil, record.hasCover,
                  let data = await store.coverData(for: record) else { return }
            covers[record.id] = LibraryTextSearchView.thumbnail(data)
        }
    }
}

// MARK: - Напоминание

/// «Запишите пару слов о прочитанном» после сессии от N минут (ADR-094). Выключено
/// по умолчанию; не чаще раза в день и не тогда, когда запись за сегодня уже есть.
@MainActor
public enum DiaryReminder {
    private static var observer: NSObjectProtocol?

    public static var isEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: "diary.reminder") }
        set { UserDefaults.standard.set(newValue, forKey: "diary.reminder") }
    }

    public static var minutes: Int {
        get { UserDefaults.standard.object(forKey: "diary.reminderMinutes") as? Int ?? 20 }
        set { UserDefaults.standard.set(newValue, forKey: "diary.reminderMinutes") }
    }

    /// День последнего напоминания — чтобы не чаще раза в день.
    static var lastDay: String? {
        get { UserDefaults.standard.string(forKey: "diary.reminderDay") }
        set { UserDefaults.standard.set(newValue, forKey: "diary.reminderDay") }
    }

    public static func requestPermission() async -> Bool {
        (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])) ?? false
    }

    /// Ставится при запуске вместе с обработчиком уведомлений.
    static func install() {
        guard observer == nil else { return }
        observer = NotificationCenter.default.addObserver(forName: .readingSessionEnded, object: nil, queue: .main) { note in
            let seconds = note.userInfo?["seconds"] as? Double ?? 0
            let title = note.userInfo?["title"] as? String ?? ""
            Task { @MainActor in await sessionEnded(seconds: seconds, title: title) }
        }
    }

    /// Стоит ли напомнить: включено, сессия не короче порога, сегодня ещё не
    /// напоминали и записи за сегодня нет.
    public static func shouldRemind(
        enabled: Bool, seconds: Double, minutes: Int, hasNoteToday: Bool, lastDay: String?, today: String
    ) -> Bool {
        enabled && seconds >= Double(minutes * 60) && !hasNoteToday && lastDay != today
    }

    static func sessionEnded(seconds: Double, title: String, now: Date = Date()) async {
        let today = ReadingDiary.key(for: now)
        guard isEnabled, seconds >= Double(minutes * 60) else { return }
        let note = await LibraryStore().dayNote(for: today)
        guard shouldRemind(enabled: isEnabled, seconds: seconds, minutes: minutes,
                           hasNoteToday: !(note?.isEmpty ?? true), lastDay: lastDay, today: today) else { return }
        lastDay = today
        let content = UNMutableNotificationContent()
        content.title = String(localized: "Запишите пару слов о прочитанном")
        content.body = title.isEmpty
            ? String(localized: "Дневник чтения — в статистике.")
            : String(localized: "«\(title)», \(ReadingStats.duration(seconds)). Дневник чтения — в статистике.")
        content.userInfo = ["diary": today]
        let request = UNNotificationRequest(identifier: "diary-\(today)", content: content, trigger: nil)
        try? await UNUserNotificationCenter.current().add(request)
    }
}

// MARK: - Поиск

/// Записи дневника в выдаче поиска по библиотеке; нажатие открывает день.
struct DiarySearchSection: View {
    let matches: [DiaryMatch]
    let store: LibraryStore
    let books: [BookRecord]
    @State private var opened: ReadingDiaryView.OpenedDay?

    var body: some View {
        Section("Дневник чтения") {
            ForEach(matches) { match in
                Button {
                    if let date = ReadingDiary.date(forKey: match.note.day) { opened = .init(date: date) }
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            if let mood = match.note.mood { Text(mood) }
                            Text(ReadingDiary.date(forKey: match.note.day)?.formatted(.dateTime.day().month(.wide).year()) ?? match.note.day)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Text(LibraryTextSearchView.highlighted(match.note.text, match.highlights))
                            .font(.callout)
                            .lineLimit(5)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .sheet(item: $opened) { day in
            NavigationStack {
                DiaryDayView(store: store, books: books, date: day.date)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) { Button("Готово") { opened = nil } }
                    }
            }
            #if os(macOS)
            .frame(minWidth: 460, minHeight: 520)
            #endif
        }
    }
}
