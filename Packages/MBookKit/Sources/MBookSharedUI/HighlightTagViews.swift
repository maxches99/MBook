import MBookExport
import MBookLibrary
import SwiftUI

// Теги цитат (ADR-072): редактор в панели цитаты, фильтр в списке заметок книги,
// все теги полки с переходом к цитатам и выбор тегов для «Подборки дня». Общие для
// iPhone, iPad и Mac.

/// Раскладка «строками»: элементы друг за другом, не влезло — на следующую строку.
public struct TagFlowLayout: Layout {
    var spacing: CGFloat = 6

    public init(spacing: CGFloat = 6) {
        self.spacing = spacing
    }

    public func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(width: proposal.width ?? .infinity, subviews: subviews)
        let width = rows.map(\.width).max() ?? 0
        let height = rows.map(\.height).reduce(0, +) + spacing * CGFloat(max(rows.count - 1, 0))
        return CGSize(width: proposal.width.map { min($0, width) } ?? width, height: height)
    }

    public func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in arrange(width: bounds.width, subviews: subviews) {
            var x = bounds.minX
            for index in row.indices {
                let size = subviews[index].sizeThatFits(.unspecified)
                subviews[index].place(at: CGPoint(x: x, y: y + (row.height - size.height) / 2), proposal: ProposedViewSize(size))
                x += size.width + spacing
            }
            y += row.height + spacing
        }
    }

    private struct Row { var indices: [Int] = []; var width: CGFloat = 0; var height: CGFloat = 0 }

    private func arrange(width: CGFloat, subviews: Subviews) -> [Row] {
        var rows: [Row] = [Row()]
        for index in subviews.indices {
            let size = subviews[index].sizeThatFits(.unspecified)
            let needed = rows[rows.count - 1].indices.isEmpty ? size.width : rows[rows.count - 1].width + spacing + size.width
            if needed > width, !rows[rows.count - 1].indices.isEmpty {
                rows.append(Row())
            }
            var row = rows[rows.count - 1]
            row.width = row.indices.isEmpty ? size.width : row.width + spacing + size.width
            row.height = max(row.height, size.height)
            row.indices.append(index)
            rows[rows.count - 1] = row
        }
        return rows.filter { !$0.indices.isEmpty }
    }
}

/// Тег плашкой: «#философия». С крестиком — если тег можно снять.
public struct TagChip: View {
    let name: String
    var count: Int?
    var isSelected = false
    var onRemove: (() -> Void)?

    public init(_ name: String, count: Int? = nil, isSelected: Bool = false, onRemove: (() -> Void)? = nil) {
        self.name = name
        self.count = count
        self.isSelected = isSelected
        self.onRemove = onRemove
    }

    public var body: some View {
        HStack(spacing: 4) {
            Text("#" + name).lineLimit(1)
            if let count { Text("\(count)").foregroundStyle(.secondary) }
            if let onRemove {
                Button(action: onRemove) { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel(Text("Снять тег \(name)"))
            }
        }
        .font(.caption)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(Capsule().fill(isSelected ? Color.accentColor.opacity(0.25) : Color.secondary.opacity(0.14)))
        .foregroundStyle(isSelected ? Color.accentColor : Color.primary)
    }
}

/// Теги цитаты строкой плашек — под цитатой в списках.
public struct TagLine: View {
    let tags: [String]
    var highlighted: Set<String> = []

    public init(_ tags: [String], highlighted: [String] = []) {
        self.tags = tags
        self.highlighted = Set(highlighted.map(HighlightTags.key))
    }

    public var body: some View {
        if !tags.isEmpty {
            TagFlowLayout(spacing: 4) {
                ForEach(tags, id: \.self) { tag in
                    TagChip(tag, isSelected: highlighted.contains(HighlightTags.key(tag)))
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text("Теги: \(tags.joined(separator: ", "))"))
        }
    }
}

/// Теги одной цитаты: снять, добавить своё (через запятую или «#»), выбрать из уже
/// использованных на полке. Сохраняется кнопкой «Готово».
public struct HighlightTagEditor: View {
    let quote: String
    let store: LibraryStore
    let onSave: ([String]) -> Void
    let onClose: (() -> Void)?
    @State private var tags: [String]
    @State private var input = ""
    @State private var known: [HighlightTags.Count] = []
    @FocusState private var focused: Bool
    @Environment(\.dismiss) private var dismiss

