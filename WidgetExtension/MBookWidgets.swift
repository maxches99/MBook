import AppIntents
import MBookLibrary
import MBookSharedUI
import SwiftUI
import WidgetKit

@main
struct MBookWidgets: WidgetBundle {
    var body: some Widget {
        ContinueReadingWidget()
        QuoteOfTheDayWidget()
        WordOfTheDayWidget()
        ReadingLiveActivity()
    }
}

// MARK: - Данные

struct SnapshotEntry: TimelineEntry {
    let date: Date
    let snapshot: WidgetSnapshot
}

struct SnapshotProvider: TimelineProvider {
    func placeholder(in context: Context) -> SnapshotEntry {
        SnapshotEntry(date: Date(), snapshot: .preview)
    }

    func getSnapshot(in context: Context, completion: @escaping (SnapshotEntry) -> Void) {
        completion(context.isPreview ? placeholder(in: context) : SnapshotEntry(date: Date(), snapshot: WidgetSnapshot.load()))
    }

    /// Снимок меняет приложение и само просит перерисовать; своё расписание —
    /// только смена дня: цитата дня меняется в полночь, план на неделю уже в снимке.
    func getTimeline(in context: Context, completion: @escaping (Timeline<SnapshotEntry>) -> Void) {
        let snapshot = WidgetSnapshot.load()
        let days = DailySchedule.dates(from: Date())
        completion(Timeline(entries: days.map { SnapshotEntry(date: $0, snapshot: snapshot) },
                            policy: .after(DailySchedule.end(of: days))))
    }
}

/// Сейчас и следующие полуночи: слово и цитата дня меняются сами, без приложения, —
/// план на неделю уже в снимке.
enum DailySchedule {
    static func dates(from now: Date, days: Int = 7, calendar: Calendar = .current) -> [Date] {
        let start = calendar.startOfDay(for: now)
        return [now] + (1..<days).compactMap {
            calendar.date(byAdding: DateComponents(day: $0, minute: 1), to: start)
        }
    }

    static func end(of dates: [Date]) -> Date {
        (dates.last ?? Date()).addingTimeInterval(24 * 3600)
    }
}

extension WidgetSnapshot {
    static let preview = WidgetSnapshot(
        current: .init(id: UUID(), title: String(localized: "Мастер и Маргарита"), author: String(localized: "Михаил Булгаков"),
                       progression: 0.42, coverFile: nil, secondsLeft: 3 * 3600 + 25 * 60),
        todaySeconds: 18 * 60, goalMinutes: 30, streak: 5,
        quotes: [.init(text: String(localized: "Рукописи не горят."), note: nil, title: String(localized: "Мастер и Маргарита"), author: String(localized: "Михаил Булгаков"), bookID: UUID())],
        updatedAt: Date()
    )

    static let previewWord = Word(
        id: UUID(), term: "serendipity", translation: String(localized: "счастливая случайность"),
        context: "It was pure serendipity that we met.", title: "The Three Princes of Serendip", bookID: UUID()
    )
}

/// Обложка книги из общего контейнера — её кладёт приложение.
func coverImage(for book: WidgetSnapshot.Book?) -> UIImage? {
    book?.coverFile
        .flatMap { WidgetSnapshot.directory?.appendingPathComponent($0) }
        .flatMap { UIImage(contentsOfFile: $0.path) }
}

// MARK: - Продолжить чтение

/// Что в кольце: книга, цель дня (ADR-080) или план к сроку (ADR-088).
enum RingMetric: String, AppEnum {
    case book, goal, deadline

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Кольцо"
    static let caseDisplayRepresentations: [RingMetric: DisplayRepresentation] = [
        .book: "Прогресс книги",
        .goal: "Цель дня",
        .deadline: "План к сроку",
    ]

    var metric: ReadingGlance.Metric {
        switch self {
        case .book: .book
        case .goal: .goal
        case .deadline: .deadline
        }
    }
}

struct ReadingWidgetIntent: WidgetConfigurationIntent {
    static let title: LocalizedStringResource = "Чтение"
    static let description = IntentDescription("Что показывать в кольце: прогресс книги, минуты сегодня против цели или сегодняшний план книги со сроком.")

