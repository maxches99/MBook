import MBookLibrary
import MBookSharedUI
import SwiftUI
import WidgetKit

@main
struct MBookWidgets: WidgetBundle {
    var body: some Widget {
        ContinueReadingWidget()
        QuoteOfTheDayWidget()
        ReadingLiveActivity()
    }
}

// MARK: - Данные

struct SnapshotEntry: TimelineEntry {
    let date: Date
    let snapshot: WidgetSnapshot
    let cover: UIImage?
}

struct SnapshotProvider: TimelineProvider {
    func placeholder(in context: Context) -> SnapshotEntry {
        SnapshotEntry(date: Date(), snapshot: .preview, cover: nil)
    }

    func getSnapshot(in context: Context, completion: @escaping (SnapshotEntry) -> Void) {
        completion(context.isPreview ? placeholder(in: context) : entry(at: Date()))
    }

    /// Снимок меняет приложение и само просит перерисовать; своё расписание —
    /// только смена дня: цитата дня и «сегодня» обнуляются в полночь.
    func getTimeline(in context: Context, completion: @escaping (Timeline<SnapshotEntry>) -> Void) {
        let now = Date()
        let midnight = Calendar.current.nextDate(after: now, matching: DateComponents(hour: 0, minute: 1), matchingPolicy: .nextTime) ?? now.addingTimeInterval(3600)
        var tomorrow = entry(at: midnight)
        tomorrow = SnapshotEntry(date: midnight, snapshot: { var s = tomorrow.snapshot; s.todaySeconds = 0; return s }(), cover: tomorrow.cover)
        completion(Timeline(entries: [entry(at: now), tomorrow], policy: .after(midnight.addingTimeInterval(60))))
    }

    private func entry(at date: Date) -> SnapshotEntry {
        let snapshot = WidgetSnapshot.load()
        let cover = snapshot.current?.coverFile
            .flatMap { WidgetSnapshot.directory?.appendingPathComponent($0) }
            .flatMap { UIImage(contentsOfFile: $0.path) }
        return SnapshotEntry(date: date, snapshot: snapshot, cover: cover)
    }
}

extension WidgetSnapshot {
    static let preview = WidgetSnapshot(
        current: .init(id: UUID(), title: String(localized: "Мастер и Маргарита"), author: String(localized: "Михаил Булгаков"), progression: 0.42, coverFile: nil),
        todaySeconds: 14 * 60, goalMinutes: 20, streak: 5,
        quotes: [.init(text: String(localized: "Рукописи не горят."), note: nil, title: String(localized: "Мастер и Маргарита"), author: String(localized: "Михаил Булгаков"), bookID: UUID())],
        updatedAt: Date()
    )
}

// MARK: - Продолжить чтение

struct ContinueReadingWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "continue-reading", provider: SnapshotProvider()) { entry in
            ContinueReadingView(entry: entry)
                .containerBackground(.fill.tertiary, for: .widget)
        }
        .configurationDisplayName(String(localized: "Продолжить чтение"))
        .description(String(localized: "Книга, которую вы читаете, и минуты сегодня против цели."))
        .supportedFamilies([.systemSmall, .systemMedium, .accessoryCircular, .accessoryRectangular])
    }
}

struct ContinueReadingView: View {
    let entry: SnapshotEntry
    @Environment(\.widgetFamily) private var family

    private var snapshot: WidgetSnapshot { entry.snapshot }
    private var minutes: Int { Int(snapshot.todaySeconds / 60) }

