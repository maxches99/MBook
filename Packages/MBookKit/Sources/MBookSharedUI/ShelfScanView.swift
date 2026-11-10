import MBookLibrary
import MBookOCR
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers
#if canImport(UIKit)
import UIKit
#endif

/// «Полка по фотографии» (ADR-119): снимок шкафа → надписи на корешках → поиск книги
/// по каждому корешку → список на проверку. Без подтверждения ничего не добавляется.
/// Текст распознаётся на устройстве; в сеть уходят только поисковые запросы
/// (автор и название с корешка) — в FantLab и Open Library.
struct ShelfScanView: View {
    let store: LibraryStore
    let onAdded: () -> Void

    enum Phase: Equatable {
        case pick
        case recognizing
        case searching(done: Int, total: Int)
        case review
    }

    /// Корешок и что по нему нашлось.
    struct Item: Identifiable {
        let id: Int
        var query: SpineQuery
        var candidate: MetadataCandidate?
        var score: Double
        var presence = ShelfMatch.Presence()
        var checked = false
        var failed = false
        /// Выбрано руками — уверенность не показываем.
        var isManual = false

        var isFound: Bool { candidate != nil && (isManual || score >= ShelfMatch.showThreshold) }
    }

    @State private var phase = Phase.pick
    @State private var items: [Item] = []
    @State private var message: String?
    @State private var photo: PhotosPickerItem?
    @State private var showsCamera = false
    @State private var showsFileImporter = false
    @State private var manual: Item?
    @State private var isAdding = false
    @State private var work: Task<Void, Never>?
    @Environment(\.dismiss) private var dismiss

    private var checkedCount: Int { items.filter { $0.checked && $0.candidate != nil }.count }