    public init(quote: String, tags: [String], store: LibraryStore, onSave: @escaping ([String]) -> Void, onClose: (() -> Void)? = nil) {
        self.quote = quote
        self.store = store
        self.onSave = onSave
        self.onClose = onClose
        _tags = State(initialValue: tags)
    }

    public var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(quote).font(.system(.callout, design: .serif)).foregroundStyle(.secondary).lineLimit(4)
                }
                Section {
                    if tags.isEmpty {
                        Text("Тегов пока нет").foregroundStyle(.secondary)
                    } else {
                        TagFlowLayout {
                            ForEach(tags, id: \.self) { tag in
                                TagChip(tag) { withAnimation { tags.removeAll { $0 == tag } } }
                            }
                        }
                        .padding(.vertical, 2)
                    }
                    TextField("Новый тег", text: $input)
                        .focused($focused)
                        .autocorrectionDisabled()
                        .onSubmit(commit)
                        .onChange(of: input) { _, value in
                            if value.contains(",") || value.contains(";") { commit() }
                        }
                } header: {
                    Text("Теги")
                } footer: {
                    Text("Несколько тегов — через запятую. «#» в начале ставить не обязательно, регистр не важен.")
                }
                let suggestions = HighlightTags.suggestions(for: input, known: known, excluding: tags)
                if !suggestions.isEmpty {
                    Section(input.trimmingCharacters(in: .whitespaces).isEmpty ? "Уже были" : "Подходящие") {
                        TagFlowLayout {
                            ForEach(suggestions, id: \.self) { tag in
                                Button {
                                    withAnimation { add([tag]) }
                                    input = ""
                                } label: {
                                    TagChip(tag)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Теги цитаты")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Отмена") { close() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Готово") {
                        commit()
                        onSave(tags)
                        close()
                    }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 440)
        #endif
        .task {
            known = await store.highlightTagCounts()
            if tags.isEmpty { focused = true }
        }
    }

    private func commit() {
        add(HighlightTags.parse(input))
        input = ""
    }

    private func add(_ new: [String]) {
        guard !new.isEmpty else { return }
        tags = HighlightTags.normalized(tags + new)
    }

    private func close() {
        if let onClose { onClose() } else { dismiss() }
    }
}

/// Отбор по тегу в списке цитат книги: «Все» и теги этой книги с числом цитат.
public struct TagFilterBar: View {
    let counts: [HighlightTags.Count]
    @Binding var selection: String?

    public init(counts: [HighlightTags.Count], selection: Binding<String?>) {
        self.counts = counts
        _selection = selection
    }

    public var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                Button { selection = nil } label: {
                    Text("Все")
                        .font(.caption)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(Capsule().fill(selection == nil ? Color.accentColor.opacity(0.25) : Color.secondary.opacity(0.14)))
                        .foregroundStyle(selection == nil ? Color.accentColor : Color.primary)
                }
                .buttonStyle(.plain)
                ForEach(counts) { count in
                    Button { selection = selection == count.key ? nil : count.key } label: {
                        TagChip(count.name, count: count.count, isSelected: selection == count.key)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.vertical, 2)
        }
        .accessibilityLabel("Отбор по тегу")
    }
}

/// Все теги цитат на полке с числом цитат; тег — к его цитатам.
public struct QuoteTagsView: View {
    let store: LibraryStore
    let onOpen: ((QuoteDigestService.Item) -> Void)?
    @State private var counts: [HighlightTags.Count] = []
    @State private var loaded = false

    public init(store: LibraryStore, onOpen: ((QuoteDigestService.Item) -> Void)? = nil) {
        self.store = store
        self.onOpen = onOpen
    }