    @Parameter(title: "Кольцо", default: .book)
    var ring: RingMetric
}

struct ReadingEntry: TimelineEntry {
    let date: Date
    let glance: ReadingGlance
    let metric: ReadingGlance.Metric
    let cover: UIImage?
}

struct ReadingProvider: AppIntentTimelineProvider {
    func placeholder(in context: Context) -> ReadingEntry {
        ReadingEntry(date: Date(), glance: ReadingGlance(.preview), metric: .book, cover: nil)
    }

    func snapshot(for configuration: ReadingWidgetIntent, in context: Context) async -> ReadingEntry {
        if context.isPreview {
            return ReadingEntry(date: Date(), glance: ReadingGlance(.preview), metric: configuration.ring.metric, cover: nil)
        }
        return entries(for: configuration)[0]
    }

    /// Снимок меняет приложение и само просит перерисовать; своё расписание —
    /// только смена дня: «сегодня» обнуляется в полночь.
    func timeline(for configuration: ReadingWidgetIntent, in context: Context) async -> Timeline<ReadingEntry> {
        let list = entries(for: configuration)
        return Timeline(entries: list, policy: .after(list[list.count - 1].date.addingTimeInterval(60)))
    }

    private func entries(for configuration: ReadingWidgetIntent) -> [ReadingEntry] {
        let now = Date()
        let snapshot = WidgetSnapshot.load()
        // Фокус включают, когда приложение не работает: книгу под фильтр выбирает виджет (ADR-066).
        let glance = ReadingGlance(snapshot, focus: FocusFilterStore.load())
        let cover = coverImage(for: glance.book)
        let midnight = Calendar.current.nextDate(after: now, matching: DateComponents(hour: 0, minute: 1), matchingPolicy: .nextTime)
            ?? now.addingTimeInterval(3600)
        // Завтра вчерашний план к сроку не действует — кольцо книги, пока приложение не посчитает новый.
        let tomorrow = ReadingGlance(book: glance.book, todaySeconds: 0, goalMinutes: glance.goalMinutes, streak: glance.streak, now: midnight)
        return [
            ReadingEntry(date: now, glance: glance, metric: configuration.ring.metric, cover: cover),
            ReadingEntry(date: midnight, glance: tomorrow, metric: configuration.ring.metric, cover: cover),
        ]
    }
}

struct ContinueReadingWidget: Widget {
    var body: some WidgetConfiguration {
        // Вид тот же, что был у статического виджета: уже поставленные остаются на месте.
        AppIntentConfiguration(kind: WidgetKind.continueReading.rawValue, intent: ReadingWidgetIntent.self, provider: ReadingProvider()) { entry in
            ContinueReadingView(entry: entry)
                .containerBackground(.fill.tertiary, for: .widget)
        }
        .configurationDisplayName(String(localized: "Продолжить чтение"))
        .description(String(localized: "Книга, которую вы читаете, и минуты сегодня против цели."))
        .supportedFamilies([.systemSmall, .systemMedium, .accessoryCircular, .accessoryRectangular, .accessoryInline])
    }
}

struct ContinueReadingView: View {
    let entry: ReadingEntry
    @Environment(\.widgetFamily) private var family
    @Environment(\.widgetRenderingMode) private var renderingMode
    /// Нет подложки — StandBy: крупное кольцо вместо обложки, смотрят издалека.
    @Environment(\.showsWidgetContainerBackground) private var showsBackground

    private var glance: ReadingGlance { entry.glance }
    private var metric: ReadingGlance.Metric { glance.effective(entry.metric) }

