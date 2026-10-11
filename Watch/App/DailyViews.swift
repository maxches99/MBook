import MBookWatchLink
import SwiftUI

/// Слово дня из словарика: слово и предложение, перевод — по нажатию, потом
/// «помню» или «не помню». Ответ уходит на iPhone и двигает повторение слова.
struct WordView: View {
    @Environment(WatchStore.self) private var store
    @State private var revealed: UUID?

    var body: some View {
        TimelineView(.everyMinute) { context in
            let day = WatchSnapshot.dayKey(context.date)
            if let word = store.snapshot.pick(for: context.date)?.word {
                card(word, day: day)
            } else {
                ContentUnavailableView {
                    Label("Слов пока нет", systemImage: "character.book.closed")
                } description: {
                    Text("Слова попадают в словарик, когда их смотрят в словаре при чтении")
                }
            }
        }
        .navigationTitle("Слово дня")
    }

    private func card(_ word: WatchSnapshot.Word, day: String) -> some View {
        let answer = store.answer(for: word, on: day)
        return ScrollView {
            VStack(alignment: .leading, spacing: 6) {
                Text(word.term).font(.title3.bold())
                if let translation = word.translation, !translation.isEmpty {
                    if revealed == word.id || answer != nil {
                        Text(translation).font(.body).foregroundStyle(.green)
                    } else {
                        Button("Показать перевод") { revealed = word.id }
                            .font(.footnote)
                    }
                }
                Text(word.context).font(.footnote).foregroundStyle(.secondary)
                Text(word.title).font(.caption2).foregroundStyle(.tertiary)
                if let answer {
                    Label(answer ? "Помню" : "Повторю ещё", systemImage: answer ? "checkmark.circle" : "arrow.clockwise")
                        .font(.footnote)
                        .foregroundStyle(answer ? .green : .orange)
                        .padding(.top, 4)
                } else {
                    HStack {
                        Button("Не помню") { store.answer(word, on: day, remembered: false) }
                            .tint(.orange)
                        Button("Помню") { store.answer(word, on: day, remembered: true) }
                            .tint(.green)
                    }
                    .padding(.top, 4)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// Цитата дня из «Подборки дня» — та же, что в виджете iPhone.
struct QuoteView: View {
    @Environment(WatchStore.self) private var store

    var body: some View {
        TimelineView(.everyMinute) { context in
            if let quote = store.snapshot.pick(for: context.date)?.quote {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("«\(quote.text)»").font(.body)
                        Text(quote.author.isEmpty ? quote.title : "\(quote.author), «\(quote.title)»")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                ContentUnavailableView {
                    Label("Цитат пока нет", systemImage: "quote.opening")
                } description: {
                    Text("Выделите в книге то, что хочется помнить")
                }
            }
        }
        .navigationTitle("Цитата дня")
    }
}
