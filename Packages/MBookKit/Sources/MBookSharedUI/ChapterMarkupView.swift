import Foundation
import MBookDomain
import MBookFormats
import MBookLibrary
import Observation
import SwiftUI
import UniformTypeIdentifiers

/// Черновик разметки глав и всё, что из него получается (ADR-085). Подсказки,
/// совпадения выражения и будущие главы считаются вне главного потока — у толстой
/// книги это десятки тысяч строк.
@MainActor
@Observable
public final class ChapterMarkupModel {
    public private(set) var units: ChapterUnits?
    public private(set) var suggestions: [ChapterDetector.Suggestion] = []
    public private(set) var preview: [ChapterMarkupDocument.Preview] = []
    public private(set) var regexMatches: [Int] = []
    public private(set) var regexError: String?
    public private(set) var isLoading = true
    public private(set) var isApplying = false
    public var errorMessage: String?
    public var draft = ChapterMarkup(keepFileChapters: false)
    private var saved: ChapterMarkup?
    private var computing: Task<Void, Never>?

    let store: LibraryStore
    let bookID: UUID

    public init(store: LibraryStore, bookID: UUID) {
        self.store = store
        self.bookID = bookID
    }

    /// Что-то поменялось против сохранённого.
    public var isChanged: Bool {
        let base = saved ?? ChapterMarkup(keepFileChapters: true)
        return Self.rule(draft) != Self.rule(base)
    }

    private static func rule(_ markup: ChapterMarkup) -> [String] {
        [markup.patterns.map(\.rawValue).sorted().joined(separator: ","),
         (markup.regex ?? "").trimmingCharacters(in: .whitespaces),
         markup.keepFileChapters || markup.isOriginal ? "keep" : "",
         markup.added.map { "\($0.unit)" }.joined(separator: ","),
         markup.removed.map { "\($0.unit)" }.joined(separator: ",")]
    }

    public func load() async {
        do {
            let source = try await store.chapterSource(for: bookID)
            saved = source.markup
            // Без разметки — главы файла остаются, пока их не выключат.
            draft = source.markup ?? ChapterMarkup(keepFileChapters: true)
            units = source.units
            let units = source.units
            suggestions = await Task.detached(priority: .userInitiated) { ChapterDetector.suggestions(units) }.value
        } catch {
            errorMessage = error.localizedDescription
        }
        isLoading = false
        recompute(immediately: true)
    }

    /// Пересчёт через 250 мс после правки: выражение набирают по букве.
    public func recompute(immediately: Bool = false) {
        computing?.cancel()
        guard let units else { return }
        let draft = draft
        computing = Task {
            if !immediately { try? await Task.sleep(for: .milliseconds(250)) }
            guard !Task.isCancelled else { return }
            let result = await Task.detached(priority: .userInitiated) { () -> (preview: [ChapterMarkupDocument.Preview], matches: [Int], error: String?) in
                var matches: [Int] = []
                var problem: String?
                if let source = draft.regex?.trimmingCharacters(in: .whitespaces), !source.isEmpty {
                    if let regex = try? ChapterDetector.compile(source) {
                        matches = ChapterDetector.matches(regex, in: units)
                    } else {
                        problem = String(localized: "Выражение не разбирается — проверьте скобки и спецсимволы.")
                    }
                }
                return (ChapterMarkupDocument.preview(units: units, markup: draft), matches, problem)
            }.value
            guard !Task.isCancelled else { return }
            preview = result.preview
            regexMatches = result.matches
            regexError = result.error
        }
    }

    public func isOn(_ pattern: HeadingPattern) -> Bool { draft.patterns.contains(pattern) }

    public func set(_ pattern: HeadingPattern, _ on: Bool) {
        draft.patterns.removeAll { $0 == pattern }
        if on { draft.patterns.append(pattern) }
        recompute(immediately: true)
    }

    public func clearManual() {
        draft.added = []
        draft.removed = []
        recompute(immediately: true)
    }

    public func text(of unit: Int) -> String { units?.units[unit].text ?? "" }

    /// Сохранить черновик: места и заметки переедут в новые главы.
    public func apply() async -> Bool {
        await save(draft.edited())
    }

    /// Вернуть главы как в файле.
    public func reset() async -> Bool {
        await save(ChapterMarkup(keepFileChapters: true).edited())
    }

    private func save(_ markup: ChapterMarkup) async -> Bool {
        isApplying = true
        defer { isApplying = false }
        do {
            try await store.applyChapterMarkup(markup, bookID: bookID)
            saved = markup
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }
}

/// «Разметить главы»: подсказки с числом и примерами строк, своё выражение с
/// совпадениями вживую, ручные отметки и будущее оглавление (ADR-085).
public struct ChapterMarkupView: View {
    @State private var model: ChapterMarkupModel
    @State private var confirmsReset = false
    @Environment(\.dismiss) private var dismiss
    private let title: String
    /// Перед сохранением: открытая читалка записывает своё место.
    private let beforeApply: (() async -> Void)?

