import MBookLibrary
import SwiftUI

/// «Что почитать» (ADR-121): сколько времени, настроение, вид — и 3–5 книг с полки с
/// причинами. Лист на iPhone, iPad и Mac; открыть книгу — дело того, кто показал лист.
public struct ReadNextSheet: View {
    @State private var model: ReadNextModel
    @State private var showsHidden = false
    @Environment(\.dismiss) private var dismiss
    private let onOpen: (BookRecord) -> Void

    public init(store: LibraryStore, onOpen: @escaping (BookRecord) -> Void) {
        _model = State(wrappedValue: ReadNextModel(store: store))
        self.onOpen = onOpen
    }

    public var body: some View {
        NavigationStack {
            List {
                Section { ReadNextRequestControls(model: model) }
                results
                footer
            }
            .navigationTitle("Что почитать")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Готово") { dismiss() } }
            }
            .navigationDestination(isPresented: $showsHidden) { ReadNextHiddenList(model: model) }
            .safeAreaInset(edge: .bottom) { undoBar }
            .task { await model.load() }
        }
        #if os(macOS)
        .frame(minWidth: 540, minHeight: 620)
        #endif
    }

    @ViewBuilder
    private var results: some View {
        if model.isLoading, model.picks.isEmpty, model.empty == nil {
            Section {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("Подбираю…").foregroundStyle(.secondary)
                }
            }
        } else if let empty = model.empty {
            Section { ReadNextEmptyView(empty: empty, model: model) { showsHidden = true } }
        } else {
            Section {
                ForEach(model.picks) { pick in
                    ReadNextCard(pick: pick, model: model) {
                        model.prepareOpening(pick)
                        onOpen(pick.book)
                    }
                }
            } footer: {
                Text("Подходит книг: \(model.matching)")
            }
        }
    }

    @ViewBuilder
    private var footer: some View {
        Section {
            if model.empty == nil, !model.picks.isEmpty {
                Button {
                    model.more()
                } label: {
                    Label(model.hasMore ? "Ещё варианты" : "Показать сначала",
                          systemImage: model.hasMore ? "arrow.triangle.2.circlepath" : "arrow.counterclockwise")
                }
            }
            if model.hidden > 0 {
                Button {
                    showsHidden = true
                } label: {
                    Label("Скрытые: \(model.hidden)", systemImage: "eye.slash")
                }
            }
        } footer: {
            Text("Подбор — на устройстве: по вашим оценкам, циклам, жанрам, темпу чтения и аннотациям книг.")
        }
    }

    @ViewBuilder
    private var undoBar: some View {
        if let undo = model.undo {
            HStack(spacing: 12) {
                Text(undo.message).font(.callout).lineLimit(2)
                Spacer(minLength: 8)
                Button("Отменить") { Task { await model.undoDismiss() } }
                    .buttonStyle(.borderless)
                    .fontWeight(.semibold)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
            .task(id: undo.id) {
                try? await Task.sleep(for: .seconds(6))
                model.clearUndo(undo.id)
            }
        }
    }
}

/// Время, настроение, вид.
struct ReadNextRequestControls: View {
    let model: ReadNextModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("Сколько есть времени", selection: Binding(
                get: { model.request.time },
                set: { time in model.update { $0.time = time } }
            )) {
                ForEach(ReadNextRequest.Time.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)

            Text("Настроение").font(.subheadline).foregroundStyle(.secondary)
            TagFlowLayout(spacing: 6) {
                ForEach(ReadNextRequest.Mood.allCases) { mood in
                    ReadNextChip(title: mood.title, symbol: mood.symbol, isOn: model.request.moods.contains(mood)) {
                        model.update { $0.toggle(mood) }
                    }
                }
            }

            Text("Вид").font(.subheadline).foregroundStyle(.secondary)
            TagFlowLayout(spacing: 6) {
                ForEach(ReadNextRequest.Format.allCases) { format in
                    ReadNextChip(title: format.title, symbol: format.symbol, isOn: model.request.formats.contains(format)) {
                        model.update { $0.toggle(format) }
                    }
                }
            }
        }
        .padding(.vertical, 4)
    }
}

