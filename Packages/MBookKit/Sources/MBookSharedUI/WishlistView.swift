import ImageIO
import MBookLibrary
import MBookOPDS
import MBookReader
import Observation
import SwiftUI

/// «Хочу прочитать» для интерфейса: список, обложки, правка. Список меняется и
/// без экрана — книга легла на полку, пришло с другого устройства, — поэтому
/// модель слушает `wishlistChanged`.
@MainActor
@Observable
public final class WishlistModel {
    public private(set) var items: [WishlistItem] = []
    public private(set) var covers: [UUID: CGImage] = [:]
    public var errorMessage: String?

    public let store: LibraryStore
    private var observer: (any NSObjectProtocol)?

    public init(store: LibraryStore) {
        self.store = store
        observer = NotificationCenter.default.addObserver(forName: .wishlistChanged, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in await self?.refresh() }
        }
    }

    public var pending: [WishlistItem] { Wishlist.pending(items) }
    public var recentlyShelved: [WishlistItem] { Wishlist.recentlyShelved(items) }

    public func refresh() async {
        items = await store.wishlist()
        for item in items where covers[item.id] == nil {
            if let data = await store.wishlistCover(item.id), let image = Self.image(data) {
                covers[item.id] = image
            } else if let url = item.coverURL, url.scheme?.hasPrefix("http") == true {
                // Обложка с другого устройства: адрес пришёл, картинки ещё нет.
                Task { await loadCover(item.id, from: url) }
            }
        }
    }

    /// Сохранить запись. Возвращает её как сохранилась — может оказаться, что книга уже на полке.
    @discardableResult
    public func save(_ item: WishlistItem, cover: Data? = nil) async -> WishlistItem? {
        do {
            if let cover {
                await store.setWishlistCover(item.id, data: cover)
                covers[item.id] = Self.image(cover)
            }
            let saved = try await store.saveWishlistItem(item)
            await refresh()
            return saved
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }

    public func delete(_ ids: Set<UUID>) async {
        try? await store.deleteWishlistItems(ids)
        for id in ids { covers[id] = nil }
        await refresh()
    }

    public func unshelve(_ item: WishlistItem) async {
        try? await store.unshelveWishlistItem(item.id)
        await refresh()
    }

    private func loadCover(_ id: UUID, from url: URL) async {
        guard let (data, _) = try? await URLSession.shared.data(from: url), let image = Self.image(data) else { return }
        await store.setWishlistCover(id, data: data)
        covers[id] = image
    }

    nonisolated static func image(_ data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 300,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}

/// Список «Хочу прочитать». Без своего стека навигации: на iPhone он живёт
/// внутри полки (отбор), на iPad и Mac — в разделе боковой панели.
public struct WishlistView: View {
    @State private var model: WishlistModel
    @State private var editing: EditRequest?
    @State private var finding: WishlistItem?
    @State private var notice: String?
    private let downloads: DownloadCenter?
    private let query: String
    /// Книга из «Уже на полке» — открыть (по хешу файла).
    private let onOpenBook: ((String) -> Void)?

    struct EditRequest: Identifiable {
        let id = UUID()
        var item: WishlistItem
        var isNew: Bool
    }

    public init(store: LibraryStore, downloads: DownloadCenter?, query: String = "", onOpenBook: ((String) -> Void)? = nil) {
        _model = State(wrappedValue: WishlistModel(store: store))
        self.downloads = downloads
        self.query = query
        self.onOpenBook = onOpenBook
    }

    private var visible: [WishlistItem] {
        let query = query.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return model.pending }
        return model.pending.filter { item in
            ([item.title, item.series ?? "", item.note ?? "", item.recommendedBy ?? ""] + item.authors)
                .contains { $0.localizedStandardContains(query) }
        }
    }

    public var body: some View {
        Group {
            if model.pending.isEmpty && model.recentlyShelved.isEmpty {
                ContentUnavailableView {
                    Label("Список пуст", systemImage: "bookmark")
                } description: {
                    Text("Сюда — книги, которых ещё нет на полке: что посоветовали, что попалось в каталоге. Когда книга появится на полке, запись уйдёт отсюда сама.")
                } actions: {
                    Button("Добавить книгу") { editing = EditRequest(item: WishlistItem(title: ""), isNew: true) }
                        .buttonStyle(.borderedProminent)
                }
            } else {
                list
            }
        }
        .navigationTitle("Хочу прочитать")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { editing = EditRequest(item: WishlistItem(title: ""), isNew: true) } label: {
                    Label("Добавить в «Хочу прочитать»", systemImage: "text.badge.plus")
                }
                .help("Добавить книгу в «Хочу прочитать»")
            }
        }
        .sheet(item: $editing) { request in
            WishlistItemEditor(item: request.item, isNew: request.isNew) { item in
                Task {
                    guard let saved = await model.save(item) else { return }
                    if saved.isShelved {
                        notice = String(localized: "«\(saved.title)» уже на полке — запись в «Уже на полке».")
                    }
                }
            }
        }
        .sheet(item: $finding) { item in
            if let downloads {
                CatalogFinderView(item: item, downloads: downloads)
            }
        }
        .alert("Хочу прочитать", isPresented: Binding(get: { notice != nil }, set: { if !$0 { notice = nil } })) {
            Button("Понятно", role: .cancel) {}
        } message: {
            Text(notice ?? "")
        }
        .alert("Не получилось", isPresented: Binding(get: { model.errorMessage != nil }, set: { if !$0 { model.errorMessage = nil } })) {
            Button("Ладно", role: .cancel) {}
        } message: {
            Text(model.errorMessage ?? "")
        }
        .task { await model.refresh() }
    }

    private var list: some View {
        List {
            if !visible.isEmpty {
                Section {
                    ForEach(visible) { item in
                        Button { editing = EditRequest(item: item, isNew: false) } label: { row(item) }
                            .buttonStyle(.plain)
                            .contextMenu { actions(item) }
                            .swipeActions(edge: .trailing) {
                                Button("Удалить", systemImage: "trash", role: .destructive) { Task { await model.delete([item.id]) } }
                                if downloads != nil {
                                    Button("Найти", systemImage: "magnifyingglass") { finding = item }.tint(.accentColor)
                                }
                            }
                    }
                }
            } else if !query.isEmpty {
                ContentUnavailableView.search(text: query)
            }
            if !model.recentlyShelved.isEmpty {
                Section {
                    ForEach(model.recentlyShelved) { item in
                        shelvedRow(item)
                    }
                } header: {
                    Text("Уже на полке")
                } footer: {
                    Text("Книги с тем же названием и автором появились на полке. Если это не та книга — «Вернуть в список».")
                }
            }
        }
    }

    @ViewBuilder
    private func actions(_ item: WishlistItem) -> some View {
        if downloads != nil {
            Button("Найти в каталогах", systemImage: "magnifyingglass") { finding = item }
        }
        Button("Изменить…", systemImage: "pencil") { editing = EditRequest(item: item, isNew: false) }
        if let link = item.link {
            Link(destination: link) { Label("Открыть ссылку", systemImage: "safari") }
        }
        Button("Удалить", systemImage: "trash", role: .destructive) { Task { await model.delete([item.id]) } }
    }

    private func row(_ item: WishlistItem) -> some View {
        HStack(alignment: .top, spacing: 12) {
            WishlistCover(item: item, image: model.covers[item.id])
                .frame(width: 44, height: 64)
            VStack(alignment: .leading, spacing: 3) {
                Text(item.title).font(.subheadline.weight(.medium)).lineLimit(2)
                Text(item.authorLine).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                if let series = item.series {
                    Text(item.seriesIndex.map { "\(series) · \(Self.number($0))" } ?? series)
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                if let note = item.note {
                    Text(note).font(.caption).lineLimit(2)
                }
                if let from = item.recommendedBy {
                    Label(from, systemImage: "person.wave.2").font(.caption2).foregroundStyle(.tertiary).lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            if downloads != nil {
                Button { finding = item } label: {
                    Image(systemName: "magnifyingglass.circle").font(.title2)
                }
                .buttonStyle(.plain)
                .foregroundStyle(Color.accentColor)
                .accessibilityLabel("Найти в каталогах")
                .help("Найти в каталогах")
            }
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
    }

    private func shelvedRow(_ item: WishlistItem) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title).font(.subheadline).lineLimit(1)
                Text(item.authorLine).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                // Книга уже на полке — текст есть, сложность посчитана (ADR-087).
                if let hash = item.shelvedHash, let difficulty = BookDifficultyCenter.shared.difficulty(hash: hash) {
                    Text(difficulty.summary).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                // Купили бумажную (ADR-119): открывать нечего, книга — на бумажной полке.
                if item.shelvedHash?.hasPrefix(PaperBook.hashPrefix) == true {
                    Label("На бумажной полке", systemImage: "book.closed").font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if let hash = item.shelvedHash, !hash.hasPrefix(PaperBook.hashPrefix), let onOpenBook {
                Button("Открыть") { onOpenBook(hash) }.buttonStyle(.borderless)
            }
            Button("Вернуть в список") { Task { await model.unshelve(item) } }
                .buttonStyle(.borderless)
        }
        .swipeActions(edge: .trailing) {
            Button("Удалить", systemImage: "trash", role: .destructive) { Task { await model.delete([item.id]) } }
        }
    }

    static func number(_ value: Double) -> String {
        value.rounded() == value ? String(Int(value)) : String(value)
    }
}

/// Обложка записи или обложка из названия, как на полке.
struct WishlistCover: View {
    let item: WishlistItem
    let image: CGImage?

    var body: some View {
        ZStack {
            if let image {
                Color.clear.overlay { Image(decorative: image, scale: 1).resizable().aspectRatio(contentMode: .fill) }
            } else {
                LinearGradient(colors: [Color.indigo.opacity(0.55), Color.teal.opacity(0.45)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                    .overlay(Image(systemName: "bookmark").foregroundStyle(.white.opacity(0.9)))
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 4))
        .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(.quaternary))
        .accessibilityHidden(true)
    }
}

/// Карточка записи: название, авторы, серия, ISBN, почему и от кого.
public struct WishlistItemEditor: View {
    @State private var item: WishlistItem
    @State private var authors: String
    @State private var seriesIndex: String
    @State private var link: String
    private let isNew: Bool
    private let onSave: (WishlistItem) -> Void
    @Environment(\.dismiss) private var dismiss

    public init(item: WishlistItem, isNew: Bool, onSave: @escaping (WishlistItem) -> Void) {
        _item = State(wrappedValue: item)
        _authors = State(wrappedValue: item.authors.joined(separator: ", "))
        _seriesIndex = State(wrappedValue: item.seriesIndex.map(WishlistView.number) ?? "")
        _link = State(wrappedValue: item.link?.absoluteString ?? "")
        self.isNew = isNew
        self.onSave = onSave
    }

    public var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Название", text: $item.title)
                    TextField("Авторы через запятую", text: $authors)
                }
                Section {
                    TextField("Серия", text: optional(\.series))
                    TextField("Номер в серии", text: $seriesIndex)
                    TextField(text: optional(\.isbn), prompt: Text(verbatim: "978…")) { Text(verbatim: "ISBN") }
                        .autocorrectionDisabled()
                }
                Section {
                    TextField("Почему хочу прочитать", text: optional(\.note), axis: .vertical)
                        .lineLimit(2...6)
                    TextField("Кто посоветовал, откуда узнал", text: optional(\.recommendedBy))
                    TextField(text: $link, prompt: Text(verbatim: "https://…")) { Text("Ссылка") }
                        .urlKeyboard()
                        .autocorrectionDisabled()
                } footer: {
                    Text("Когда книга с таким названием и автором появится на полке — из каталога, по ссылке, из файла, — запись уйдёт из списка сама.")
                }
            }
            .formStyle(.grouped)
            .navigationTitle(isNew ? String(localized: "Хочу прочитать") : item.title)
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Отмена") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isNew ? String(localized: "Добавить") : String(localized: "Сохранить")) { save() }
                        .disabled(item.title.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 440, minHeight: 440)
        #endif
    }

    private func optional(_ keyPath: WritableKeyPath<WishlistItem, String?>) -> Binding<String> {
        Binding(get: { item[keyPath: keyPath] ?? "" }, set: { item[keyPath: keyPath] = $0 })
    }

    private func save() {
        var result = item
        func cleaned(_ text: String?) -> String? {
            let text = text?.trimmingCharacters(in: .whitespacesAndNewlines)
            return (text?.isEmpty ?? true) ? nil : text
        }
        result.title = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
        result.authors = authors.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        result.series = cleaned(item.series)
        result.seriesIndex = Double(seriesIndex.replacingOccurrences(of: ",", with: "."))
        result.isbn = cleaned(item.isbn)
        result.note = cleaned(item.note)
        result.recommendedBy = cleaned(item.recommendedBy)
        result.link = cleaned(link).flatMap { LinkImporter.normalize($0) }
        result.updatedAt = Date()
        onSave(result)
        dismiss()
    }
}