    public var body: some View {
        List {
            if loaded, counts.isEmpty {
                ContentUnavailableView(
                    String(localized: "Тегов нет"),
                    systemImage: "tag",
                    description: Text("Нажмите на цитату в книге и выберите «Теги», чтобы собирать цитаты по темам.")
                )
                .listRowBackground(Color.clear)
            }
            ForEach(counts) { count in
                NavigationLink {
                    TaggedQuotesView(store: store, tag: count.name, onOpen: onOpen)
                } label: {
                    LabeledContent {
                        Text("\(count.count)").monospacedDigit()
                    } label: {
                        Label("#" + count.name, systemImage: "tag")
                    }
                }
            }
        }
        .navigationTitle("Теги цитат")
        .inlineNavigationTitle()
        .task {
            counts = await store.highlightTagCounts()
            loaded = true
        }
    }
}

/// Цитаты с одним тегом со всей полки: по книгам, открыть в книге, унести в Anki.
public struct TaggedQuotesView: View {
    let store: LibraryStore
    let tag: String
    let onOpen: ((QuoteDigestService.Item) -> Void)?
    @State private var items: [QuoteDigestService.Item] = []
    @State private var ankiFile: URL?

    public init(store: LibraryStore, tag: String, onOpen: ((QuoteDigestService.Item) -> Void)? = nil) {
        self.store = store
        self.tag = tag
        self.onOpen = onOpen
    }

    public var body: some View {
        List {
            ForEach(books, id: \.id) { book in
                Section(book.title) {
                    ForEach(items.filter { $0.book.id == book.id }) { item in row(item) }
                }
            }
        }
        .navigationTitle("#" + tag)
        .inlineNavigationTitle()
        .toolbar {
            if let ankiFile {
                ToolbarItem(placement: .primaryAction) {
                    ShareLink(item: ankiFile) { Label("В Anki", systemImage: "rectangle.stack") }
                        .help("Цитаты с тегом — файлом для импорта в Anki")
                }
            }
        }
        .task { await load() }
    }

    /// Книги в порядке, в котором пришли цитаты.
    private var books: [BookRecord] {
        var seen: Set<UUID> = []
        return items.map(\.book).filter { seen.insert($0.id).inserted }
    }

    private func load() async {
        items = await store.highlights(taggedWith: tag).map { QuoteDigestService.Item(highlight: $0.highlight, book: $0.book) }
        let quotes = items.map { AnkiExporter.Quote(highlight: $0.highlight, bookTitle: $0.book.title, author: $0.book.authorLine) }
        ankiFile = quotes.isEmpty ? nil : try? AnkiExporter.quotesFile(quotes, name: tag)
    }

    private func row(_ item: QuoteDigestService.Item) -> some View {
        Button {
            onOpen?(item)
        } label: {
            HStack(alignment: .top, spacing: 10) {
                RoundedRectangle(cornerRadius: 1.5).fill(item.highlight.color.digestColor).frame(width: 3)
                VStack(alignment: .leading, spacing: 6) {
                    Text(item.highlight.text).font(.system(.body, design: .serif)).lineLimit(8)
                    if let note = item.highlight.note {
                        Text(note).font(.callout).foregroundStyle(.secondary)
                    }
                    TagLine(item.highlight.tags, highlighted: [tag])
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(onOpen == nil)
        .accessibilityHint(onOpen == nil ? "" : String(localized: "Открыть место цитаты"))
    }
}

/// Теги, из которых собирается «Подборка дня»: ничего не выбрано — из всех цитат.
struct DigestTagsPicker: View {
    let store: LibraryStore
    var onChange: (() -> Void)?
    @State private var known: [HighlightTags.Count] = []
    @State private var selected: [String] = QuoteDigestService.tags

    var body: some View {
        Group {
            if !known.isEmpty || !selected.isEmpty {
                Menu {
                    Button("Все цитаты") { update([]) }
                    Divider()
                    ForEach(known) { count in
                        Toggle("#\(count.name) · \(count.count)", isOn: Binding(
                            get: { selectedKeys.contains(count.key) },
                            set: { on in update(on ? selected + [count.name] : selected.filter { HighlightTags.key($0) != count.key }) }
                        ))
                    }
                } label: {
                    LabeledContent("Из цитат с тегами") {
                        Text(selected.isEmpty ? String(localized: "Все") : selected.map { "#" + $0 }.joined(separator: " "))
                            .lineLimit(1)
                    }
                }
            }
        }
        .task { known = await store.highlightTagCounts() }
    }

    private var selectedKeys: Set<String> { Set(selected.map(HighlightTags.key)) }

    private func update(_ tags: [String]) {
        selected = HighlightTags.normalized(tags)
        QuoteDigestService.tags = selected
        let store = store
        Task {
            await QuoteDigestService.refresh(store)
            await WidgetPublisher.publish(store)
        }
        onChange?()
    }
}
