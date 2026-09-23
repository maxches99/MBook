#if canImport(UIKit)
import MBookDomain
import MBookLibrary
import MBookOPDS
import SwiftUI
import UniformTypeIdentifiers

/// Полка. В MVP — сетка обложек, импорт и переход в читалку.
public struct LibraryScene: View {
    @State private var model: LibraryViewModel
    @State private var isImporterPresented = false
    @State private var opening: OpenedBook?
    @State private var isOpening = false
    @State private var showsStats = false
    @State private var showsCatalogs = false
    /// Загрузки живут дольше листа каталогов: закрыли лист — книга докачается.
    @State private var downloads: DownloadCenter
    private let catalogStore: CatalogStore

    private let settingsStore: ReaderSettingsStore
    private let sampleBookURL: URL?

    struct OpenedBook: Identifiable {
        let record: BookRecord
        let document: any BookDocument
        var id: UUID { record.id }
    }

    public init(store: LibraryStore, settingsStore: ReaderSettingsStore, sampleBookURL: URL? = nil) {
        _model = State(wrappedValue: LibraryViewModel(store: store))
        _downloads = State(wrappedValue: DownloadCenter(store: store))
        catalogStore = CatalogStore(root: LibraryStore.defaultRoot())
        self.settingsStore = settingsStore
        self.sampleBookURL = sampleBookURL
    }

    private static let columns = [GridItem(.adaptive(minimum: 116, maximum: 180), spacing: 18)]

    public var body: some View {
        NavigationStack {
            Group {
                if model.books.isEmpty {
                    emptyState
                } else {
                    grid
                }
            }
            .navigationTitle("Библиотека")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button { isImporterPresented = true } label: { Image(systemName: "plus") }
                        .accessibilityLabel("Добавить книгу")
                }
                ToolbarItem(placement: .topBarLeading) {
                    Button { showsStats = true } label: { Image(systemName: "chart.bar") }
                        .accessibilityLabel("Статистика чтения")
                }
                ToolbarItem(placement: .primaryAction) {
                    Button { showsCatalogs = true } label: { Image(systemName: "globe") }
                        .accessibilityLabel("Каталоги OPDS")
                }
            }
            .overlay { if model.isBusy || isOpening { ProgressView().controlSize(.large) } }
        }
        .fileImporter(
            isPresented: $isImporterPresented,
            allowedContentTypes: Self.importTypes,
            allowsMultipleSelection: true
        ) { result in
            switch result {
            case .success(let urls): Task { await model.importBooks(at: urls) }
            case .failure(let error): model.errorMessage = error.localizedDescription
            }
        }
        .sheet(isPresented: $showsCatalogs) {
            CatalogsView(
                catalogStore: catalogStore,
                downloads: downloads,
                libraryTitles: Set(model.books.map { $0.title.lowercased() })
            )
        }
        .sheet(isPresented: $showsStats) {
            StatsView(store: model.store, books: model.books)
        }
        .fullScreenCover(item: $opening) { opened in
            ReaderScene(
                record: opened.record,
                document: opened.document,
                store: model.store,
                settingsStore: settingsStore
            )
        }
        .alert(
            "Не получилось",
            isPresented: Binding(get: { model.errorMessage != nil }, set: { if !$0 { model.errorMessage = nil } })
        ) {
            Button("Ладно", role: .cancel) { model.errorMessage = nil }
        } message: {
            Text(model.errorMessage ?? "")
        }
        .task {
            downloads.onImported = { Task { await model.refresh() } }
            await model.refresh()
        }
        .onOpenURL { url in
            // «Открыть в…» из «Файлов» и других приложений.
            Task { await model.importBooks(at: [url]) }
        }
        .onChange(of: opening == nil) { _, closed in
            if closed { Task { await model.refresh() } }
        }
    }

    static var importTypes: [UTType] {
        var types: [UTType] = [.epub, .zip, .xml, .data]
        if let fb2 = UTType(filenameExtension: "fb2") { types.insert(fb2, at: 0) }
        return types
    }

    private var grid: some View {
        ScrollView {
            LazyVGrid(columns: Self.columns, spacing: 22) {
                ForEach(model.books) { record in
                    Button { open(record) } label: {
                        BookCoverView(record: record, image: model.covers[record.id])
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        Button("Удалить", systemImage: "trash", role: .destructive) {
                            Task { await model.delete(record) }
                        }
                    }
                }
            }
            .padding(18)
        }
    }

    private var emptyState: some View {
        ContentUnavailableView {
            Label("Книг пока нет", systemImage: "books.vertical")
        } description: {
            Text("Добавьте EPUB или FB2 — из «Файлов», через «Открыть в…» или перетаскиванием.")
        } actions: {
            Button("Добавить книгу") { isImporterPresented = true }
                .buttonStyle(.borderedProminent)
            if let sampleBookURL {
                Button("Открыть пример") {
                    Task { await model.importBooks(at: [sampleBookURL]) }
                }
            }
        }
    }

    private func open(_ record: BookRecord) {
        isOpening = true
        Task {
            defer { isOpening = false }
            guard let document = await model.document(for: record) else { return }
            opening = OpenedBook(record: record, document: document)
        }
    }
}

struct BookCoverView: View {
    let record: BookRecord
    let image: UIImage?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack {
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                } else {
                    placeholder
                }
            }
            .frame(height: 190)
            .frame(maxWidth: .infinity)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.quaternary))
            .overlay(alignment: .bottom) { progressBar }

            Text(record.title)
                .font(.footnote.weight(.medium))
                .lineLimit(2)
                .multilineTextAlignment(.leading)
            Text(record.authorLine)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .accessibilityElement(children: .combine)
    }

    /// Книге без картинки рисуем обложку из названия — полка не должна быть серой.
    private var placeholder: some View {
        LinearGradient(
            colors: [Color(.systemIndigo).opacity(0.85), Color(.systemTeal).opacity(0.75)],
            startPoint: .topLeading, endPoint: .bottomTrailing
        )
        .overlay(
            VStack(spacing: 6) {
                Text(record.title)
                    .font(.caption.weight(.semibold))
                    .multilineTextAlignment(.center)
                    .lineLimit(4)
                Text(record.authorLine)
                    .font(.caption2)
                    .opacity(0.85)
                    .lineLimit(2)
            }
            .foregroundStyle(.white)
            .padding(10)
        )
    }

    @ViewBuilder
    private var progressBar: some View {
        if record.progression > 0.001 {
            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Rectangle().fill(.ultraThinMaterial)
                    Rectangle()
                        .fill(Color.accentColor)
                        .frame(width: proxy.size.width * record.progression)
                }
            }
            .frame(height: 4)
        }
    }
}
#endif
