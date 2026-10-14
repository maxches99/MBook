import MBookDomain
import MBookFormats
import MBookLibrary
import MBookOCR
import SwiftUI

/// «Исправить текст» и PDF «вашей вёрсткой» (ADR-109): тумблеры, предпросмотр «было /
/// стало» с числом правок по видам, «Применить» и «Как в файле».
@MainActor
@Observable
final class TextCorrectorModel {
    let store: LibraryStore
    let bookID: UUID
    var record: BookRecord?
    var draft = TextLayerSettings()
    /// Что действует сейчас (в чём сохранены места).
    private(set) var active: TextLayerSettings?
    private(set) var tally: CleanupTally?
    private(set) var isLoading = true
    private(set) var isPreviewing = false
    private(set) var isApplying = false
    /// Ход сборки вёрстки PDF: 0…1, nil — не собирается.
    private(set) var reflowProgress: Double?
    /// Сколько страниц скана распознано сейчас — больше, чем в вёрстке, — её можно пересобрать.
    private(set) var recognized = 0
    private(set) var prereformDetected = false
    var errorMessage: String?
    private var previewTask: Task<Void, Never>?

    init(store: LibraryStore, bookID: UUID) {
        self.store = store
        self.bookID = bookID
        OCRReflow.register()
    }

    var isPDF: Bool { record?.format == .pdf }

    var isChanged: Bool { draft.fingerprint != record?.textLayer }

    var reflowIsStale: Bool { isPDF && draft.reflow && recognized > draft.reflowStamp }

    func load() async {
        guard let record = await store.book(id: bookID) else {
            errorMessage = String(localized: "Книги больше нет в библиотеке.")
            isLoading = false
            return
        }
        self.record = record
        recognized = OCRPageStore.shared.doneCount(hash: record.contentHash)
        let saved = await store.textLayerSettings(for: bookID)
        if let saved, saved.fingerprint == record.textLayer {
            active = saved
            draft = saved
        } else if record.textLayer == nil {
            prereformDetected = await store.detectsPrereform(bookID: bookID)
            var suggestion = TextLayerSettings()
            if let saved { suggestion.cleanup = saved.cleanup } else if prereformDetected { suggestion.cleanup.prereform = true }
            suggestion.reflowStamp = recognized
            draft = suggestion
        }
        isLoading = false
        refreshPreview()
    }

    func set(_ keyPath: WritableKeyPath<TextCleanupOptions, Bool>, _ value: Bool) {
        draft.cleanup[keyPath: keyPath] = value
        refreshPreview()
    }

    func setReflow(_ value: Bool) {
        draft.reflow = value
        if value, draft.reflowStamp == 0 { draft.reflowStamp = recognized }
        refreshPreview()
    }

    func rebuildReflow() {
        draft.reflowStamp = recognized
        refreshPreview()
    }

    /// Предпросмотр — через полсекунды после последней правки, прежний отменяется.
    func refreshPreview() {
        previewTask?.cancel()
        let settings = draft
        guard !settings.cleanup.isEmpty || settings.reflow else {
            tally = nil
            isPreviewing = false
            return
        }
        isPreviewing = true
        previewTask = Task { [weak self, store, bookID] in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            do {
                if settings.reflow {
                    try await self?.prepareReflow(settings)
                }
                let tally = settings.cleanup.isEmpty ? CleanupTally(collectsExamples: true)
                    : try await store.cleanupPreview(bookID: bookID, settings: settings)
                guard !Task.isCancelled else { return }
                self?.tally = tally
            } catch {
                guard !Task.isCancelled else { return }
                self?.errorMessage = error.localizedDescription
            }
            self?.isPreviewing = false
        }
    }

    private func prepareReflow(_ settings: TextLayerSettings) async throws {
        reflowProgress = 0
        defer { reflowProgress = nil }
        try await store.prepareReflow(bookID: bookID, stamp: settings.reflowStamp) { value in
            Task { @MainActor [weak self] in
                if self?.reflowProgress != nil { self?.reflowProgress = value }
            }
        }
    }

    func apply(_ settings: TextLayerSettings? = nil) async -> Bool {
        isApplying = true
        defer { isApplying = false }
        let target = settings ?? draft
        do {
            if target.reflow { try await prepareReflow(target) }
            try await store.applyTextLayer(target, bookID: bookID)
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    /// Всё выключить: текст как в файле, места возвращаются.
    func reset() async -> Bool {
        var plain = draft
        plain.reflow = false
        plain.cleanup = TextCleanupOptions()
        return await apply(plain)
    }
}

public struct TextCorrectorView: View {
    @State private var model: TextCorrectorModel
    @Environment(\.dismiss) private var dismiss
    private let title: String
    /// Перед применением: открытая читалка записывает своё место.
    private let beforeApply: (() async -> Void)?

    public init(store: LibraryStore, bookID: UUID, title: String, beforeApply: (() async -> Void)? = nil) {
        _model = State(wrappedValue: TextCorrectorModel(store: store, bookID: bookID))
        self.title = title
        self.beforeApply = beforeApply
    }

    public var body: some View {
        NavigationStack {
            Group {
                if model.isLoading {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    form
                }
            }
            .navigationTitle(model.isPDF ? String(localized: "Вид и текст") : String(localized: "Исправить текст"))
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
                    .disabled(model.isLoading || model.isApplying || !(model.isChanged || model.reflowIsStale))
                }
            }
            .alert("Не получилось", isPresented: Binding(get: { model.errorMessage != nil }, set: { if !$0 { model.errorMessage = nil } })) {
                Button("Ладно", role: .cancel) { model.errorMessage = nil }
            } message: {
                Text(model.errorMessage ?? "")
            }
        }
        .task { await model.load() }
        .interactiveDismissDisabled(model.isApplying)
        #if os(macOS)
        .frame(minWidth: 540, minHeight: 600)
        #endif
    }