    var body: some View {
        Group {
            switch family {
            case .accessoryCircular:
                ring
            case .accessoryRectangular:
                VStack(alignment: .leading, spacing: 2) {
                    if metric == .book {
                        Text(glance.book?.title ?? "MBook").font(.headline).lineLimit(1).widgetAccentable()
                        Text(glance.detail(.book)).font(.caption).lineLimit(1)
                    } else if metric == .deadline {
                        Text(glance.book?.title ?? "MBook").font(.headline).lineLimit(1).widgetAccentable()
                        Text(glance.deadlineText).font(.caption).lineLimit(1)
                    } else {
                        Label("Цель дня", systemImage: glance.isGoalReached ? "checkmark.circle.fill" : "target")
                            .font(.headline).lineLimit(1).widgetAccentable()
                        Text(glance.goalText).font(.caption).lineLimit(1)
                    }
                    ProgressView(value: glance.fraction(metric)).widgetAccentable()
                }
            case .accessoryInline:
                Label(glance.inline(metric), systemImage: symbol(fill: true))
            case .systemMedium:
                HStack(spacing: 14) {
                    cover.frame(width: 84, height: 126)
                    VStack(alignment: .leading, spacing: 6) {
                        Text(glance.book?.title ?? String(localized: "Откройте книгу")).font(.headline).lineLimit(2)
                        Text(glance.book?.author ?? "").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        ProgressView(value: glance.bookFraction) {
                            Text(glance.detail(.book)).font(.caption2).lineLimit(1)
                        }
                        .widgetAccentable()
                        Spacer(minLength: 0)
                        // Срок у книги (ADR-088): сегодняшний план важнее общей цели.
                        if glance.deadline != nil { deadlineLine } else { goal }
                    }
                }
            default:
                if showsBackground {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(alignment: .top) {
                            cover.frame(width: 44, height: 66)
                            Spacer()
                            ring.scaleEffect(0.8)
                        }
                        Spacer(minLength: 0)
                        Text(glance.book?.title ?? "MBook").font(.caption.weight(.semibold)).lineLimit(2)
                        Text(glance.detail(.book)).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                    }
                } else {
                    // StandBy: подложки нет, виджет крупный — кольцо и одна строка.
                    VStack(spacing: 8) {
                        ring.scaleEffect(1.4).frame(maxHeight: .infinity)
                        Text(glance.book?.title ?? "MBook").font(.headline).lineLimit(1)
                        Text(metric == .book ? (glance.leftText ?? glance.percentText) : (metric == .deadline ? glance.deadlineText : glance.goalText))
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
            }
        }
        .widgetURL(glance.book.map { URL(string: "mbook://open?book=\($0.id.uuidString)")! })
    }

    /// Кольцо книги или цели. В монохроме (экран блокировки, StandBy ночью,
    /// тонированный главный экран) цвета нет — заполнение несёт акцент.
    private var ring: some View {
        Gauge(value: glance.fraction(metric)) {
            Image(systemName: symbol(fill: false))
        } currentValueLabel: {
            Text(glance.ringValue(metric))
        }
        .gaugeStyle(.accessoryCircularCapacity)
        .tint(tint)
        .widgetAccentable()
    }

    private func symbol(fill: Bool) -> String {
        switch metric {
        case .book: fill ? "book.fill" : "book"
        case .goal: "target"
        case .deadline: "calendar"
        }
    }

    private var tint: Color {
        switch metric {
        case .book: .indigo
        case .goal: glance.isGoalReached ? .green : .orange
        case .deadline: (glance.deadline?.isDone ?? false) ? .green : .teal
        }
    }

    /// План к сроку на сегодня — в среднем виджете вместо цели дня.
    private var deadlineLine: some View {
        HStack(spacing: 6) {
            Image(systemName: (glance.deadline?.isDone ?? false) ? "checkmark.circle.fill" : "calendar")
                .foregroundStyle((glance.deadline?.isDone ?? false) ? .green : .teal)
                .widgetAccentable()
            Text(glance.deadlineText).font(.caption).lineLimit(1)
        }
    }

    private var goal: some View {
        HStack(spacing: 6) {
            Image(systemName: glance.isGoalReached ? "checkmark.circle.fill" : "target")
                .foregroundStyle(glance.isGoalReached ? .green : .orange)
                .widgetAccentable()
            Text("Сегодня \(glance.todayMinutes) из \(glance.goalMinutes) мин").font(.caption)
            if glance.streak > 1 {
                Text("· \(glance.streak) дн. подряд").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private var cover: some View {
        if let image = entry.cover {
            CoverImage(image: image)
                .clipShape(RoundedRectangle(cornerRadius: 4))
        } else if renderingMode == .fullColor {
            RoundedRectangle(cornerRadius: 4)
                .fill(LinearGradient(colors: [.indigo, .teal], startPoint: .topLeading, endPoint: .bottomTrailing))
                .overlay(Image(systemName: "book.closed").foregroundStyle(.white))
        } else {
            // В монохроме градиент стал бы серым пятном — рамка и значок читаются лучше.
            RoundedRectangle(cornerRadius: 4)
                .strokeBorder(.secondary, lineWidth: 1)
                .overlay(Image(systemName: "book.closed"))
                .widgetAccentable()
        }
    }
}

/// Обложка в любом режиме отрисовки: в тонированном главном экране (iOS 18) без
/// подсказки система заливает картинку акцентом сплошным силуэтом — обесцвеченная
/// обложка остаётся узнаваемой.
struct CoverImage: View {
    let image: UIImage

    var body: some View {
        if #available(iOS 18.0, *) {
            Image(uiImage: image).resizable().widgetAccentedRenderingMode(.desaturated).aspectRatio(contentMode: .fill)
        } else {
            Image(uiImage: image).resizable().aspectRatio(contentMode: .fill)
        }
    }
}

// MARK: - Слово дня

/// Что показывать в виджете «Слово дня»: слово из словарика или цитату из подборки.
enum DailyContent: String, AppEnum {
    case word, quote

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Показывать"
    static let caseDisplayRepresentations: [DailyContent: DisplayRepresentation] = [
        .word: "Слово дня",
        .quote: "Цитату дня",
    ]
}

struct DailyWidgetIntent: WidgetConfigurationIntent {
    static let title: LocalizedStringResource = "Слово дня"
    static let description = IntentDescription("Слово из словарика или цитата из «Подборки дня».")

    @Parameter(title: "Показывать", default: .word)
    var content: DailyContent
}

struct DailyEntry: TimelineEntry {
    let date: Date
    let word: WidgetSnapshot.Word?
    let quote: WidgetSnapshot.Quote?
}

struct DailyProvider: AppIntentTimelineProvider {
    func placeholder(in context: Context) -> DailyEntry {
        DailyEntry(date: Date(), word: WidgetSnapshot.previewWord, quote: nil)
    }

    func snapshot(for configuration: DailyWidgetIntent, in context: Context) async -> DailyEntry {
        if context.isPreview {
            return configuration.content == .word
                ? placeholder(in: context)
                : DailyEntry(date: Date(), word: nil, quote: WidgetSnapshot.preview.quotes.first)
        }
        return entry(WidgetSnapshot.load(), at: Date(), content: configuration.content)
    }

    /// План на неделю уже в снимке: записи на каждую полночь, без приложения.
    func timeline(for configuration: DailyWidgetIntent, in context: Context) async -> Timeline<DailyEntry> {
        let snapshot = WidgetSnapshot.load()
        let days = DailySchedule.dates(from: Date())
        return Timeline(entries: days.map { entry(snapshot, at: $0, content: configuration.content) },
                        policy: .after(DailySchedule.end(of: days)))
    }

    /// Слова нет (словарик пуст) — цитата дня; цитаты нет — слово: пустой виджет хуже другого.
    private func entry(_ snapshot: WidgetSnapshot, at date: Date, content: DailyContent) -> DailyEntry {
        let word = snapshot.word(for: date)
        let quote = snapshot.quote(for: date)
        switch content {
        case .word: return DailyEntry(date: date, word: word, quote: word == nil ? quote : nil)
        case .quote: return DailyEntry(date: date, word: quote == nil ? word : nil, quote: quote)
        }
    }
}

struct WordOfTheDayWidget: Widget {
    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: WidgetKind.wordOfTheDay.rawValue, intent: DailyWidgetIntent.self, provider: DailyProvider()) { entry in
            DailyView(entry: entry)
                .containerBackground(Color(red: 0.97, green: 0.93, blue: 0.84), for: .widget)
        }
        .configurationDisplayName(String(localized: "Слово дня"))
        .description(String(localized: "Слово из словарика или цитата из «Подборки дня» — новое каждый день."))
        .supportedFamilies([.accessoryRectangular, .systemSmall, .systemMedium])
    }
}

struct DailyView: View {
    let entry: DailyEntry
    @Environment(\.widgetFamily) private var family
    @Environment(\.widgetRenderingMode) private var renderingMode

