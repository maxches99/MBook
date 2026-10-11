import MBookLibrary
import SwiftUI

/// «Конец книги»: оценить, записать пару слов, отметить прочитанной и взять
/// следующую книгу серии.
public struct BookEndView: View {
    let record: BookRecord
    let next: BookRecord?
    let onFinish: (_ rating: Int?, _ review: String?) -> Void
    let onOpenNext: ((BookRecord) -> Void)?
    let onClose: () -> Void
    /// Мини-карта прочитанного (ADR-060): где шло медленнее, где останавливались.
    let heatmap: BookHeatmap?
    /// Перечитывание дочитано (ADR-099): «Сравнить с прошлым прочтением».
    let onCompare: (() -> Void)?

    @State private var rating: Int?
    @State private var review = ""

    public init(
        record: BookRecord,
        next: BookRecord?,
        onFinish: @escaping (_ rating: Int?, _ review: String?) -> Void,
        onOpenNext: ((BookRecord) -> Void)?,
        onClose: @escaping () -> Void,
        heatmap: BookHeatmap? = nil,
        onCompare: (() -> Void)? = nil
    ) {
        self.onCompare = onCompare
        self.record = record
        self.next = next
        self.onFinish = onFinish
        self.onOpenNext = onOpenNext
        self.onClose = onClose
        self.heatmap = heatmap
        _rating = State(initialValue: record.rating)
        _review = State(initialValue: record.review ?? "")
    }

    public var body: some View {
        VStack(spacing: 18) {
            VStack(spacing: 6) {
                Image(systemName: "book.closed.fill").font(.system(size: 36)).foregroundStyle(.tint)
                Text("Конец книги").font(.title2.weight(.semibold))
                Text(record.title).font(.headline).multilineTextAlignment(.center)
                Text(record.authorLine).font(.subheadline).foregroundStyle(.secondary)
                // Был срок «дочитать к» (ADR-088): успели ли. Отметка «прочитано» его снимет.
                if let deadline = record.deadline, record.finishedAt == nil,
                   let line = DeadlinePlan.finishLine(deadline) {
                    Label(line, systemImage: "calendar.badge.checkmark")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.green)
                        .padding(.top, 4)
                }
            }
            if let heatmap, heatmap.hasData { miniMap(heatmap) }
            stars
            TextField("Пара слов о книге — для себя", text: $review, axis: .vertical)
                .lineLimit(2...5)
                .textFieldStyle(.roundedBorder)
            VStack(spacing: 10) {
                Button {
                    onFinish(rating, review)
                    onClose()
                } label: {
                    Label(record.finishedAt == nil ? String(localized: "Отметить прочитанной") : String(localized: "Сохранить"), systemImage: "checkmark.circle")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                if let onCompare {
                    Button {
                        onFinish(rating, review)
                        onCompare()
                    } label: {
                        Label("Сравнить с прошлым прочтением", systemImage: "rectangle.split.2x1")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                }
                if let next, let onOpenNext {
                    Button {
                        onFinish(rating, review)
                        onOpenNext(next)
                    } label: {
                        VStack(spacing: 2) {
                            Text("Следующая в серии")
                            Text(next.title).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                }
                Button("Не сейчас", action: onClose)
                    .buttonStyle(.borderless)
            }
        }
        .padding(24)
        .frame(maxWidth: 440)
    }

    /// Мини-версия карты: полоса и одна строка — самая медленная глава.
    private func miniMap(_ heatmap: BookHeatmap) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Как читалась книга")
                Spacer()
                Text(ReadingStats.duration(heatmap.totalSeconds))
            }
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)
            BookHeatmapPanel(heatmap: heatmap, barHeight: 14, showsLegend: false)
            if let slowest = heatmap.slowestChapters(limit: 1).first, let relative = slowest.relativePace, relative < 0.92 {
                Text("Медленнее всего — «\(slowest.title)», на \(Int(((1 - relative) * 100).rounded())) %")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
    }

    private var stars: some View {
        HStack(spacing: 8) {
            ForEach(1...5, id: \.self) { value in
                Button {
                    rating = rating == value ? nil : value
                } label: {
                    Image(systemName: (rating ?? 0) >= value ? "star.fill" : "star")
                        .font(.title2)
                        .foregroundStyle((rating ?? 0) >= value ? Color.orange : Color.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(value) из 5")
                .accessibilityAddTraits(rating == value ? .isSelected : [])
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Оценка")
    }
}
