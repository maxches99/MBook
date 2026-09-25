import MBookLibrary
import MBookOPDS
import Observation
import SwiftUI

/// Книга по ссылке: вставить адрес, скачать, выбрать книгу со страницы.
@MainActor
@Observable
public final class LinkImportModel {
    public enum State: Equatable {
        case idle
        case working
        case choices([LinkImporter.Candidate])
        case done(String)
        case failed(String)
    }

    public var text = ""
    public private(set) var state = State.idle
    private let store: LibraryStore
    private let importer = LinkImporter()

    public init(store: LibraryStore, text: String = "") {
        self.store = store
        self.text = text
    }

    public var canStart: Bool { LinkImporter.normalize(text) != nil && state != .working }

    public func start() {
        guard let url = LinkImporter.normalize(text) else {
            state = .failed(String(localized: "Это не похоже на адрес страницы."))
            return
        }
        fetch(url)
    }

    public func pick(_ candidate: LinkImporter.Candidate) {
        fetch(candidate.url)
    }

    private func fetch(_ url: URL) {
        state = .working
        Task {
            do {
                switch try await importer.resolve(url) {
                case .file(let file, let source):
                    defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
                    switch try await store.importBook(from: file) {
                    case .imported(let record):
                        await store.setSource(bookID: record.id, url: source)
                        state = .done(String(localized: "«\(record.title)» — на полке. Если книгу допишут, MBook заметит."))
                    case .duplicate(let record):
                        if record.sourceURL == nil { await store.setSource(bookID: record.id, url: source) }
                        state = .done(String(localized: "«\(record.title)» уже была на полке."))
                    }
                case .choices(let candidates):
                    state = .choices(candidates)
                }
            } catch {
                state = .failed(error.localizedDescription)
            }
        }
    }
}

public struct LinkImportView: View {
    @State private var model: LinkImportModel
    private let autoStart: Bool
    private let onDone: () -> Void
    @Environment(\.dismiss) private var dismiss

    public init(store: LibraryStore, text: String = "", autoStart: Bool = false, onDone: @escaping () -> Void = {}) {
        _model = State(wrappedValue: LinkImportModel(store: store, text: text))
        self.autoStart = autoStart
        self.onDone = onDone
    }

    public var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField(text: $model.text, prompt: Text(verbatim: "https://…")) { Text("Адрес") }
                        .urlKeyboard()
                        .autocorrectionDisabled()
                        .onSubmit { model.start() }
                    #if os(iOS)
                    PasteButton(payloadType: String.self) { strings in
                        if let first = strings.first { model.text = first }
                    }
                    #endif
                } footer: {
                    Text("Прямая ссылка на EPUB или FB2 — или страница книги в библиотеке: ссылки на файлы найдутся сами.")
                }
                switch model.state {
                case .idle:
                    EmptyView()
                case .working:
                    Section { HStack { ProgressView(); Text("Скачиваю…").foregroundStyle(.secondary) } }
                case .choices(let candidates):
                    Section("Книги на странице") {
                        ForEach(candidates) { candidate in
                            Button { model.pick(candidate) } label: {
                                HStack {
                                    Text(candidate.title).lineLimit(2)
                                    Spacer()
                                    Text(candidate.format.title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                case .done(let message):
                    Section { Label(message, systemImage: "checkmark.circle.fill").foregroundStyle(.green) }
                case .failed(let message):
                    Section { Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Книга по ссылке")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(isDone ? String(localized: "Готово") : String(localized: "Отмена")) { close() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Скачать") { model.start() }.disabled(!model.canStart)
                }
            }
            .task { if autoStart, model.canStart { model.start() } }
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 320)
        #endif
    }

    private var isDone: Bool {
        if case .done = model.state { return true }
        return false
    }

    private func close() {
        onDone()
        dismiss()
    }
}