/// Плашка-переключатель настроения или вида.
struct ReadNextChip: View {
    let title: String
    let symbol: String
    let isOn: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .font(.callout)
                .lineLimit(1)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Capsule().fill(isOn ? Color.accentColor.opacity(0.22) : Color.secondary.opacity(0.12)))
                .foregroundStyle(isOn ? Color.accentColor : Color.primary)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}

/// Книга в выдаче: обложка, причины, «Читать», «Не сейчас», «Не интересно».
struct ReadNextCard: View {
    let pick: ReadNextPick
    let model: ReadNextModel
    let onRead: () -> Void
    @State private var cover: CGImage?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 12) {
                coverView
                VStack(alignment: .leading, spacing: 4) {
                    Text(pick.book.title).font(.headline).lineLimit(2)
                    if !pick.book.authorLine.isEmpty {
                        Text(pick.book.authorLine).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                    }
                    ForEach(Array(pick.reasons.enumerated()), id: \.offset) { _, reason in
                        Label(reason.text, systemImage: reason.symbol)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if pick.remindsBeforeReading {
                        Text("Перед чтением — напоминание, о чём было")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                }
            }
            actions
        }
        .padding(.vertical, 6)
        .task(id: pick.id) { cover = await model.covers.image(for: pick.book, store: model.store) }
    }

    private var coverView: some View {
        Group {
            if let cover {
                Image(decorative: cover, scale: 1).resizable().scaledToFill()
            } else {
                Rectangle().fill(Color.secondary.opacity(0.15))
                    .overlay { Image(systemName: "book.closed").foregroundStyle(.secondary) }
            }
        }
        .frame(width: 56, height: 84)
        .clipShape(RoundedRectangle(cornerRadius: 4))
        .accessibilityHidden(true)
    }

    private var actions: some View {
        HStack(spacing: 8) {
            Button("Читать", action: onRead)
                .buttonStyle(.borderedProminent)
            Spacer(minLength: 4)
            Button("Не сейчас") { Task { await model.notNow(pick) } }
                .buttonStyle(.bordered)
                .help("Спрятать на месяц")
            Button("Не интересно") { Task { await model.notInterested(pick) } }
                .buttonStyle(.bordered)
                .help("Больше не предлагать")
        }
        .controlSize(.small)
        .lineLimit(1)
    }
}

/// Пустая выдача: почему и что снять.
struct ReadNextEmptyView: View {
    let empty: ReadNext.Empty
    let model: ReadNextModel
    let showHidden: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(empty.message, systemImage: "books.vertical")
                .foregroundStyle(.secondary)
            switch empty {
            case .filteredOut(.formats):
                Button("Любой вид") { model.update { $0.formats = [] } }
            case .filteredOut(.mood(let mood)):
                Button("Без «\(mood.title)»") { model.update { $0.moods.remove(mood) } }
            case .exhausted:
                Button("Показать сначала") { model.more() }
            case .nothingToRead:
                if model.hidden > 0 { Button("Скрытые: \(model.hidden)", action: showHidden) }
            }
        }
        .padding(.vertical, 4)
    }
}

/// «Не сейчас» и «Не интересно» с возвратом.
struct ReadNextHiddenList: View {
    let model: ReadNextModel
    @State private var books: [BookRecord]?

    var body: some View {
        List {
            if let books, books.isEmpty {
                Text("Ничего не спрятано").foregroundStyle(.secondary)
            }
            ForEach(books ?? []) { book in
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(book.title).lineLimit(2)
                        Text(status(book)).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    Button("Вернуть") {
                        Task {
                            await model.restore(book)
                            books = await model.hiddenBooks()
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
        }
        .navigationTitle("Скрытые")
        .inlineNavigationTitle()
        .task { books = await model.hiddenBooks() }
    }

    private func status(_ book: BookRecord) -> String {
        guard let until = book.readNextMark?.until else { return String(localized: "Не интересно") }
        return String(localized: "Не сейчас — до \(ReadNextText.day(until))")
    }
}