    var body: some View {
        NavigationStack {
            content
                .navigationTitle("Полка по фотографии")
                .inlineNavigationTitle()
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Закрыть") {
                            work?.cancel()
                            dismiss()
                        }
                    }
                    if phase == .review {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Добавить (\(checkedCount))") { Task { await add() } }
                                .disabled(checkedCount == 0 || isAdding)
                        }
                    }
                }
                .onChange(of: photo) { _, item in
                    guard let item else { return }
                    Task {
                        let data = try? await item.loadTransferable(type: Data.self)
                        photo = nil
                        start(data)
                    }
                }
                .fileImporter(isPresented: $showsFileImporter, allowedContentTypes: [.image]) { result in
                    guard case .success(let url) = result else { return }
                    let access = url.startAccessingSecurityScopedResource()
                    let data = try? Data(contentsOf: url)
                    if access { url.stopAccessingSecurityScopedResource() }
                    start(data)
                }
                #if os(macOS)
                // Continuity Camera: «Импорт с iPhone» в меню «Файл» и в контекстном меню.
                .importsItemProviders([.image]) { providers in
                    guard let provider = providers.first else { return false }
                    Task { start(await Self.imageData(provider)) }
                    return true
                }
                #endif
                #if canImport(UIKit)
                .fullScreenCover(isPresented: $showsCamera) {
                    CameraCapture { image in
                        showsCamera = false
                        start(image?.jpegData(compressionQuality: 0.9))
                    }
                    .ignoresSafeArea()
                }
                #endif
                .sheet(item: $manual) { item in
                    CandidateSearchView(initial: item.query.searchText, spine: item.query.text) { candidate in
                        pick(candidate, for: item.id)
                    }
                }
        }
        #if os(macOS)
        .frame(minWidth: 520, minHeight: 560)
        #endif
    }

    @ViewBuilder
    private var content: some View {
        switch phase {
        case .pick:
            sources
        case .recognizing:
            progress(String(localized: "Читаю корешки…"), value: nil)
        case .searching(let done, let total):
            progress(String(localized: "Ищу книги: \(done) из \(total)"), value: Double(done) / Double(max(total, 1)))
        case .review:
            review
        }
    }

    private func progress(_ title: String, value: Double?) -> some View {
        VStack(spacing: 16) {
            if let value {
                ProgressView(value: value).frame(maxWidth: 260)
            } else {
                ProgressView().controlSize(.large)
            }
            Text(title).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Откуда снимок

    private var sources: some View {
        Form {
            Section {
                #if canImport(UIKit)
                if CameraCapture.isAvailable {
                    Button { showsCamera = true } label: { Label("Снять шкаф", systemImage: "camera") }
                }
                #endif
                PhotosPicker(selection: $photo, matching: .images) {
                    Label("Снимок из «Фото»", systemImage: "photo.on.rectangle")
                }
                Button { showsFileImporter = true } label: { Label("Снимок из файла…", systemImage: "folder") }
                if let message {
                    Text(message).foregroundStyle(.secondary)
                }
            } footer: {
                #if os(macOS)
                Text("Снимок с iPhone: «Файл» → «Импорт с iPhone или iPad» или правый щелчок в этом окне. Текст распознаётся на этом Mac; в FantLab и Open Library уходят только название и автор с каждого корешка.")
                #else
                Text("Снимайте полку целиком и прямо, при хорошем свете: корешки должны читаться. Текст распознаётся на устройстве; в FantLab и Open Library уходят только название и автор с каждого корешка.")
                #endif
            }
        }
        .formStyle(.grouped)
    }

    // MARK: Проверка

    private var review: some View {
        let found = items.filter(\.isFound)
        let missed = items.filter { !$0.isFound }
        return List {
            if found.isEmpty {
                Text("Ни одной книги уверенно узнать не удалось. Поищите вручную по надписям ниже или снимите полку ближе.")
                    .foregroundStyle(.secondary)
            }
            if !found.isEmpty {
                Section {
                    ForEach(found) { item in row(item) }
                } header: {
                    Text("Нашлось: \(found.count)")
                } footer: {
                    Text("Отмечены книги, узнанные уверенно и которых ещё нет на полке. Проверьте список: добавится только отмеченное.")
                }
            }
            if !missed.isEmpty {
                Section("Не узнали") {
                    ForEach(missed) { item in missedRow(item) }
                }
            }
            Section {
                Button("Другой снимок") {
                    items = []
                    phase = .pick
                }
            }
        }
    }

    private func row(_ item: Item) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Button { toggle(item.id) } label: {
                Image(systemName: item.checked ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(item.checked ? Color.accentColor : Color.secondary)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(item.checked ? Text("Отмечена") : Text("Не отмечена"))
            if let candidate = item.candidate {
                CandidateCover(url: candidate.coverURL)
                    .frame(width: 44, height: 64)
                VStack(alignment: .leading, spacing: 3) {
                    Text(candidate.title).font(.subheadline.weight(.medium)).lineLimit(2)
                    if !candidate.authors.isEmpty {
                        Text(candidate.authors.joined(separator: ", ")).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Text("На корешке: «\(item.query.text)»").font(.caption2).foregroundStyle(.tertiary).lineLimit(2)
                    HStack(spacing: 8) {
                        if !item.isManual { confidence(item.score) }
                        presence(item.presence)
                    }
                    Button("Не то — поискать вручную") { manual = item }
                        .font(.caption)
                        .buttonStyle(.borderless)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 2)
    }

    private func missedRow(_ item: Item) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("«\(item.query.text)»").font(.subheadline).lineLimit(3)
            if item.failed {
                Text("Каталог не ответил").font(.caption).foregroundStyle(.orange)
            }
            Button("Поискать вручную") { manual = item }
                .font(.caption)
                .buttonStyle(.borderless)
        }
    }

    private func confidence(_ score: Double) -> some View {
        let percent = Int((score * 100).rounded())
        return Text("\(percent)%")
            .font(.caption2.weight(.semibold).monospacedDigit())
            .padding(.horizontal, 6).padding(.vertical, 1)
            .background((score >= ShelfMatch.checkThreshold ? Color.green : Color.orange).opacity(0.18), in: Capsule())
            .foregroundStyle(score >= ShelfMatch.checkThreshold ? Color.green : Color.orange)
            .accessibilityLabel(Text("Уверенность \(percent)%"))
    }

    @ViewBuilder
    private func presence(_ presence: ShelfMatch.Presence) -> some View {
        if presence.paper != nil {
            Label("Уже на бумажной полке", systemImage: "books.vertical").font(.caption2).foregroundStyle(.secondary)
        } else if presence.ebook != nil {
            Label("Есть электронная", systemImage: "book").font(.caption2).foregroundStyle(.secondary)
        }
    }

    // MARK: Действия

    private func toggle(_ id: Int) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].checked.toggle()
    }

    private func pick(_ candidate: MetadataCandidate, for id: Int) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].candidate = candidate
        items[index].isManual = true
        items[index].score = 1
        items[index].checked = true
        Task {
            let books = await store.books()
            let paper = await store.paperBooks()
            if let index = items.firstIndex(where: { $0.id == id }) {
                items[index].presence = ShelfMatch.presence(candidate.matchKey, books: books, paper: paper)
            }
        }
    }

    private func start(_ data: Data?) {
        guard let data else { return }
        work?.cancel()
        work = Task { await process(data) }
    }

    private func process(_ data: Data) async {
        message = nil
        phase = .recognizing
        let spines: [ShelfSpine]
        do {
            spines = try await Task.detached(priority: .userInitiated) {
                guard let image = ShelfPhotoReader.image(from: data) else { return [ShelfSpine]() }
                return try ShelfPhotoReader.spines(in: image, languages: ShelfPhotoReader.languages())
            }.value
        } catch {
            message = error.localizedDescription
            phase = .pick
            return
        }
        let queries = spines.compactMap { spine in SpineQuery.make(spine).map { (id: spine.id, query: $0) } }
        guard !queries.isEmpty else {
            message = String(localized: "На снимке не нашлось читаемых надписей на корешках. Подойдите ближе или снимите при свете поярче.")
            phase = .pick
            return
        }
        phase = .searching(done: 0, total: queries.count)
        let books = await store.books()
        let paper = await store.paperBooks()
        var found: [Item] = []
        let search = ShelfScanSearch()
        // По три запроса одновременно: быстрее, и каталоги не завалены сотней сразу.
        await withTaskGroup(of: Item.self) { group in
            var pending = queries[...]
            func next() {
                guard let (id, query) = pending.popFirst() else { return }
                group.addTask {
                    do {
                        let candidates = try await search.candidates(for: query)
                        let best = ShelfMatch.best(candidates, query: query)
                        return Item(id: id, query: query, candidate: best?.candidate, score: best?.score ?? 0)
                    } catch {
                        return Item(id: id, query: query, candidate: nil, score: 0, failed: true)
                    }
                }
            }
            for _ in 0..<3 { next() }
            for await var item in group {
                if let candidate = item.candidate {
                    item.presence = ShelfMatch.presence(candidate.matchKey, books: books, paper: paper)
                    item.checked = item.score >= ShelfMatch.checkThreshold && item.presence.isEmpty
                }
                found.append(item)
                phase = .searching(done: found.count, total: queries.count)
                if Task.isCancelled { group.cancelAll() } else { next() }
            }
        }
        guard !Task.isCancelled else { return }
        let drop = ShelfMatch.duplicates(found.filter(\.isFound).map { ($0.id, $0.candidate?.id, $0.score) })
        items = found.filter { !drop.contains($0.id) }.sorted { $0.id < $1.id }
        phase = .review
    }

    private func add() async {
        isAdding = true
        defer { isAdding = false }
        let books = items.filter(\.checked).compactMap { item in
            item.candidate.map { PaperBooks.make(from: PaperCatalog.Card(candidate: $0)) }
        }
        do {
            _ = try await store.addPaperBooks(books)
            onAdded()
            dismiss()
        } catch {
            message = error.localizedDescription
        }
    }

    #if os(macOS)
    static func imageData(_ provider: NSItemProvider) async -> Data? {
        await withCheckedContinuation { continuation in
            _ = provider.loadDataRepresentation(for: .image) { data, _ in continuation.resume(returning: data) }
        }
    }
    #endif
}