    private var ink: Color { renderingMode == .fullColor ? Color(red: 0.25, green: 0.18, blue: 0.10) : .primary }
    private var faded: Color { renderingMode == .fullColor ? Color(red: 0.45, green: 0.35, blue: 0.22) : .secondary }

    var body: some View {
        if let word = entry.word {
            wordView(word).widgetURL(URL(string: "mbook://vocabulary"))
        } else if let quote = entry.quote {
            quoteView(quote).widgetURL(URL(string: "mbook://open?book=\(quote.bookID.uuidString)"))
        } else {
            VStack(spacing: 6) {
                if family != .accessoryRectangular {
                    Image(systemName: "character.book.closed").font(.title2)
                }
                Text("Смотрите слова в словаре и выделяйте цитаты — здесь появится слово дня.")
                    .font(.caption).multilineTextAlignment(.center).minimumScaleFactor(0.7)
            }
            .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func wordView(_ word: WidgetSnapshot.Word) -> some View {
        if family == .accessoryRectangular {
            VStack(alignment: .leading, spacing: 1) {
                Text(word.term).font(.headline).lineLimit(1).widgetAccentable()
                Text(word.translation ?? word.context).font(.caption).lineLimit(2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            VStack(alignment: .leading, spacing: 4) {
                Text("Слово дня").font(.caption2.weight(.semibold)).foregroundStyle(faded).textCase(.uppercase)
                Text(word.term)
                    .font(.custom("Georgia", size: family == .systemSmall ? 22 : 26).weight(.semibold))
                    .foregroundStyle(ink).lineLimit(1).minimumScaleFactor(0.5)
                    .widgetAccentable()
                if let translation = word.translation {
                    Text(translation).font(.subheadline).foregroundStyle(ink).lineLimit(2)
                }
                if family == .systemMedium || word.translation == nil {
                    Text(word.context)
                        .font(.custom("Georgia", size: 13)).italic()
                        .foregroundStyle(faded).lineLimit(family == .systemMedium ? 3 : 4)
                }
                Spacer(minLength: 0)
                Text(word.title).font(.caption2).foregroundStyle(faded).lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private func quoteView(_ quote: WidgetSnapshot.Quote) -> some View {
        if family == .accessoryRectangular {
            VStack(alignment: .leading, spacing: 1) {
                Text(quote.text).font(.caption).lineLimit(3)
                Text(quote.title).font(.caption2.weight(.semibold)).lineLimit(1).widgetAccentable()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            VStack(alignment: .leading, spacing: 6) {
                Text(quote.text)
                    .font(.custom("Georgia", size: family == .systemSmall ? 14 : 16))
                    .foregroundStyle(ink)
                    .minimumScaleFactor(0.6)
                Spacer(minLength: 0)
                Text(family == .systemSmall ? quote.title : "\(quote.title) · \(quote.author)")
                    .font(.caption2).foregroundStyle(faded).lineLimit(1)
                    .widgetAccentable()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

// MARK: - Цитата дня

struct QuoteOfTheDayWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: WidgetKind.quoteOfTheDay.rawValue, provider: SnapshotProvider()) { entry in
            QuoteView(entry: entry)
                .containerBackground(Color(red: 0.97, green: 0.93, blue: 0.84), for: .widget)
        }
        .configurationDisplayName(String(localized: "Цитата дня"))
        .description(String(localized: "Каждый день — одна из ваших цитат."))
        .supportedFamilies([.systemMedium, .systemLarge])
    }
}

struct QuoteView: View {
    let entry: SnapshotEntry

    var body: some View {
        if let quote = entry.snapshot.quote(for: entry.date) {
            VStack(alignment: .leading, spacing: 8) {
                Text("«").font(.custom("Georgia", size: 34)).foregroundStyle(.brown).frame(height: 20, alignment: .top)
                Text(quote.text)
                    .font(.custom("Georgia", size: 16))
                    .foregroundStyle(Color(red: 0.25, green: 0.18, blue: 0.10))
                    .minimumScaleFactor(0.6)
                Spacer(minLength: 0)
                Text("\(quote.title) · \(quote.author)")
                    .font(.caption)
                    .foregroundStyle(Color(red: 0.45, green: 0.35, blue: 0.22))
                    .lineLimit(1)
            }
            .widgetURL(URL(string: "mbook://open?book=\(quote.bookID.uuidString)"))
        } else {
            VStack(spacing: 6) {
                Image(systemName: "quote.opening").font(.title)
                Text("Выделяйте в книгах то, что хочется помнить, — здесь появится цитата дня.")
                    .font(.caption).multilineTextAlignment(.center)
            }
            .foregroundStyle(.secondary)
        }
    }
}

// MARK: - Live Activity

struct ReadingLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: ReadingActivityAttributes.self) { context in
            HStack(spacing: 12) {
                Image(systemName: Self.symbol(context.state))
                    .font(.title2).foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 3) {
                    Text(context.attributes.title).font(.headline).lineLimit(1)
                    Text(context.state.chapter).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    if context.state.paper == nil || context.state.progression > 0 {
                        ProgressView(value: context.state.progression).tint(.orange)
                    }
                }
                // Бумажная книга (ADR-119): счётчик таймера.
                if let paper = context.state.paper {
                    PaperActivityTime(state: paper).font(.title3.monospacedDigit().weight(.semibold))
                } else if let left = context.state.minutesLeftInChapter {
                    VStack {
                        Text("\(left)").font(.title3.monospacedDigit().weight(.semibold))
                        Text("мин").font(.caption2).foregroundStyle(.secondary)
                    }
                }
            }
            .padding()
            .widgetURL(URL(string: "mbook://open?book=\(context.attributes.bookID.uuidString)"))
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Image(systemName: Self.symbol(context.state)).foregroundStyle(.orange)
                }
                DynamicIslandExpandedRegion(.center) {
                    Text(context.attributes.title).font(.headline).lineLimit(1)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    if let paper = context.state.paper {
                        PaperActivityTime(state: paper)
                    } else {
                        Text("\(Int(context.state.progression * 100)) %").monospacedDigit()
                    }
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading) {
                        Text(context.state.chapter).font(.caption).lineLimit(1)
                        ProgressView(value: context.state.progression).tint(.orange)
                    }
                }
            } compactLeading: {
                Image(systemName: Self.symbol(context.state)).foregroundStyle(.orange)
            } compactTrailing: {
                if let paper = context.state.paper {
                    PaperActivityTime(state: paper).frame(maxWidth: 56)
                } else {
                    Text(context.state.minutesLeftInChapter.map { String(localized: "\($0) м") } ?? "\(Int(context.state.progression * 100))%")
                        .monospacedDigit()
                }
            } minimal: {
                Image(systemName: context.state.paper == nil ? "book.fill" : "timer").foregroundStyle(.orange)
            }
        }
    }

    static func symbol(_ state: ReadingActivityAttributes.ContentState) -> String {
        if let paper = state.paper { return paper.timerStart == nil ? "pause.circle.fill" : "timer" }
        return state.isSpeaking ? "speaker.wave.2.fill" : "book.fill"
    }
}

/// Время бумажного чтения: идёт — счётчик системы, на паузе — число.
struct PaperActivityTime: View {
    let state: PaperActivityState

    var body: some View {
        if let start = state.timerStart {
            Text(timerInterval: start...Date.distantFuture, countsDown: false)
                .monospacedDigit()
                .multilineTextAlignment(.trailing)
        } else {
            Text(Self.clock(state.elapsed)).monospacedDigit().foregroundStyle(.secondary)
        }
    }

    static func clock(_ seconds: Double) -> String {
        let total = Int(seconds)
        return total >= 3600
            ? String(format: "%d:%02d:%02d", total / 3600, total % 3600 / 60, total % 60)
            : String(format: "%d:%02d", total / 60, total % 60)
    }
}