/// «Найти в каталогах»: запись ищется во всех подключённых каталогах сразу;
/// у каждой найденной книги — каталог и кнопка скачивания. Скачанная книга
/// ляжет на полку и сама уберёт запись из списка.
struct CatalogFinderView: View {
    let item: WishlistItem
    let downloads: DownloadCenter

    @State private var outcome: CatalogSearch.Outcome?
    @State private var clients: [UUID: OPDSClient] = [:]
    @State private var catalogCount = 0
    @State private var selected: CatalogSearch.Result?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                if let outcome {
                    results(outcome)
                } else {
                    ProgressView("Ищу в каталогах…")
                }
            }
            .navigationTitle(item.title)
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Готово") { dismiss() }
                }
            }
            .sheet(item: $selected) { result in
                if let client = clients[result.catalog.id] {
                    EntryDetail(entry: result.entry, session: CatalogSession(catalog: result.catalog, client: client),
                                downloads: downloads, isInLibrary: false)
                        .presentationDetents([.medium, .large])
                }
            }
            .task { await search() }
        }
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 420)
        #endif
    }

    @ViewBuilder
    private func results(_ outcome: CatalogSearch.Outcome) -> some View {
        let sorted = ranked(outcome.results)
        List {
            if catalogCount == 0 {
                ContentUnavailableView("Каталогов нет", systemImage: "globe",
                                       description: Text("Добавьте OPDS-каталог в разделе «Каталоги» — искать будем в нём."))
            } else if sorted.isEmpty {
                ContentUnavailableView("Не нашлось", systemImage: "magnifyingglass",
                                       description: Text("Искали «\(item.searchQuery)» в каталогах: \(catalogCount)."))
            }
            ForEach(sorted) { result in
                HStack(alignment: .top, spacing: 12) {
                    if let client = clients[result.catalog.id] {
                        RemoteThumbnail(url: result.entry.thumbnailURL, client: client, title: result.entry.title)
                            .frame(width: 44, height: 64)
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        Text(result.entry.title).font(.subheadline.weight(.medium)).lineLimit(2)
                        if !result.entry.authors.isEmpty {
                            Text(result.entry.authors.joined(separator: ", ")).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Label(result.catalog.title, systemImage: "globe").font(.caption2).foregroundStyle(.tertiary)
                    }
                    Spacer(minLength: 4)
                    DownloadButton(entry: result.entry, catalog: result.catalog, downloads: downloads, isInLibrary: false)
                }
                .contentShape(Rectangle())
                .onTapGesture { selected = result }
                .padding(.vertical, 2)
            }
            if !outcome.unsearchable.isEmpty || !outcome.failures.isEmpty {
                Section {
                    if !outcome.unsearchable.isEmpty {
                        Text("Без поиска: \(outcome.unsearchable.joined(separator: ", "))")
                    }
                    ForEach(Array(outcome.failures.enumerated()), id: \.offset) { _, failure in
                        Text(verbatim: "\(failure.catalog): \(failure.message)")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
    }

    /// Сначала книги, совпавшие с записью по названию и автору, потом остальная выдача.
    private func ranked(_ results: [CatalogSearch.Result]) -> [CatalogSearch.Result] {
        let key = item.matchKey
        return results.enumerated().sorted { a, b in
            let x = BookMatching.matches(key, BookMatching.Key(title: a.element.entry.title, authors: a.element.entry.authors)) ? 0 : 1
            let y = BookMatching.matches(key, BookMatching.Key(title: b.element.entry.title, authors: b.element.entry.authors)) ? 0 : 1
            return (x, a.offset) < (y, b.offset)
        }
        .map(\.element)
    }

    private func search() async {
        let store = downloads.catalogStore
        var sources: [CatalogSearch.Source] = []
        for catalog in await store.catalogs() {
            let client = OPDSClient(credentials: await store.credentials(for: catalog))
            clients[catalog.id] = client
            sources.append(CatalogSearch.Source(catalog: catalog, client: client))
        }
        catalogCount = sources.count
        let title = BookMatching.titleWithoutSeries(item.title)
        outcome = await CatalogSearch.search(sources, query: item.searchQuery, fallback: title == item.searchQuery ? nil : title)
    }
}

/// «Хочу прочитать» по ссылке — из «Поделиться» и из «Книги по ссылке»:
/// сведения со страницы становятся черновиком карточки, читатель проверяет.
public enum WishlistLink {
    public static func draft(for url: URL) async -> WishlistItem {
        let info = await BookPageInfo.fetch(url)
        var item = WishlistItem(
            title: info.title ?? "", authors: info.authors, series: info.series, isbn: info.isbn,
            link: url, coverURL: info.imageURL
        )
        item.recommendedBy = url.host()?.replacingOccurrences(of: "www.", with: "")
        return item
    }

    /// Сохранить черновик: обложка по адресу со страницы — на устройство.
    @discardableResult
    public static func save(_ item: WishlistItem, to store: LibraryStore) async -> WishlistItem? {
        if let url = item.coverURL, await store.wishlistCover(item.id) == nil,
           let (data, _) = try? await URLSession.shared.data(from: url), WishlistModel.image(data) != nil {
            await store.setWishlistCover(item.id, data: data)
        }
        return try? await store.saveWishlistItem(item)
    }
}
