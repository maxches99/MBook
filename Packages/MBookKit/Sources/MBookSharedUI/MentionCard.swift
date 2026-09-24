import MBookTypeset
import SwiftUI

/// Карточка «Кто это?»: где имя встретилось впервые, сколько раз всего,
/// переход туда и ко всем упоминаниям.
public struct MentionCard: View {
    let name: String
    let first: SearchHit?
    let count: Int
    let isTruncated: Bool
    let chapterTitle: String?
    let onGo: () -> Void
    let onAll: () -> Void

    public init(
        name: String, first: SearchHit?, count: Int, isTruncated: Bool, chapterTitle: String?,
        onGo: @escaping () -> Void, onAll: @escaping () -> Void
    ) {
        self.name = name
        self.first = first
        self.count = count
        self.isTruncated = isTruncated
        self.chapterTitle = chapterTitle
        self.onGo = onGo
        self.onAll = onAll
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(name).font(.headline)
            if let first {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Впервые\(chapterTitle.map { " — \($0)" } ?? "")")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(snippet(first))
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    Button("Перейти", systemImage: "arrow.turn.down.right", action: onGo)
                    Spacer()
                    if count > 1 {
                        Button("Все: \(count)\(isTruncated ? "+" : "")", action: onAll)
                    }
                }
                .buttonStyle(.borderless)
            } else {
                Text("В книге больше не встречается.").foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .frame(maxWidth: 380, alignment: .leading)
    }

    private func snippet(_ hit: SearchHit) -> AttributedString {
        var text = AttributedString(hit.snippet)
        if let range = Range(hit.highlight, in: hit.snippet), let attributed = Range(range, in: text) {
            text[attributed].font = .callout.bold()
            text[attributed].backgroundColor = .yellow.opacity(0.35)
        }
        return text
    }
}