/// Маленькая обложка из каталога по адресу.
struct CandidateCover: View {
    let url: URL?

    var body: some View {
        AsyncImage(url: url) { phase in
            if let image = phase.image {
                image.resizable().aspectRatio(contentMode: .fill)
            } else {
                LinearGradient(colors: [Color.brown.opacity(0.45), Color.orange.opacity(0.3)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                    .overlay(Image(systemName: "book.closed").foregroundStyle(.white.opacity(0.9)))
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 4))
        .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(.quaternary))
        .accessibilityHidden(true)
    }
}

/// «Не то — поискать вручную»: поиск по FantLab и Open Library, строка запроса —
/// с корешка, её можно поправить.
struct CandidateSearchView: View {
    let spine: String
    let onPick: (MetadataCandidate) -> Void
    @State private var text: String
    @State private var results: [MetadataCandidate] = []
    @State private var isSearching = false
    @State private var message: String?
    @Environment(\.dismiss) private var dismiss

    init(initial: String, spine: String, onPick: @escaping (MetadataCandidate) -> Void) {
        _text = State(wrappedValue: initial)
        self.spine = spine
        self.onPick = onPick
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    TextField("Название и автор", text: $text)
                        .autocorrectionDisabled()
                        .onSubmit { Task { await search() } }
                    Button("Найти") { Task { await search() } }
                        .disabled(text.trimmingCharacters(in: .whitespaces).isEmpty || isSearching)
                } footer: {
                    if !spine.isEmpty { Text("На корешке: «\(spine)»") }
                }
                if isSearching {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text("Ищу…").foregroundStyle(.secondary)
                    }
                }
                if let message {
                    Text(message).foregroundStyle(.secondary)
                }
                ForEach(results) { candidate in
                    Button {
                        onPick(candidate)
                        dismiss()
                    } label: {
                        HStack(alignment: .top, spacing: 12) {
                            CandidateCover(url: candidate.coverURL).frame(width: 36, height: 52)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(candidate.title).font(.subheadline.weight(.medium)).lineLimit(2)
                                Text(candidate.authors.joined(separator: ", ")).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                Text([candidate.year.map(String.init), candidate.source.title].compactMap { $0 }.joined(separator: " · "))
                                    .font(.caption2).foregroundStyle(.tertiary)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .navigationTitle("Поиск книги")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Отмена") { dismiss() } }
            }
            .task { await search() }
        }
        #if os(macOS)
        .frame(minWidth: 440, minHeight: 460)
        #endif
    }

    private func search() async {
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return }
        isSearching = true
        message = nil
        defer { isSearching = false }
        let lookup = MetadataLookup()
        let primary = MetadataSource.preferred(language: nil, title: query)
        var found: [MetadataCandidate] = []
        var failed = false
        for source in [primary, primary.other] {
            do { found += try await lookup.search(query, in: source) } catch { failed = true }
        }
        results = found
        if found.isEmpty {
            message = failed ? String(localized: "Каталоги не ответили. Проверьте подключение к интернету.") : String(localized: "Ничего не нашлось.")
        }
    }
}
