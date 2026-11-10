import MBookDomain
import MBookLibrary
import SwiftUI

/// Редактор умной полки (ADR-082): имя, значок, условия с пикерами, «все» или «любое»,
/// свой порядок и вживую — сколько книг подходит.
public struct SmartCollectionEditor: View {
    @State private var collection: SmartCollection
    /// Сколько книг подходит под правила сейчас; nil — считается.
    @State private var matching: Int?
    let isNew: Bool
    let preview: (@MainActor (SmartCollection) async -> Int)?
    let onSave: (SmartCollection) -> Void
    let onDelete: (() -> Void)?
    @Environment(\.dismiss) private var dismiss

    public init(
        collection: SmartCollection?,
        preview: (@MainActor (SmartCollection) async -> Int)? = nil,
        onSave: @escaping (SmartCollection) -> Void,
        onDelete: (() -> Void)? = nil
    ) {
        _collection = State(initialValue: collection ?? SmartCollection(name: "", rules: [.status(.reading)]))
        isNew = collection == nil
        self.preview = preview
        self.onSave = onSave
        self.onDelete = onDelete
    }

    public var body: some View {
        NavigationStack {
            Form {
                if isNew {
                    Section("Шаблоны") {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack {
                                ForEach(SmartCollection.presets, id: \.name) { preset in
                                    Button {
                                        collection.name = preset.name
                                        collection.icon = preset.icon
                                        collection.rules = preset.rules
                                        collection.matchAll = preset.matchAll
                                        collection.sort = preset.sort
                                    } label: {
                                        Label(preset.name, systemImage: preset.symbol)
                                    }
                                    .buttonStyle(.bordered)
                                    .help(preset.summary)
                                }
                            }
                        }
                    }
                }
                Section {
                    TextField("Название", text: $collection.name)
                    iconPicker
                }
                Section {
                    Picker("Книга подходит, если", selection: $collection.matchAll) {
                        Text("все условия").tag(true)
                        Text("любое условие").tag(false)
                    }
                    ForEach(collection.rules.indices, id: \.self) { index in
                        RuleRow(rule: $collection.rules[index])
                    }
                    .onDelete { collection.rules.remove(atOffsets: $0) }
                    Button {
                        collection.rules.append(SmartCollection.Condition.kind.defaultRule)
                    } label: {
                        Label("Добавить условие", systemImage: "plus")
                    }
                } header: {
                    Text("Условия")
                } footer: {
                    matchingFooter
                }
                Section {
                    Picker("Порядок", selection: $collection.sort) {
                        Text("Как на полке").tag(Shelf.Sort?.none)
                        ForEach(Shelf.Sort.allCases) { sort in Text(sort.title).tag(Shelf.Sort?.some(sort)) }
                    }
                }
                if let onDelete {
                    Section {
                        Button("Удалить полку", role: .destructive) {
                            onDelete()
                            dismiss()
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle(isNew ? String(localized: "Умная полка") : collection.name)
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Отмена") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Сохранить") {
                        onSave(collection)
                        dismiss()
                    }
                    .disabled(collection.name.trimmingCharacters(in: .whitespaces).isEmpty || collection.rules.isEmpty)
                }
            }
            // Предпросмотр: пересчёт после паузы в правке, чтобы не считать на каждую букву.
            .task(id: collection) {
                guard let preview else { return }
                matching = nil
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled else { return }
                let count = await preview(collection)
                guard !Task.isCancelled else { return }
                matching = count
            }
        }
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 520)
        #endif
    }

    @ViewBuilder
    private var matchingFooter: some View {
        VStack(alignment: .leading, spacing: 4) {
            if preview != nil {
                if collection.rules.isEmpty {
                    Text("Добавьте хотя бы одно условие.")
                } else if let matching {
                    Text("Подходит книг: \(matching)").fontWeight(.semibold)
                } else {
                    Text("Считаем…")
                }
            }
            Text("Состав меняется сам: книга попадает на полку, как только подходит под условия.")
        }
    }

    private var iconPicker: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 36), spacing: 8)], spacing: 8) {
            ForEach(SmartCollection.icons, id: \.self) { symbol in
                Button {
                    collection.icon = symbol == SmartCollection.defaultIcon ? nil : symbol
                } label: {
                    Image(systemName: symbol)
                        .frame(width: 32, height: 32)
                        .background(
                            RoundedRectangle(cornerRadius: 8)
                                .fill(collection.symbol == symbol ? Color.accentColor.opacity(0.25) : Color.clear)
                        )
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(verbatim: symbol))
                .accessibilityAddTraits(collection.symbol == symbol ? .isSelected : [])
            }
        }
        .padding(.vertical, 4)
    }
}

