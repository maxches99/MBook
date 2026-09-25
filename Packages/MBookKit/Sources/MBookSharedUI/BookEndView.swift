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

    @State private var rating: Int?
    @State private var review = ""

    public init(
        record: BookRecord,
        next: BookRecord?,
        onFinish: @escaping (_ rating: Int?, _ review: String?) -> Void,
        onOpenNext: ((BookRecord) -> Void)?,
        onClose: @escaping () -> Void
    ) {
        self.record = record
        self.next = next
        self.onFinish = onFinish
        self.onOpenNext = onOpenNext
        self.onClose = onClose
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
            }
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
