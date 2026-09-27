import MBookDomain
import MBookLibrary
import SwiftUI

/// Редактор умной коллекции: имя, правила, «все» или «любое».
public struct SmartCollectionEditor: View {
    @State private var collection: SmartCollection
    let isNew: Bool
    let onSave: (SmartCollection) -> Void
    let onDelete: (() -> Void)?
    @Environment(\.dismiss) private var dismiss

    public init(collection: SmartCollection?, onSave: @escaping (SmartCollection) -> Void, onDelete: (() -> Void)? = nil) {
        _collection = State(initialValue: collection ?? SmartCollection(name: "", rules: [.status(.reading)]))
        isNew = collection == nil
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
                                    Button(preset.name) {
                                        collection.name = preset.name
                                        collection.rules = preset.rules
                                        collection.matchAll = preset.matchAll
                                    }
                                    .buttonStyle(.bordered)
                                }
                            }
                        }
                    }
                }
                Section { TextField("Название", text: $collection.name) }
                Section {
                    Picker("Книга подходит, если", selection: $collection.matchAll) {
                        Text("все правила").tag(true)
                        Text("любое правило").tag(false)
                    }
                    ForEach(collection.rules.indices, id: \.self) { index in
                        RuleRow(rule: $collection.rules[index])
                    }
                    .onDelete { collection.rules.remove(atOffsets: $0) }
                    Menu {
                        Button("Статус") { collection.rules.append(.status(.reading)) }
                        Button("Давно не открывал") { collection.rules.append(.notOpenedFor(days: 90)) }
                        Button("Недавно добавлена") { collection.rules.append(.addedWithin(days: 30)) }
                        Button("Оценка") { collection.rules.append(.ratingAtLeast(4)) }
                        Button("По ссылке") { collection.rules.append(.fromLink(host: nil)) }
                        Button("Автор") { collection.rules.append(.author("")) }
                        Button("Серия") { collection.rules.append(.series("")) }
                        Button("Язык") { collection.rules.append(.language("ru")) }
                        Button("Формат") { collection.rules.append(.format(.epub)) }
                        Button("Статья с сайта") { collection.rules.append(.article) }
                    } label: {
                        Label("Добавить правило", systemImage: "plus")
                    }
                } header: {
                    Text("Правила")
                } footer: {
                    Text("Состав меняется сам: книга попадает в коллекцию, как только подходит под правила.")
                }
                if let onDelete {
                    Section {
                        Button("Удалить коллекцию", role: .destructive) {
                            onDelete()
                            dismiss()
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle(isNew ? String(localized: "Умная коллекция") : collection.name)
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
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 440)
        #endif
    }
}

/// Одно правило: вид правила задан, настраивается его значение.
struct RuleRow: View {
    @Binding var rule: SmartCollection.Rule

    var body: some View {
        switch rule {
        case .status(let status):
            Picker("Статус", selection: Binding(get: { status }, set: { rule = .status($0) })) {
                ForEach(SmartCollection.Status.allCases, id: \.self) { Text($0.title).tag($0) }
            }
        case .notOpenedFor(let days):
            Stepper("Не открывал \(days) дн.", value: Binding(get: { days }, set: { rule = .notOpenedFor(days: $0) }), in: 7...730, step: 7)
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
        case .language(let code):
            TextField("Язык (ru, en…)", text: Binding(get: { code }, set: { rule = .language($0) }))
        case .article:
            Text("Статья с сайта")
        case .format(let format):
            Picker("Формат", selection: Binding(get: { format }, set: { rule = .format($0) })) {
                ForEach(BookFormat.allCases, id: \.self) { Text($0.rawValue.uppercased()).tag($0) }
            }
        }
    }
}