/// Одно условие: вид выбирается пикером (сменили — значение по умолчанию), ниже — значение.
struct RuleRow: View {
    @Binding var rule: SmartCollection.Rule

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Picker("Условие", selection: Binding(
                get: { rule.condition },
                set: { if $0 != rule.condition { rule = $0.defaultRule } }
            )) {
                ForEach(SmartCollection.Condition.allCases) { condition in Text(condition.title).tag(condition) }
            }
            value
        }
    }

    @ViewBuilder
    private var value: some View {
        switch rule {
        case .status(let status):
            Picker("Статус", selection: Binding(get: { status }, set: { rule = .status($0) })) {
                ForEach(SmartCollection.Status.allCases, id: \.self) { Text($0.title).tag($0) }
            }
        case .kind(let kind):
            kindPicker(kind)
        case .article:
            kindPicker(.article)
        case .source(let source):
            Picker("Откуда", selection: Binding(get: { source }, set: { rule = .source($0) })) {
                ForEach(BookSource.allCases, id: \.self) { Text($0.title).tag($0) }
            }
        case .progressBelow(let percent):
            Stepper("Меньше \(percent) %", value: Binding(get: { percent }, set: { rule = .progressBelow($0) }), in: 5...100, step: 5)
        case .progressAbove(let percent):
            Stepper("Больше \(percent) %", value: Binding(get: { percent }, set: { rule = .progressAbove($0) }), in: 0...95, step: 5)
        case .notOpenedFor(let days):
            Stepper("Не открывал \(days) дн.", value: Binding(get: { days }, set: { rule = .notOpenedFor(days: $0) }), in: 1...730)
        case .addedWithin(let days):
            Stepper("Добавлена за \(days) дн.", value: Binding(get: { days }, set: { rule = .addedWithin(days: $0) }), in: 1...365)
        case .ratingAtLeast(let rating):
            Stepper("Оценка не ниже \(rating) ★", value: Binding(get: { rating }, set: { rule = .ratingAtLeast($0) }), in: 1...5)
        case .fromLink(let host):
            TextField("По ссылке с сайта (пусто — с любого)", text: Binding(get: { host ?? "" }, set: { rule = .fromLink(host: $0.isEmpty ? nil : $0) }))
        case .author(let name):
            TextField("Автор содержит", text: Binding(get: { name }, set: { rule = .author($0) }))
        case .series(let name):
            TextField("Серия содержит", text: Binding(get: { name }, set: { rule = .series($0) }))
        case .collection(let name):
            TextField("Коллекция содержит", text: Binding(get: { name }, set: { rule = .collection($0) }))
        case .tag(let tag):
            TextField("Тег содержит", text: Binding(get: { tag }, set: { rule = .tag($0) }))
        case .language(let code):
            TextField("Язык (ru, en…)", text: Binding(get: { code }, set: { rule = .language($0) }))
        case .format(let format):
            Picker("Формат", selection: Binding(get: { format }, set: { rule = .format($0) })) {
                ForEach(BookFormat.allCases, id: \.self) { Text($0.rawValue.uppercased()).tag($0) }
            }
        case .fileSizeAbove(let size):
            Stepper("Больше \(size) МБ", value: Binding(get: { size }, set: { rule = .fileSizeAbove(megabytes: $0) }), in: 1...4000)
        case .fileSizeBelow(let size):
            Stepper("Меньше \(size) МБ", value: Binding(get: { size }, set: { rule = .fileSizeBelow(megabytes: $0) }), in: 1...4000)
        case .readingTimeBelow(let hours):
            Stepper("Читать меньше \(hours) ч", value: Binding(get: { hours }, set: { rule = .readingTimeBelow(hours: $0) }), in: 1...100)
            Text("Оценка по вашему темпу и размеру книги.")
                .font(.caption)
                .foregroundStyle(.secondary)
        case .fullText(let query):
            TextField("Слова или «фраза»", text: Binding(get: { query }, set: { rule = .fullText($0) }))
            Text("По индексу поиска по тексту: книги, которые ещё не проиндексированы, не попадут.")
                .font(.caption)
                .foregroundStyle(.secondary)
        case .difficulty(let level):
            Picker("Для меня", selection: Binding(get: { level }, set: { rule = .difficulty($0) })) {
                ForEach(ReadingDifficulty.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            Text("Книги на иностранном языке — по вашему уровню и знакомым словам. Легко — незнакомых до 2 % слов, в самый раз — до 5 %.")
                .font(.caption)
                .foregroundStyle(.secondary)
        case .hasQuotes, .hasUpdate, .offloaded, .hasDeadline, .paper:
            EmptyView()
        }
    }

    private func kindPicker(_ kind: SmartCollection.Kind) -> some View {
        Picker("Что", selection: Binding(get: { kind }, set: { rule = .kind($0) })) {
            ForEach(SmartCollection.Kind.allCases, id: \.self) { Text($0.title).tag($0) }
        }
    }
}
