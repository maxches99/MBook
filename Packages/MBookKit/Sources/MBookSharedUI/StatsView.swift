import Charts
import MBookDomain
import MBookLibrary
import SwiftUI

/// Статистика чтения: сегодня, неделя, серия, темп, минуты по дням и книги.
public struct StatsView: View {
    let store: LibraryStore
    let books: [BookRecord]
    /// Встроен в боковую панель iPad, а не открыт листом: закрывать нечего.
    var isEmbedded = false
    /// Открыть книгу на месте из её тепловой карты; nil — без переходов.
    var onOpen: ((UUID, ReadingLocator) -> Void)?

    public init(store: LibraryStore, books: [BookRecord], isEmbedded: Bool = false,
                onOpen: ((UUID, ReadingLocator) -> Void)? = nil) {
        self.store = store
        self.books = books
        self.isEmbedded = isEmbedded
        self.onOpen = onOpen
    }

    @State private var sessions: [ReadingSession] = []
    /// Прочитанное без файла — из Goodreads, StoryGraph, LiveLib.
    @State private var history: [ReadingHistoryEntry] = []
    /// Бумажные книги (ADR-119): их сессии — в общих минутах, в списке книг — с названием.
    @State private var paper: [PaperBook] = []
    @State private var range: Range = .week
    @State private var selectedDay: Date?
    @State private var showsTable = false
    @Environment(\.dismiss) private var dismiss

    enum Range: Int, CaseIterable, Identifiable {
        case week = 7, month = 30
        var id: Int { rawValue }
        var title: String { self == .week ? String(localized: "7 дней") : String(localized: "30 дней") }
    }

    private var now: Date { Date() }
    private var previousMonth: RecapPeriod { RecapPeriod.previousMonth(before: now) }