    var body: some View {
        Group {
            switch family {
            case .accessoryCircular:
                Gauge(value: snapshot.goalFraction) {
                    Image(systemName: "book")
                } currentValueLabel: {
                    Text("\(minutes)")
                }
                .gaugeStyle(.accessoryCircularCapacity)
            case .accessoryRectangular:
                VStack(alignment: .leading) {
                    Text(snapshot.current?.title ?? "MBook").font(.headline).lineLimit(1)
                    Text("\(percent) · \(minutes) из \(snapshot.goalMinutes) мин").font(.caption)
                    ProgressView(value: snapshot.goalFraction)
                }
            case .systemMedium:
                HStack(spacing: 14) {
                    cover.frame(width: 84, height: 126)
                    VStack(alignment: .leading, spacing: 6) {
                        Text(snapshot.current?.title ?? String(localized: "Откройте книгу")).font(.headline).lineLimit(2)
                        Text(snapshot.current?.author ?? "").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        ProgressView(value: snapshot.current?.progression ?? 0) { Text(percent).font(.caption2) }
                        Spacer(minLength: 0)
                        goal
                    }
                }
            default:
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .top) {
                        cover.frame(width: 44, height: 66)
                        Spacer()
                        Gauge(value: snapshot.goalFraction) { EmptyView() } currentValueLabel: { Text("\(minutes)") }
                            .gaugeStyle(.accessoryCircularCapacity)
                            .tint(.orange)
                            .scaleEffect(0.8)
                    }
                    Spacer(minLength: 0)
                    Text(snapshot.current?.title ?? "MBook").font(.caption.weight(.semibold)).lineLimit(2)
                    Text(percent).font(.caption2).foregroundStyle(.secondary)
                }
            }
        }
        .widgetURL(snapshot.current.map { URL(string: "mbook://open?book=\($0.id.uuidString)")! })
    }

    private var percent: String {
        "\(Int(((snapshot.current?.progression ?? 0) * 100).rounded())) %"
    }

    private var goal: some View {
        HStack(spacing: 6) {
            Image(systemName: snapshot.goalFraction >= 1 ? "checkmark.circle.fill" : "target")
                .foregroundStyle(snapshot.goalFraction >= 1 ? .green : .orange)
            Text("Сегодня \(minutes) из \(snapshot.goalMinutes) мин").font(.caption)
            if snapshot.streak > 1 {
                Text("· \(snapshot.streak) дн. подряд").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private var cover: some View {
        if let image = entry.cover {
            Image(uiImage: image).resizable().aspectRatio(contentMode: .fill)
                .clipShape(RoundedRectangle(cornerRadius: 4))
        } else {
            RoundedRectangle(cornerRadius: 4)
                .fill(LinearGradient(colors: [.indigo, .teal], startPoint: .topLeading, endPoint: .bottomTrailing))
                .overlay(Image(systemName: "book.closed").foregroundStyle(.white))
        }
    }
}

// MARK: - Цитата дня

struct QuoteOfTheDayWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "quote-of-the-day", provider: SnapshotProvider()) { entry in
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
                Image(systemName: context.state.isSpeaking ? "speaker.wave.2.fill" : "book.fill")
                    .font(.title2).foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 3) {
                    Text(context.attributes.title).font(.headline).lineLimit(1)
                    Text(context.state.chapter).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    ProgressView(value: context.state.progression).tint(.orange)
                }
                if let left = context.state.minutesLeftInChapter {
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
                    Image(systemName: context.state.isSpeaking ? "speaker.wave.2.fill" : "book.fill").foregroundStyle(.orange)
                }
                DynamicIslandExpandedRegion(.center) {
                    Text(context.attributes.title).font(.headline).lineLimit(1)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    Text("\(Int(context.state.progression * 100)) %").monospacedDigit()
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading) {
                        Text(context.state.chapter).font(.caption).lineLimit(1)
                        ProgressView(value: context.state.progression).tint(.orange)
                    }
                }
            } compactLeading: {
                Image(systemName: context.state.isSpeaking ? "speaker.wave.2.fill" : "book.fill").foregroundStyle(.orange)
            } compactTrailing: {
                Text(context.state.minutesLeftInChapter.map { String(localized: "\($0) м") } ?? "\(Int(context.state.progression * 100))%")
                    .monospacedDigit()
            } minimal: {
                Image(systemName: "book.fill").foregroundStyle(.orange)
            }
        }
    }
}
