import MBookWatchLink
import SwiftUI
import WidgetKit

/// Виджеты циферблата и смарт-стопки часов (ADR-093): кольцо цели, проценты книги,
/// слово дня. Данные — последний снимок с iPhone в общей папке часов.
@main
struct MBookWatchWidgets: WidgetBundle {
    var body: some Widget {
        GoalWidget()
        BookWidget()
        WordWidget()
    }
}

struct WatchEntry: TimelineEntry {
    let date: Date
    let snapshot: WatchSnapshot
    let relevance: TimelineEntryRelevance?
}

/// Записи — на моменты, когда меняется день или то, насколько виджет к месту
/// (`WatchRelevance.timeline`): утро, вечер, полночь.
struct WatchProvider: TimelineProvider {
    enum Kind { case reading, word }
    let kind: Kind

    func placeholder(in context: Context) -> WatchEntry {
        WatchEntry(date: Date(), snapshot: .placeholder, relevance: nil)
    }

    func getSnapshot(in context: Context, completion: @escaping (WatchEntry) -> Void) {
        let snapshot = context.isPreview && WatchShelf.load().updatedAt == .distantPast ? .placeholder : WatchShelf.load()
        completion(entry(snapshot, at: Date()))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<WatchEntry>) -> Void) {
        let snapshot = WatchShelf.load()
        let entries = WatchRelevance.timeline(from: Date()).map { entry(snapshot, at: $0) }
        completion(Timeline(entries: entries, policy: .atEnd))
    }

    private func entry(_ snapshot: WatchSnapshot, at date: Date) -> WatchEntry {
        let score: Float
        switch kind {
        case .reading:
            score = WatchRelevance.reading(snapshot, at: date)
        case .word:
            let day = WatchSnapshot.dayKey(date)
            let answered = snapshot.pick(for: date)?.word.flatMap { WatchShelf.answer(for: $0.id, day: day) } != nil
            score = WatchRelevance.word(snapshot, answered: answered, at: date)
        }
        return WatchEntry(date: date, snapshot: snapshot, relevance: TimelineEntryRelevance(score: score))
    }
}

extension WatchSnapshot {
    static let placeholder = WatchSnapshot(
        reading: Reading(title: "Война и мир", author: "Лев Толстой", progression: 0.42, secondsLeft: 1500,
                         todaySeconds: 18 * 60, goalMinutes: 30, streak: 5),
        picks: [DayPick(day: WatchSnapshot.dayKey(Date()),
                        word: Word(id: UUID(), term: "serendipity", translation: "счастливая случайность",
                                   context: "It was pure serendipity.", title: "A Book"))],
        updatedAt: Date()
    )
}

// MARK: - Цель дня

struct GoalWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: WatchWidgetKind.goal, provider: WatchProvider(kind: .reading)) { entry in
            GoalWidgetView(entry: entry)
                .containerBackground(.fill.tertiary, for: .widget)
                .widgetURL(URL(string: "mbookwatch://goal"))
        }
        .configurationDisplayName("Цель дня")
        .description("Минуты чтения сегодня против цели и серия дней.")
        .supportedFamilies([.accessoryCircular, .accessoryCorner, .accessoryRectangular, .accessoryInline])
    }
}

struct GoalWidgetView: View {
    let entry: WatchEntry
    @Environment(\.widgetFamily) private var family

    var body: some View {
        let glance = WatchGlance(entry.snapshot.reading, at: entry.date)
        switch family {
        case .accessoryCircular:
            Gauge(value: glance.goalFraction) {
                Image(systemName: "book")
            } currentValueLabel: {
                Text("\(glance.todayMinutes)")
            }
            .gaugeStyle(.accessoryCircularCapacity)
            .widgetAccentable()
        case .accessoryCorner:
            Text("\(glance.todayMinutes)")
                .font(.title3.monospacedDigit())
                .widgetCurvesContent()
                .widgetLabel {
                    Gauge(value: glance.goalFraction) { Text("Цель") }
                        .gaugeStyle(.accessoryLinearCapacity)
                }
        case .accessoryRectangular:
            VStack(alignment: .leading, spacing: 2) {
                Text("Цель дня").font(.headline).widgetAccentable()
                Text(glance.goalText)
                if glance.streak > 0 {
                    Label("Серия: \(glance.streak) дн.", systemImage: "flame.fill").foregroundStyle(.secondary)
                }
                Gauge(value: glance.goalFraction) { EmptyView() }
                    .gaugeStyle(.accessoryLinearCapacity)
                    .widgetAccentable()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        default:
            Label(glance.inlineGoal, systemImage: "target")
        }
    }
}

// MARK: - Книга

struct BookWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: WatchWidgetKind.book, provider: WatchProvider(kind: .reading)) { entry in
            BookWidgetView(entry: entry)
                .containerBackground(.fill.tertiary, for: .widget)
                .widgetURL(URL(string: "mbookwatch://book"))
        }
        .configurationDisplayName("Книга")
        .description("Сколько прочитано в текущей книге и сколько осталось.")
        .supportedFamilies([.accessoryCircular, .accessoryCorner, .accessoryRectangular, .accessoryInline])
    }
}

struct BookWidgetView: View {
    let entry: WatchEntry
    @Environment(\.widgetFamily) private var family

    var body: some View {
        let glance = WatchGlance(entry.snapshot.reading, at: entry.date)
        switch family {
        case .accessoryCircular:
            Gauge(value: glance.bookFraction) {
                Image(systemName: "book.closed")
            } currentValueLabel: {
                Text("\(glance.percent)")
            }
            .gaugeStyle(.accessoryCircularCapacity)
            .widgetAccentable()
        case .accessoryCorner:
            Text(glance.percentText)
                .font(.title3.monospacedDigit())
                .widgetCurvesContent()
                .widgetLabel {
                    Text(entry.snapshot.reading.title ?? "MBook")
                }
        case .accessoryRectangular:
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.snapshot.reading.title ?? String(localized: "Нет книги"))
                    .font(.headline)
                    .lineLimit(1)
                    .widgetAccentable()
                Text(glance.progressLine).lineLimit(2)
                Gauge(value: glance.bookFraction) { EmptyView() }
                    .gaugeStyle(.accessoryLinearCapacity)
                    .widgetAccentable()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        default:
            Label(glance.inlineBook, systemImage: "book")
        }
    }
}

// MARK: - Слово дня

struct WordWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: WatchWidgetKind.word, provider: WatchProvider(kind: .word)) { entry in
            WordWidgetView(entry: entry)
                .containerBackground(.fill.tertiary, for: .widget)
                .widgetURL(URL(string: "mbookwatch://word"))
        }
        .configurationDisplayName("Слово дня")
        .description("Слово из словарика, которое пора повторить.")
        .supportedFamilies([.accessoryRectangular, .accessoryInline])
    }
}

struct WordWidgetView: View {
    let entry: WatchEntry
    @Environment(\.widgetFamily) private var family

    var body: some View {
        let word = entry.snapshot.pick(for: entry.date)?.word
        switch family {
        case .accessoryRectangular:
            VStack(alignment: .leading, spacing: 2) {
                Text("Слово дня").font(.caption2).foregroundStyle(.secondary)
                Text(word?.term ?? "—").font(.headline).lineLimit(1).widgetAccentable()
                Text(word?.translation ?? word?.context ?? String(localized: "Слов пока нет"))
                    .font(.caption)
                    .lineLimit(2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        default:
            Label(word.map { String(localized: "Слово дня: \($0.term)") } ?? String(localized: "Слов пока нет"),
                  systemImage: "character.book.closed")
        }
    }
}
