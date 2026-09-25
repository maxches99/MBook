#if canImport(UIKit)
import MBookReader
import MBookTypeset
import SwiftUI

/// Поиск по книге: поле, прогресс прохода по главам, результаты по главам.
struct SearchView: View {
    let model: ReaderViewModel
    let onSelect: (SearchHit) -> Void

    @State private var query = ""
    @FocusState private var isFieldFocused: Bool
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                field
                if model.isSearching {
                    ProgressView(value: model.searchProgress)
                        .progressViewStyle(.linear)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 4)
                }
                results
            }
            .navigationTitle("Поиск")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Закрыть") { dismiss() }
                }
            }
        }
        .onAppear {
            query = model.searchQuery
            isFieldFocused = model.searchHits.isEmpty
        }
        // Запрос уходит после паузы в наборе: `task(id:)` сам отменяет предыдущий.
        .task(id: query) {
            guard query != model.searchQuery else { return }
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            model.runSearch(query)
        }
    }

    private var field: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Слово или фраза", text: $query)
                .focused($isFieldFocused)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .onSubmit { model.runSearch(query) }
            if !query.isEmpty {
                Button {
                    query = ""
                    model.clearSearch()
                } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary)
                }
                .accessibilityLabel("Очистить")
            }
        }
        .padding(10)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 10))
        .padding(16)
    }

    @ViewBuilder
    private var results: some View {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count < 2 {
            ContentUnavailableView(
                String(localized: "Поиск по тексту книги"),
                systemImage: "text.magnifyingglass",
                description: Text("Регистр и «ё» не важны. Нужно хотя бы две буквы.")
            )
        } else if model.searchHits.isEmpty && !model.isSearching && model.searchQuery == query {
            ContentUnavailableView.search(text: trimmed)
        } else {
            List {
                if !model.searchHits.isEmpty {
                    Text(summary)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .listRowBackground(Color.clear)
                }
                ForEach(groups, id: \.spineIndex) { group in
                    Section(model.title(forSpineIndex: group.spineIndex)) {
                        ForEach(group.hits) { hit in
                            Button { onSelect(hit) } label: {
                                Text(attributed(hit))
                                    .font(.subheadline)
                                    .lineLimit(3)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
        }
    }

    private var summary: String {
        let count = model.searchHits.count
        if model.searchIsTruncated { return String(localized: "Показаны первые \(count) — уточните запрос") }
        let suffix = model.isSearching ? String(localized: " — ищу дальше…") : ""
        return String(localized: "Найдено: \(count)\(suffix)")
    }

    private var groups: [(spineIndex: Int, hits: [SearchHit])] {
        var result: [(spineIndex: Int, hits: [SearchHit])] = []
        for hit in model.searchHits {
            if result.last?.spineIndex == hit.spineIndex {
                result[result.count - 1].hits.append(hit)
            } else {
                result.append((hit.spineIndex, [hit]))
            }
        }
        return result
    }

    /// Фрагмент с выделенным совпадением.
    private func attributed(_ hit: SearchHit) -> AttributedString {
        var text = AttributedString(hit.snippet)
        let nsSnippet = hit.snippet as NSString
        guard hit.highlight.location + hit.highlight.length <= nsSnippet.length,
              let range = Range(hit.highlight, in: hit.snippet),
              let attributedRange = Range(range, in: text)
        else { return text }
        text[attributedRange].font = .subheadline.bold()
        text[attributedRange].backgroundColor = .yellow.opacity(0.35)
        return text
    }
}
#endif
