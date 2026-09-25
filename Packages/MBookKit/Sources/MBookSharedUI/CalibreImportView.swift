import MBookLibrary
import SwiftUI
import UniformTypeIdentifiers

/// «Из Calibre»: выбрать папку библиотеки, посмотреть, что найдено, забрать.
public struct CalibreImportView: View {
    let store: LibraryStore
    let onDone: () -> Void

    @State private var isPicking = false
    @State private var folder: URL?
    @State private var books: [CalibreLibrary.Book] = []
    @State private var tagsAsCollections = false
    @State private var done: Int?
    @State private var report: LibraryStore.CalibreReport?
    @State private var error: String?
    @Environment(\.dismiss) private var dismiss

    public init(store: LibraryStore, onDone: @escaping () -> Void) {
        self.store = store
        self.onDone = onDone
    }

    public var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("Библиотека") {
                        Button(folder?.lastPathComponent ?? String(localized: "Выбрать папку…")) { isPicking = true }
                            .disabled(done != nil)
                    }
                } footer: {
                    Text("Корневая папка библиотеки Calibre — та, где лежит metadata.db. Берутся книги в EPUB и FB2 с названиями, авторами, сериями, аннотациями и обложками из Calibre. Сама библиотека не меняется.")
                }
                if let error {
                    Section { Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
                }
                if !books.isEmpty {
                    Section {
                        LabeledContent("Найдено книг", value: "\(books.count)")
                        let tags = Set(books.flatMap(\.tags)).count
                        if tags > 0 {
                            Toggle("Теги Calibre — коллекциями (\(tags))", isOn: $tagsAsCollections)
                        }
                        if let done {
                            ProgressView(value: Double(done), total: Double(books.count)) {
                                Text("Добавлено \(done) из \(books.count)")
                            }
                        } else if report == nil {
                            Button("Добавить на полку") { Task { await run() } }
                        }
                    }
                }
                if let report {
                    Section("Готово") {
                        LabeledContent("Новых книг", value: "\(report.imported)")
                        if report.duplicates > 0 { LabeledContent("Уже были на полке", value: "\(report.duplicates)") }
                        ForEach(report.failures.prefix(20), id: \.self) { Text($0).font(.caption).foregroundStyle(.orange) }
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Из Calibre")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(report == nil ? String(localized: "Отмена") : String(localized: "Готово")) { close() }.disabled(done != nil)
                }
            }
            .fileImporter(isPresented: $isPicking, allowedContentTypes: [.folder]) { result in
                guard case .success(let url) = result else { return }
                open(url)
            }
        }
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 360)
        #endif
    }

    private func open(_ url: URL) {
        folder?.stopAccessingSecurityScopedResource()
        _ = url.startAccessingSecurityScopedResource()
        folder = url
        error = nil
        report = nil
        do {
            books = try CalibreLibrary(root: url).books()
            if books.isEmpty { error = String(localized: "В библиотеке нет книг в EPUB или FB2.") }
        } catch {
            books = []
            self.error = error.localizedDescription
        }
    }

    private func run() async {
        done = 0
        let result = await store.importCalibre(books, tagsAsCollections: tagsAsCollections) { number in
            await MainActor.run { done = number }
        }
        done = nil
        report = result
        onDone()
    }

    private func close() {
        folder?.stopAccessingSecurityScopedResource()
        onDone()
        dismiss()
    }
}