    public init(store: LibraryStore, bookID: UUID, title: String, beforeApply: (() async -> Void)? = nil) {
        _model = State(wrappedValue: ChapterMarkupModel(store: store, bookID: bookID))
        self.title = title
        self.beforeApply = beforeApply
    }

    public var body: some View {
        NavigationStack {
            Group {
                if model.isLoading {
                    ProgressView("Ищу заголовки…").frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let units = model.units {
                    form(units)
                } else {
                    ContentUnavailableView("Книга не открылась", systemImage: "exclamationmark.triangle",
                                           description: Text(model.errorMessage ?? ""))
                }
            }
            .navigationTitle("Разметить главы")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Отмена") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Применить") {
                        Task {
                            await beforeApply?()
                            if await model.apply() { dismiss() }
                        }
                    }
                    .disabled(model.isLoading || model.isApplying || !model.isChanged)
                }
            }
            .alert("Не получилось", isPresented: Binding(get: { model.errorMessage != nil && model.units != nil },
                                                          set: { if !$0 { model.errorMessage = nil } })) {
                Button("Ладно", role: .cancel) { model.errorMessage = nil }
            } message: {
                Text(model.errorMessage ?? "")
            }
            .confirmationDialog("Вернуть главы как в файле?", isPresented: $confirmsReset, titleVisibility: .visible) {
                Button("Вернуть", role: .destructive) {
                    Task {
                        await beforeApply?()
                        if await model.reset() { dismiss() }
                    }
                }
            } message: {
                Text("Подсказки, выражение и ручные отметки сбросятся. Закладки и цитаты останутся на своих местах.")
            }
        }
        .task { await model.load() }
        .interactiveDismissDisabled(model.isApplying)
        #if os(macOS)
        .frame(minWidth: 520, minHeight: 560)
        #endif
    }

    private func form(_ units: ChapterUnits) -> some View {
        Form {
            Section {
                if model.suggestions.isEmpty {
                    Text("Строк, похожих на заголовки, не нашлось. Попробуйте своё выражение или отметьте строки в читалке.")
                        .foregroundStyle(.secondary)
                }
                ForEach(model.suggestions) { suggestion in
                    DisclosureGroup {
                        ForEach(suggestion.units.prefix(8), id: \.self) { unit in
                            Text(sample(unit, units: units)).lineLimit(1).font(.callout).foregroundStyle(.secondary)
                        }
                        if suggestion.count > 8 {
                            Text("и ещё \(suggestion.count - 8)").font(.caption).foregroundStyle(.tertiary)
                        }
                    } label: {
                        Toggle(isOn: Binding(get: { model.isOn(suggestion.pattern) }, set: { model.set(suggestion.pattern, $0) })) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(suggestion.pattern.title)
                                Text("Строк: \(suggestion.count)").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            } header: {
                Text("Подсказки")
            } footer: {
                Text("Что нашлось в тексте. Включите то, что в этой книге действительно заголовки, — ниже видно, какие получатся главы.")
            }

            Section {
                TextField("Например: ^Глава \\d+", text: Binding(
                    get: { model.draft.regex ?? "" },
                    set: { model.draft.regex = $0.isEmpty ? nil : $0; model.recompute() }
                ))
                .font(.body.monospaced())
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
                if let error = model.regexError {
                    Text(error).font(.caption).foregroundStyle(.red)
                } else if !(model.draft.regex ?? "").isEmpty {
                    Text("Совпадений: \(model.regexMatches.count)").font(.caption).foregroundStyle(.secondary)
                    ForEach(model.regexMatches.prefix(8), id: \.self) { unit in
                        Text(sample(unit, units: units)).lineLimit(1).font(.callout).foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text("Своё выражение")
            } footer: {
                Text("Регулярное выражение, регистр букв не важен. Проверяется каждая короткая строка книги, до 90 знаков.")
            }

            Section {
                if !units.fileChapterStarts.isEmpty {
                    Toggle(isOn: Binding(get: { model.draft.keepFileChapters },
                                         set: { model.draft.keepFileChapters = $0; model.recompute(immediately: true) })) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Оставить главы файла")
                            Text("Глав в оглавлении файла: \(units.fileChapterStarts.count)").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                if model.draft.added.isEmpty && model.draft.removed.isEmpty {
                    Text("Строку можно сделать началом главы прямо в читалке: выделите её и выберите «Начать здесь главу».")
                        .font(.callout).foregroundStyle(.secondary)
                } else {
                    LabeledContent("Отмечено вручную", value: "\(model.draft.added.count)")
                    LabeledContent("Снято вручную", value: "\(model.draft.removed.count)")
                    Button("Сбросить ручные отметки", role: .destructive) { model.clearManual() }
                }
            } header: {
                Text("Вручную")
            }

            Section {
                ForEach(model.preview.prefix(300)) { chapter in
                    HStack {
                        Text(chapter.title ?? String(localized: "Продолжение"))
                            .foregroundStyle(chapter.title == nil ? .secondary : .primary)
                            .lineLimit(1)
                            .padding(.leading, CGFloat(chapter.level) * 12)
                        Spacer()
                        Text(Self.size(chapter.length)).font(.caption).foregroundStyle(.secondary).monospacedDigit()
                    }
                }
                if model.preview.count > 300 {
                    Text("и ещё \(model.preview.count - 300)").font(.caption).foregroundStyle(.secondary)
                }
            } header: {
                Text("Получится глав: \(model.preview.count)")
            } footer: {
                Text("Файл книги не меняется: разметка хранится рядом с ним и переезжает на другие устройства. Место чтения, закладки и цитаты переедут в новые главы.")
            }

            Section {
                Button("Вернуть главы как в файле", role: .destructive) { confirmsReset = true }
                    .disabled(model.isApplying)
            }
        }
        .formStyle(.grouped)
    }

    private func sample(_ unit: Int, units: ChapterUnits) -> String {
        let text = units.units[unit].text
        return text.isEmpty ? "* * *" : text
    }

    static func size(_ length: Int) -> String {
        length >= 1000 ? String(localized: "\(length / 1000) тыс. зн.") : String(localized: "\(length) зн.")
    }
}

/// «Склеить файлы в одну книгу» (ADR-085): файлы по порядку имён, порядок можно
/// поменять перетаскиванием; каждый файл — глава.
public struct MergeFilesView: View {
    @State private var urls: [URL] = []
    @State private var title = ""
    @State private var author = ""
    @State private var picks = false
    @State private var isWorking = false
    @State private var errorMessage: String?
    @Environment(\.dismiss) private var dismiss
    private let store: LibraryStore
    private let onImported: (BookRecord) -> Void

    public init(store: LibraryStore, onImported: @escaping (BookRecord) -> Void) {
        self.store = store
        self.onImported = onImported
    }

    static var types: [UTType] {
        var types: [UTType] = [.plainText, .rtf, .html]
        for ext in ["md", "markdown", "docx", "odt", "doc", "txt"] {
            if let type = UTType(filenameExtension: ext), !types.contains(type) { types.append(type) }
        }
        return types
    }

    public var body: some View {
        NavigationStack {
            Form {
                Section {
                    if urls.isEmpty {
                        Text("Выберите несколько файлов TXT, Markdown или DOCX — например, главы романа, которые лежат отдельно.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(urls, id: \.self) { url in
                        HStack {
                            Image(systemName: "doc.text").foregroundStyle(.secondary)
                            Text(url.lastPathComponent).lineLimit(1)
                        }
                    }
                    .onMove { urls.move(fromOffsets: $0, toOffset: $1) }
                    .onDelete { urls.remove(atOffsets: $0) }
                    Button(urls.isEmpty ? String(localized: "Выбрать файлы…") : String(localized: "Добавить ещё…")) { picks = true }
                    if urls.count > 1 {
                        Button("По порядку имён") { withAnimation { urls = BookConcatenation.naturalOrder(urls) } }
                    }
                } header: {
                    Text("Файлы — главы по порядку")
                } footer: {
                    if urls.count > 1 { Text("Порядок можно поменять перетаскиванием.") }
                }
                Section("Книга") {
                    TextField("Название", text: $title)
                    TextField("Автор", text: $author)
                }
            }
            .formStyle(.grouped)
            #if os(iOS)
            .environment(\.editMode, .constant(.active))
            #endif
            .navigationTitle("Склеить файлы")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Отмена") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    if isWorking {
                        ProgressView()
                    } else {
                        Button("Склеить") { Task { await merge() } }.disabled(urls.count < 2)
                    }
                }
            }
            .fileImporter(isPresented: $picks, allowedContentTypes: Self.types, allowsMultipleSelection: true) { result in
                guard case let .success(picked) = result else { return }
                let fresh = picked.filter { !urls.contains($0) }
                urls = urls.isEmpty ? BookConcatenation.naturalOrder(fresh) : urls + BookConcatenation.naturalOrder(fresh)
                if title.isEmpty { title = BookConcatenation.suggestedTitle(urls) }
            }
            .alert("Не получилось", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
                Button("Ладно", role: .cancel) { errorMessage = nil }
            } message: {
                Text(errorMessage ?? "")
            }
            .onAppear { if urls.isEmpty { picks = true } }
        }
        .interactiveDismissDisabled(isWorking)
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 440)
        #endif
    }

    private func merge() async {
        isWorking = true
        defer { isWorking = false }
        do {
            let name = author.trimmingCharacters(in: .whitespaces)
            switch try await store.importMerged(urls, title: title, author: name.isEmpty ? nil : name) {
            case let .imported(record), let .duplicate(record):
                dismiss()
                onImported(record)
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
