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
    @State private var section: Section? = .shelf
    /// Открытая книга окна: iPadOS восстанавливает её, когда возвращает окно.
    @SceneStorage("library.openBook") private var openBookID = ""
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.openWindow) private var openWindow
    @Environment(\.supportsMultipleWindows) private var supportsMultipleWindows
    /// Загрузки живут дольше окна и даже процесса — они общие на приложение.
    private let downloads: DownloadCenter
    private var catalogStore: CatalogStore { downloads.catalogStore }

    private let settingsStore: ReaderSettingsStore
    private let sampleBookURL: URL?

    struct OpenedBook: Identifiable {
        let record: BookRecord
        let document: any BookDocument
        var id: UUID { record.id }
    }

    public init(
        store: LibraryStore,
        settingsStore: ReaderSettingsStore,
        downloads: DownloadCenter,
        sampleBookURL: URL? = nil
    ) {
        _model = State(wrappedValue: LibraryViewModel(store: store))
        self.downloads = downloads
        self.settingsStore = settingsStore
        self.sampleBookURL = sampleBookURL
    }

    private static let columns = [GridItem(.adaptive(minimum: 116, maximum: 180), spacing: 18)]

    /// Разделы боковой панели на iPad. На iPhone каталоги и статистика — листы.
    enum Section: String, Hashable, CaseIterable {
        case shelf, catalogs, stats

        var title: String {
            switch self {
            case .shelf: "Полка"
            case .catalogs: "Каталоги"
            case .stats: "Статистика"
            }
        }

        var icon: String {
            switch self {
            case .shelf: "books.vertical"
            case .catalogs: "globe"
            case .stats: "chart.bar"
            }
        }
    }

    public var body: some View {
        Group {
            if sizeClass == .regular {
                splitView
            } else {
                compactStack
            }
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
        .sheet(isPresented: $showsCatalogs) { catalogsView(embedded: false) }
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
            await model.refresh()
            if let query = Benchmark.bookQuery,
               let record = model.books.first(where: { $0.title.localizedCaseInsensitiveContains(query) }) {
                open(record)
            } else if opening == nil, let id = UUID(uuidString: openBookID),
               let record = model.books.first(where: { $0.id == id }) {
                open(record)
            }
        }
        // Книга из каталога легла на полку — в любом окне, даже скачанная в фоне.
        .onChange(of: downloads.importedCount) { Task { await model.refresh() } }
        .onOpenURL { url in
            // «Открыть в…» из «Файлов» и других приложений.
            Task { await model.importBooks(at: [url]) }
        }
        .onChange(of: opening == nil) { _, closed in
            if closed {
                openBookID = ""
                Task { await model.refresh() }
            }
        }
    }

    // MARK: - Разметка

    /// iPhone и узкое окно iPad: полка, остальное — листами из панели инструментов.
    private var compactStack: some View {
        NavigationStack {
            shelf
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button { showsStats = true } label: { Image(systemName: "chart.bar") }
                            .accessibilityLabel("Статистика чтения")
                    }
                    ToolbarItem(placement: .primaryAction) {
                        Button { showsCatalogs = true } label: { Image(systemName: "globe") }
                            .accessibilityLabel("Каталоги OPDS")
                    }
                    ToolbarItem(placement: .primaryAction) { addButton }
                }
        }
    }

    /// iPad: разделы в боковой панели, как в «Книгах» и «Файлах».
    private var splitView: some View {
        NavigationSplitView {
            List(selection: $section) {
                ForEach(Section.allCases, id: \.self) { item in
                    Label(item.title, systemImage: item.icon)
                        .badge(badge(for: item))
                        .tag(item)
                }
            }
            .navigationTitle("MBook")
        } detail: {
            switch section ?? .shelf {
            case .shelf:
                NavigationStack {
                    shelf.toolbar { ToolbarItem(placement: .primaryAction) { addButton } }
                }
            case .catalogs:
                catalogsView(embedded: true)
            case .stats:
                StatsView(store: model.store, books: model.books, isEmbedded: true)
            }
        }
    }

    private func badge(for section: Section) -> Int {
        switch section {
        case .shelf: model.books.count
        case .catalogs: downloads.activeCount
        case .stats: 0
        }
    }

    private var shelf: some View {
        Group {
            if model.books.isEmpty {
                emptyState
            } else {
                grid
            }
        }
        .navigationTitle("Библиотека")
        .overlay { if model.isBusy || isOpening { ProgressView().controlSize(.large) } }
    }

    private var addButton: some View {
        Button { isImporterPresented = true } label: { Image(systemName: "plus") }
            .accessibilityLabel("Добавить книгу")
            .keyboardShortcut("o", modifiers: .command)
    }

    private func catalogsView(embedded: Bool) -> some View {
        CatalogsView(
            catalogStore: catalogStore,
            downloads: downloads,
            libraryTitles: Set(model.books.map { $0.title.lowercased() }),
            isEmbedded: embedded
        )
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
                        if supportsMultipleWindows {
                            Button("Открыть в новом окне", systemImage: "macwindow.badge.plus") {
                                openWindow(value: record.id)
                            }
                        }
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
            openBookID = record.id.uuidString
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