    public var body: some View {
        NavigationStack {
            Group {
                if sessions.isEmpty && history.isEmpty {
                    ContentUnavailableView(
                        String(localized: "Статистики пока нет"),
                        systemImage: "chart.bar",
                        description: Text("Откройте книгу и почитайте — время и страницы начнут считаться сами.")
                    )
                } else {
                    content
                }
            }
            .navigationTitle("Статистика")
            .inlineNavigationTitle()
            .toolbar {
                if !isEmbedded {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Готово") { dismiss() }
                    }
                }
            }
        }
        .task {
            sessions = await store.readingSessions()
            history = await store.readingHistory()
            paper = await store.paperBooks()
        }
    }

    /// Книги полки и бумажные — чтобы у бумажной сессии было название.
    private var shelf: [BookRecord] { books + paper.map(\.placeholderRecord) }

    private var content: some View {
        List {
            Section {
                summaryTiles
                    .listRowInsets(EdgeInsets(top: 12, leading: 16, bottom: 12, trailing: 16))
            }
            Section {
                NavigationLink {
                    YearRecapView(store: store)
                } label: {
                    let year = Calendar.current.component(.year, from: now)
                    let finished = YearRecap.finishedCount(year: year, books: books, sessions: sessions, history: history, paper: paper)
                    HStack {
                        Gauge(value: min(Double(finished) / Double(max(YearGoal.books, 1)), 1)) { EmptyView() } currentValueLabel: {
                            Text("\(finished)")
                        }
                        .gaugeStyle(.accessoryCircularCapacity)
                        .tint(.orange)
                        VStack(alignment: .leading) {
                            Text("Итоги \(String(year))").font(.headline)
                            Text("\(finished) из \(YearGoal.books) книг за год").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                // Итоги прошлого месяца (ADR-083) — если в нём читали или дочитывали.
                if case .month(let year, let month) = previousMonth,
                   YearRecap.months(year: year, books: books, sessions: sessions, history: history, paper: paper).contains(month) {
                    NavigationLink {
                        YearRecapView(store: store, period: previousMonth)
                    } label: {
                        Label(YearRecapView.title(previousMonth), systemImage: "calendar")
                    }
                }
            }
            // Дневник чтения и экспорт (ADR-094).
            Section {
                NavigationLink {
                    ReadingDiaryView(store: store, books: books)
                } label: {
                    Label("Дневник чтения", systemImage: "book.closed")
                }
                NavigationLink {
                    StatsExportView(store: store)
                } label: {
                    Label("Экспорт статистики", systemImage: "square.and.arrow.up")
                }
            }
            Section {
                Picker("Период", selection: $range.animation()) {
                    ForEach(Range.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                chart
                    .frame(height: 200)
                    .padding(.vertical, 6)
                DisclosureGroup("Показать таблицей", isExpanded: $showsTable) {
                    ForEach(days.reversed()) { day in
                        LabeledContent(day.date.formatted(.dateTime.weekday(.wide).day().month())) {
                            Text(day.seconds > 0 ? ReadingStats.duration(day.seconds) : "—")
                                .monospacedDigit()
                        }
                    }
                }
            } header: {
                Text("Минуты чтения по дням")
            }
            // Рост знакомых слов по месяцам (ADR-087): словарик и «Знаю».
            VocabularyGrowthSection(store: store, books: books)
            Section("Книги") {
                ForEach(ReadingStats.books(sessions)) { summary in
                    // Статистика одной книги с тепловой картой (ADR-060).
                    NavigationLink {
                        BookStatsView(store: store, record: shelf.first { $0.id == summary.bookID }, summary: summary,
                                      onOpen: onOpen)
                    } label: {
                        bookRow(summary)
                    }
                }
                if !history.isEmpty {
                    NavigationLink {
                        ReadingHistoryView(store: store)
                    } label: {
                        LabeledContent {
                            Text("\(history.count)")
                        } label: {
                            Label("Прочитано без файла", systemImage: "clock.arrow.circlepath")
                        }
                    }
                }
            }
        }
    }

    // MARK: - Показатели

    private var days: [ReadingStats.Day] {
        ReadingStats.days(sessions, count: range.rawValue, now: now)
    }

    private var summaryTiles: some View {
        let week = ReadingStats.days(sessions, count: 7, now: now)
        let today = week.last?.seconds ?? 0
        let weekTotal = week.reduce(0) { $0 + $1.seconds }
        let streak = ReadingStats.streak(sessions, now: now)
        return Grid(horizontalSpacing: 12, verticalSpacing: 12) {
            GridRow {
                tile(String(localized: "Сегодня"), value: today > 0 ? ReadingStats.duration(today) : String(localized: "0 мин"))
                tile(String(localized: "За 7 дней"), value: ReadingStats.duration(weekTotal))
            }
            GridRow {
                tile(String(localized: "Дней подряд"), value: "\(streak)", caption: streak == 0 ? String(localized: "начните сегодня") : nil)
                tile(String(localized: "Темп"), value: paceText.value, caption: paceText.caption)
            }
        }
    }

    /// Темп в страницах в час при кегле по умолчанию понятнее, чем «знаков
    /// в секунду», — но страницы плавают с кеглем, поэтому считаем через знаки.
    private var paceText: (value: String, caption: String?) {
        guard let pace = ReadingStats.charactersPerSecond(sessions) else {
            return ("—", String(localized: "нужно больше чтения"))
        }
        let perMinute = Int((pace * 60 / 50).rounded()) * 50
        return ("\(perMinute.formatted())", String(localized: "знаков в минуту"))
    }

    private func tile(_ label: String, value: String, caption: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.title2.weight(.semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .fixedSize(horizontal: false, vertical: true)
            if let caption {
                Text(caption)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(12)
        .background(Color.platformSecondaryBackground, in: RoundedRectangle(cornerRadius: 12))
        .accessibilityElement(children: .combine)
    }

    // MARK: - График

    /// Одна серия — одна краска и никакой легенды: название над графиком говорит,
    /// что это. Столбцы тонкие, скруглены сверху, растут от общей базы.
    private var chart: some View {
        let data = days
        let barWidth: CGFloat = range == .week ? 24 : 7
        return Chart(data) { day in
            BarMark(
                x: .value("День", day.date, unit: .day),
                y: .value("Минуты", day.seconds / 60),
                width: .fixed(barWidth)
            )
            .foregroundStyle(Color.accentColor.opacity(selectedDay == nil || isSelected(day) ? 1 : 0.35))
            .clipShape(UnevenRoundedRectangle(topLeadingRadius: 4, topTrailingRadius: 4))
            .accessibilityLabel(day.date.formatted(.dateTime.weekday(.wide).day().month()))
            .accessibilityValue(ReadingStats.duration(day.seconds))

            if let selectedDay, Calendar.current.isDate(selectedDay, inSameDayAs: day.date) {
                RuleMark(x: .value("День", day.date, unit: .day))
                    .foregroundStyle(Color.secondary.opacity(0.25))
                    .lineStyle(StrokeStyle(lineWidth: 1))
                    .annotation(position: .top, spacing: 0, overflowResolution: .init(x: .fit(to: .chart), y: .fit(to: .chart))) {
                        VStack(spacing: 2) {
                            Text(day.date.formatted(.dateTime.weekday(.abbreviated).day().month()))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Text(day.seconds > 0 ? ReadingStats.duration(day.seconds) : String(localized: "не читали"))
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.primary)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.platformSecondaryBackground, in: RoundedRectangle(cornerRadius: 6))
                    }
            }
        }
        // Тап закрепляет подсказку дня, повторный — снимает. Жест выбора
        // с удержанием в списке спорил бы с прокруткой.
        .chartOverlay { proxy in
            GeometryReader { geometry in
                Rectangle()
                    .fill(.clear)
                    .contentShape(Rectangle())
                    .gesture(SpatialTapGesture().onEnded { tap in
                        guard let plot = proxy.plotFrame else { return }
                        let x = tap.location.x - geometry[plot].origin.x
                        guard let date: Date = proxy.value(atX: x) else { return }
                        let day = Calendar.current.startOfDay(for: date)
                        withAnimation(.easeOut(duration: 0.15)) {
                            if let selectedDay, Calendar.current.isDate(selectedDay, inSameDayAs: day) {
                                self.selectedDay = nil
                            } else {
                                self.selectedDay = day
                            }
                        }
                    })
            }
        }
        .chartYAxis {
            AxisMarks(position: .leading, values: .automatic(desiredCount: 4)) { value in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5))
                    .foregroundStyle(Color.secondary.opacity(0.25))
                AxisValueLabel {
                    if let minutes = value.as(Double.self) {
                        Text("\(Int(minutes))")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(Color.secondary)
                    }
                }
            }
        }
        .chartXAxis {
            AxisMarks(values: xTicks(data)) { value in
                // Подписи — цветом текста, не цветом столбцов: `.secondary` внутри
                // графика берётся от его акцента.
                AxisValueLabel {
                    if let date = value.as(Date.self) {
                        Text(range == .week
                             ? date.formatted(.dateTime.weekday(.abbreviated))
                             : date.formatted(.dateTime.day().month(.abbreviated)))
                            .font(.caption2)
                            .foregroundStyle(Color.secondary)
                    }
                }
            }
        }
        .chartYScale(domain: 0...max(yCeiling(data), 5))
        .accessibilityLabel("Минуты чтения по дням за \(range.title)")
    }

    /// Неделя — каждый день. Месяц — раз в неделю, с отступом от краёв: подпись
    /// у самого края обрезалась бы.
    private func xTicks(_ data: [ReadingStats.Day]) -> [Date] {
        guard range == .month else { return data.map(\.date) }
        return stride(from: 3, to: data.count - 3, by: 7).map { data[$0].date }
    }

    private func isSelected(_ day: ReadingStats.Day) -> Bool {
        guard let selectedDay else { return false }
        return Calendar.current.isDate(selectedDay, inSameDayAs: day.date)
    }

    /// Верх оси — чистое число с запасом над самым долгим днём.
    private func yCeiling(_ data: [ReadingStats.Day]) -> Double {
        let top = (data.map(\.seconds).max() ?? 0) / 60
        let step: Double = top <= 30 ? 10 : (top <= 120 ? 30 : 60)
        return (top / step).rounded(.up) * step
    }

    // MARK: - Книги

    private func bookRow(_ summary: ReadingStats.BookSummary) -> some View {
        let record = shelf.first { $0.id == summary.bookID }
        let isPaper = record?.contentHash.hasPrefix(PaperBook.hashPrefix) == true
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(record?.title ?? String(localized: "Книга удалена"))
                    .font(.subheadline.weight(.medium))
                    .lineLimit(2)
                if isPaper {
                    Image(systemName: "book.closed").font(.caption).foregroundStyle(.secondary)
                        .accessibilityLabel("На бумаге")
                }
            }
            HStack(spacing: 12) {
                Label(ReadingStats.duration(summary.seconds), systemImage: "clock")
                Label("\(summary.pages) стр.", systemImage: "book.pages")
                if let record {
                    Label("\(Int(record.progression * 100)) %", systemImage: "chart.bar.fill")
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .labelStyle(.titleAndIcon)
            Text("Последний раз — \(summary.lastReadAt.formatted(.relative(presentation: .named)))")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}