    private var form: some View {
        Form {
            if model.isPDF {
                Section {
                    Picker("Показывать", selection: Binding(get: { model.draft.reflow }, set: { model.setReflow($0) })) {
                        Text("Страницы").tag(false)
                        Text("Вашей вёрсткой").tag(true)
                    }
                    .pickerStyle(.segmented)
                    if let progress = model.reflowProgress {
                        ProgressView("Собираю вёрстку…", value: progress)
                    }
                    if model.reflowIsStale {
                        Button("Распознано больше страниц — собрать заново") { model.rebuildReflow() }
                    }
                } footer: {
                    Text("Текст PDF своим шрифтом и кеглем: колонки в порядке чтения, без колонтитулов и номеров страниц, переносы склеены, заголовки — главы, сноски — как в книгах. Картинки, формулы и таблицы — областью страницы. У скана — по распознанному тексту. Место чтения переходит между режимами.")
                }
            }

            if !model.isPDF || model.draft.reflow {
                Section {
                    toggle("Расклеить строки внутри абзацев", \.unwrapLines,
                           hint: "Для TXT из распознавания и с форумов: строка экрана стала абзацем. Стихи и списки остаются.")
                    toggle("Типографика", \.typography, hint: "Тире, кавычки по языку книги, многоточие, неразрывные пробелы.")
                    toggle("Расставить «ё»", \.yo, hint: "Только там, где без «ё» слово не прочесть иначе: «все» и «всё» не трогаются.")
                    toggle("Современная орфография", \.prereform,
                           hint: model.prereformDetected ? "В книге похоже на дореформенную: ѣ, і, ъ на конце слов." : "ѣ → е, і → и, ъ на конце слова, -аго → -ого, приставки раз- и из- перед глухими.")
                    toggle("Ошибки распознавания", \.ocrFixes, hint: "Латинские буквы в русских словах, «rn» вместо «m».")
                } header: {
                    Text("Исправить текст")
                } footer: {
                    Text("Файл книги не меняется: исправленный текст — отдельный слой. Поиск, цитаты, чтение вслух и места чтения работают по нему, а выключите — всё вернётся на свои места.")
                }
                preview
            }

            if model.record?.textLayer != nil {
                Section {
                    Button("Как в файле", role: .destructive) {
                        Task {
                            await beforeApply?()
                            if await model.reset() { dismiss() }
                        }
                    }
                    .disabled(model.isApplying)
                }
            }
        }
        .formStyle(.grouped)
    }

    private func toggle(_ title: LocalizedStringKey, _ keyPath: WritableKeyPath<TextCleanupOptions, Bool>, hint: LocalizedStringKey) -> some View {
        Toggle(isOn: Binding(get: { model.draft.cleanup[keyPath: keyPath] }, set: { model.set(keyPath, $0) })) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(hint).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private var preview: some View {
        if model.isPreviewing, model.reflowProgress == nil {
            Section("Было и стало") { ProgressView("Считаю правки…") }
        } else if let tally = model.tally, !model.draft.cleanup.isEmpty {
            Section {
                if tally.total == 0 {
                    Text("Исправлять нечего: текст и так в порядке.").foregroundStyle(.secondary)
                }
                ForEach(CleanupKind.allCases.filter { tally[$0] > 0 }, id: \.self) { kind in
                    DisclosureGroup {
                        ForEach(Array(tally.examples.filter { $0.kind == kind }.enumerated()), id: \.offset) { _, example in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(visible(example.before)).strikethrough().foregroundStyle(.secondary)
                                Text(visible(example.after))
                            }
                            .font(.callout)
                        }
                    } label: {
                        LabeledContent(kind.title) { Text("\(tally[kind])").monospacedDigit() }
                    }
                }
            } header: {
                Text("Было и стало")
            } footer: {
                if tally.total > 0 { Text("Всего правок: \(tally.total)") }
            }
        }
    }

    /// Неразрывный пробел в примере не виден — показать его точкой.
    private func visible(_ text: String) -> String {
        text.replacingOccurrences(of: "\u{00A0}", with: "·").replacingOccurrences(of: "\n", with: " ⏎ ")
    }
}
