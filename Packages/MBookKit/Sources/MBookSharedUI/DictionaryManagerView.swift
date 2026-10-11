import MBookDictionary
import SwiftUI
import UniformTypeIdentifiers

/// Строка в настройках: сколько словарей включено, по нажатию — список.
public struct DictionarySettingsSection: View {
    @State private var center = DictionaryCenter.shared

    public init() {}

    public var body: some View {
        Section {
            NavigationLink {
                DictionaryManagerView()
            } label: {
                LabeledContent("Словари") {
                    if center.dictionaries.isEmpty {
                        Text("Системный")
                    } else {
                        Text("\(center.dictionaries.filter(\.isEnabled).count) из \(center.dictionaries.count)")
                    }
                }
            }
        } footer: {
            Text("StarDict и Lingvo DSL без сети — для «Словаря» в меню выделения.")
        }
    }
}

/// Офлайн-словари: добавить, включить, порядок, языки, удалить (ADR-086).
public struct DictionaryManagerView: View {
    @State private var center = DictionaryCenter.shared
    @State private var importing = false
    @State private var deleting: InstalledDictionary?
    @State private var report: String?

    public init() {}

    public var body: some View {
        List {
            if !center.dictionaries.isEmpty {
                Section {
                    ForEach(center.dictionaries) { dictionary in
                        NavigationLink {
                            DictionaryDetailView(dictionaryID: dictionary.id)
                        } label: {
                            row(dictionary)
                        }
                        .contextMenu {
                            Button(dictionary.isEnabled ? "Выключить" : "Включить") {
                                Task { await center.setEnabled(dictionary, !dictionary.isEnabled) }
                            }
                            Button("Удалить", role: .destructive) { deleting = dictionary }
                        }
                    }
                    .onMove { source, destination in
                        Task { await center.move(fromOffsets: source, toOffset: destination) }
                    }
                    .onDelete { offsets in
                        if let index = offsets.first { deleting = center.dictionaries[index] }
                    }
                } header: {
                    Text("Установлены")
                } footer: {
                    #if os(iOS)
                    Text("Статьи показываются в этом порядке. Чтобы переставить, нажмите «Изменить» и перетащите.")
                    #else
                    Text("Статьи показываются в этом порядке — перетащите строку, чтобы переставить.")
                    #endif
                }
                Section {
                    Toggle("Подбирать по языку книги", isOn: Binding(
                        get: { center.matchesBookLanguage },
                        set: { value in Task { await center.setMatchesBookLanguage(value) } }
                    ))
                } footer: {
                    Text("В книге на английском — сначала словари с английского; остальные — если в них слова не нашлось. Словари с неизвестным языком участвуют всегда.")
                }
            }
            Section {
                Button {
                    importing = true
                } label: {
                    Label("Добавить словарь…", systemImage: "plus")
                }
                .disabled(center.isImporting)
                if center.isImporting {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text("Строю индекс…").foregroundStyle(.secondary)
                    }
                }
            } footer: {
                Text("StarDict — файлы .ifo, .idx и .dict (или .dict.dz) вместе, можно архивом ZIP или tar.gz. Lingvo — .dsl или .dsl.dz. Ещё словарь можно прислать через «Поделиться → MBook» или передачей по Wi-Fi. Без словарей работает системный словарь.")
            }
        }
        .navigationTitle("Словари")
        .inlineNavigationTitle()
        #if os(iOS)
        .toolbar {
            if center.dictionaries.count > 1 { EditButton() }
        }
        #endif
        .fileImporter(isPresented: $importing, allowedContentTypes: Self.importTypes, allowsMultipleSelection: true) { result in
            guard case .success(let urls) = result else { return }
            Task { report = await center.importFiles(urls, announce: false).message }
        }
        .alert(String(localized: "Словари"), isPresented: Binding(get: { report?.isEmpty == false }, set: { if !$0 { report = nil } })) {
            Button("OK") { report = nil }
        } message: {
            Text(report ?? "")
        }
        .confirmationDialog(
            deleting.map { String(localized: "Удалить словарь «\($0.name)»?") } ?? "",
            isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
            titleVisibility: .visible
        ) {
            Button("Удалить", role: .destructive) {
                if let deleting { Task { await center.delete(deleting) } }
                deleting = nil
            }
        } message: {
            Text("Освободится \(ByteCountFormatter.string(fromByteCount: deleting?.bytes ?? 0, countStyle: .file)). Вернуть можно, добавив файлы снова.")
        }
    }

    private func row(_ dictionary: InstalledDictionary) -> some View {
        HStack(spacing: 12) {
            Toggle("", isOn: Binding(
                get: { dictionary.isEnabled },
                set: { value in Task { await center.setEnabled(dictionary, value) } }
            ))
            .labelsHidden()
            #if os(iOS)
            .toggleStyle(CheckToggleStyle())
            .buttonStyle(.borderless)
            #endif
            VStack(alignment: .leading, spacing: 2) {
                Text(dictionary.name)
                    .foregroundStyle(dictionary.isEnabled ? .primary : .secondary)
                Text(Self.caption(dictionary))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    static func caption(_ dictionary: InstalledDictionary) -> String {
        var parts = [dictionary.format.title]
        if let pair = dictionary.languagePair { parts.append(pair) }
        parts.append(String(localized: "слов: \(dictionary.entryCount.formatted())"))
        parts.append(ByteCountFormatter.string(fromByteCount: dictionary.bytes, countStyle: .file))
        return parts.joined(separator: " · ")
    }

    static var importTypes: [UTType] {
        var types: [UTType] = [.zip, .gzip, .data]
        for ext in ["ifo", "idx", "dict", "dz", "syn", "dsl", "tgz", "tar", "bz2", "7z"] {
            if let type = UTType(filenameExtension: ext), !types.contains(type) { types.append(type) }
        }
        return types
    }
}

#if os(iOS)
/// Кружок с галочкой вместо переключателя: в строке с названием переключатель
/// занимает полстроки.
private struct CheckToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Button {
            configuration.isOn.toggle()
        } label: {
            Image(systemName: configuration.isOn ? "checkmark.circle.fill" : "circle")
                .font(.title3)
                .foregroundStyle(configuration.isOn ? Color.accentColor : .secondary)
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(configuration.isOn ? String(localized: "Включён") : String(localized: "Выключен"))
    }
}
#endif

/// Словарь подробно: название, языки, удаление.
struct DictionaryDetailView: View {
    let dictionaryID: UUID
    @State private var center = DictionaryCenter.shared
    @State private var name = ""
    @State private var confirmsDelete = false
    @Environment(\.dismiss) private var dismiss

    static let languages = ["en", "ru", "de", "fr", "es", "it", "pt", "uk", "be", "pl", "cs", "nl", "sv", "fi", "la", "el", "tr", "he", "ar", "zh", "ja", "ko"]

    var body: some View {
        Form {
            if let dictionary = center.dictionaries.first(where: { $0.id == dictionaryID }) {
                Section {
                    TextField("Название", text: $name)
                        .onSubmit { Task { await center.rename(dictionary, to: name) } }
                    Toggle("Включён", isOn: Binding(
                        get: { dictionary.isEnabled },
                        set: { value in Task { await center.setEnabled(dictionary, value) } }
                    ))
                }
                Section {
                    languagePicker("Язык слов", selection: dictionary.sourceLanguage) { value in
                        Task { await center.setLanguages(dictionary, source: value, target: dictionary.targetLanguage) }
                    }
                    languagePicker("Язык статей", selection: dictionary.targetLanguage) { value in
                        Task { await center.setLanguages(dictionary, source: dictionary.sourceLanguage, target: value) }
                    }
                } footer: {
                    Text("Язык слов сверяется с языком книги. Определён по заголовку словаря или по самим словам — если ошибся, поправьте.")
                }
                Section {
                    LabeledContent("Формат", value: dictionary.format.title)
                    LabeledContent("Слов в индексе", value: dictionary.entryCount.formatted())
                    LabeledContent("Место", value: ByteCountFormatter.string(fromByteCount: dictionary.bytes, countStyle: .file))
                    LabeledContent("Файл", value: dictionary.originalName)
                    LabeledContent("Добавлен", value: dictionary.addedAt.formatted(date: .abbreviated, time: .omitted))
                }
                Section {
                    Button("Удалить словарь", role: .destructive) { confirmsDelete = true }
                }
                .confirmationDialog(String(localized: "Удалить словарь «\(dictionary.name)»?"), isPresented: $confirmsDelete, titleVisibility: .visible) {
                    Button("Удалить", role: .destructive) {
                        Task {
                            await center.delete(dictionary)
                            dismiss()
                        }
                    }
                }
            } else {
                ContentUnavailableView(String(localized: "Словарь удалён"), systemImage: "trash")
            }
        }
        .formStyle(.grouped)
        .navigationTitle(name)
        .inlineNavigationTitle()
        .onAppear { name = center.dictionaries.first { $0.id == dictionaryID }?.name ?? "" }
        .onDisappear {
            if let dictionary = center.dictionaries.first(where: { $0.id == dictionaryID }), dictionary.name != name {
                Task { await center.rename(dictionary, to: name) }
            }
        }
    }

    private func languagePicker(_ title: LocalizedStringKey, selection: String?, onChange: @escaping (String?) -> Void) -> some View {
        var codes = Self.languages
        if let selection, !codes.contains(selection) { codes.append(selection) }
        return Picker(title, selection: Binding(get: { selection ?? "" }, set: { onChange($0.isEmpty ? nil : $0) })) {
            Text("Не знаю").tag("")
            ForEach(codes, id: \.self) { code in
                Text(Locale.current.localizedString(forLanguageCode: code)?.capitalized ?? code).tag(code)
            }
        }
    }
}

/// Итог импорта словарей — алертом там, где файл добавили.
struct DictionaryImportAlert: ViewModifier {
    @State private var center = DictionaryCenter.shared

    func body(content: Content) -> some View {
        content.alert(
            String(localized: "Словари"),
            isPresented: Binding(get: { center.lastReport != nil }, set: { if !$0 { center.lastReport = nil } })
        ) {
            Button("OK") { center.lastReport = nil }
        } message: {
            Text(center.lastReport ?? "")
        }
    }
}

extension View {
    /// Показать итог импорта словарей (добавлены, уже есть, ждут частей, ошибки).
    public func dictionaryImportAlert() -> some View { modifier(DictionaryImportAlert()) }
}
