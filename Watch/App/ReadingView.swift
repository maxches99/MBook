import MBookWatchLink
import SwiftUI

/// Цель дня кольцом, серия и текущая книга: «42 % · ~25 мин до конца».
struct ReadingView: View {
    @Environment(WatchStore.self) private var store

    var body: some View {
        TimelineView(.everyMinute) { context in
            let glance = WatchGlance(store.snapshot.reading, at: context.date)
            ScrollView {
                VStack(spacing: 8) {
                    ZStack {
                        // Обводка — внутри рамки: иначе её край обрезает прокрутка.
                        Circle().inset(by: 4.5).stroke(.green.opacity(0.25), lineWidth: 9)
                        Circle()
                            .inset(by: 4.5)
                            .trim(from: 0, to: glance.goalFraction)
                            .stroke(.green, style: StrokeStyle(lineWidth: 9, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                        VStack(spacing: 0) {
                            Text("\(glance.todayMinutes)")
                                .font(.title2.bold().monospacedDigit())
                            Text("из \(glance.goalMinutes) мин")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(width: 92, height: 92)
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(Text("Цель дня: \(glance.goalText)"))

                    if glance.streak > 0 {
                        Label("Серия: \(glance.streak) дн.", systemImage: "flame.fill")
                            .font(.footnote)
                            .foregroundStyle(.orange)
                    }

                    if let title = store.snapshot.reading.title {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(title).font(.headline).lineLimit(2)
                            if let author = store.snapshot.reading.author, !author.isEmpty {
                                Text(author).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                            }
                            ProgressView(value: glance.bookFraction)
                            Text(glance.progressLine)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        }
        .navigationTitle("Чтение")
    }
}
