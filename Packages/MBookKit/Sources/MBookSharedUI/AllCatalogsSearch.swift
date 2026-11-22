import MBookLibrary
import MBookOPDS
import Observation
import SwiftUI

/// Поиск сразу по всем каталогам (ADR-114): один запрос — во все каталоги с поиском,
/// выдача по каталогам по мере ответа или одним списком. Новый запрос отменяет прежний.
/// Пароль — только сохранённый: каталог без него или с отказом помечается «нужен вход».
@MainActor
@Observable
final class AllCatalogsSearch {
    enum Layout: String, CaseIterable, Identifiable {
        case byCatalog, merged
        var id: String { rawValue }
    }

    let downloads: DownloadCenter
    var layout: Layout = .byCatalog
    private(set) var query = ""
    /// Запрос принят, а каталоги и полка ещё читаются.
    private(set) var isPreparing = false
    private(set) var board = FederatedSearch.Board(catalogs: [])
    /// Книги, схлопнутые по названию и фамилии автора (ключ дубликатов).
    private(set) var merged: [FederatedSearch.Merged] = []
    private(set) var clients: [UUID: OPDSClient] = [:]
    private var shelf = Duplicates.ShelfIndex()
    private let capabilities = FederatedSearch.Capabilities()
    private var task: Task<Void, Never>?
    private var generation = 0

    init(downloads: DownloadCenter) {
        self.downloads = downloads
    }

    var isActive: Bool { !query.isEmpty }

    func search(_ text: String) {
        task?.cancel()
        generation += 1
        query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            reset()
            return
        }
        let current = generation
        let query = query
        isPreparing = true
        task = Task { [weak self] in await self?.run(query, generation: current) }
    }

    func reset() {
        task?.cancel()
        task = nil
        query = ""
        isPreparing = false
        board = FederatedSearch.Board(catalogs: [])
        merged = []
    }

    private func run(_ query: String, generation current: Int) async {
        let store = downloads.catalogStore
        let catalogs = await store.catalogs().sorted { ($0.lastUsedAt ?? $0.addedAt) > ($1.lastUsedAt ?? $1.addedAt) }
        var targets: [FederatedSearch.Target] = []
        var clients: [UUID: OPDSClient] = [:]
        for catalog in catalogs {
            let lacksPassword = await store.needsPassword(catalog)
            let client = OPDSClient(credentials: await store.credentials(for: catalog), timeout: 15)
            clients[catalog.id] = client
            targets.append(FederatedSearch.Target(catalog: catalog, transport: client, lacksPassword: lacksPassword))
        }
        await refreshShelf()
        guard current == generation else { return }
        self.clients = clients
        board = FederatedSearch.Board(catalogs: catalogs)
        merged = []
        isPreparing = false
        for await update in FederatedSearch.run(targets, query: query, capabilities: capabilities) {
            guard current == generation, !Task.isCancelled else { break }
            board.apply(update)
            if update.status.isFinished { remerge() }
        }
    }

    /// Полка поменялась (скачали книгу) — пересчитать «уже на полке».
    func refreshShelf() async {
        shelf = Duplicates.ShelfIndex(await downloads.store.books())
    }

    private func remerge() {
        merged = board.merged { hits in
            Duplicates.clusters(hits) { Duplicates.MatchKey(title: $0.entry.title, authors: $0.entry.authors) }
        }
    }

    func isOnShelf(_ entry: OPDSEntry) -> Bool {
        shelf.contains(title: entry.title, authors: entry.authors)
    }

    func marks(_ item: FederatedSearch.Merged) -> FederatedSearch.Marks {
        item.marks(onShelf: { isOnShelf($0.entry) }, isDownloading: { downloads.state(for: $0)?.isActive == true })
    }

    func session(for catalog: OPDSCatalog) -> CatalogSession? {
        clients[catalog.id].map { CatalogSession(catalog: catalog, client: $0) }
    }
}

/// Выдача общего поиска — секции списка: по каталогу (статус у каждого) или одним списком.
/// Встраивается в список экрана «Каталоги» (iOS) и в свою панель на Mac.
struct AllCatalogsResults: View {
    let search: AllCatalogsSearch
    @Binding var selected: FederatedSearch.Hit?
    @State private var showsArXiv = false

    var body: some View {
        @Bindable var search = search
        Section {
            Picker("Вид", selection: $search.layout) {
                Text("По каталогам").tag(AllCatalogsSearch.Layout.byCatalog)
                Text("Одним списком").tag(AllCatalogsSearch.Layout.merged)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
        } footer: {
            Text(summary)
        }
        if search.isPreparing {
            Section { ProgressView().frame(maxWidth: .infinity) }
        }
        switch search.layout {
        case .byCatalog: byCatalog
        case .merged: mergedList
        }
        // Научные статьи — не в каталогах OPDS: поиск arXiv тем же запросом (ADR-123).
        Section {
            Button {
                showsArXiv = true
            } label: {
                Label("Искать «\(search.query)» среди статей arXiv", systemImage: "magnifyingglass")
            }
            .sheet(isPresented: $showsArXiv) {
                ArXivSearchView(store: search.downloads.store, text: search.query)
            }
        }
        if !search.board.skipped.isEmpty {
            Section("Без выдачи") {
                ForEach(search.board.skipped) { group in
                    HStack {
                        Label(group.catalog.title, systemImage: group.status == .needsLogin ? "key" : "magnifyingglass")
                        Spacer()
                        StatusBadge(status: group.status)
                    }
                }
            }
        }
    }

    private var summary: String {
        let board = search.board
        let total = board.groups.count
        if search.isPreparing { return String(localized: "Ищу во всех каталогах…") }
        if total == 0 { return String(localized: "Каталогов нет — добавьте OPDS-каталог, искать будем в нём.") }
        if board.isRunning {
            return String(localized: "Ответили \(board.finishedCount) из \(total), найдено книг: \(board.hitCount)")
        }
        return String(localized: "Найдено книг: \(board.hitCount) в каталогах: \(total)")
    }

    @ViewBuilder
    private var byCatalog: some View {
        ForEach(search.board.searchable) { group in
            Section {
                ForEach(group.entries.filter(\.isBook)) { entry in
                    let hit = FederatedSearch.Hit(catalog: group.catalog, entry: entry)
                    HitRow(entry: entry, client: search.clients[group.catalog.id], detail: nil,
                           isOnShelf: search.isOnShelf(entry)) {
                        DownloadButton(entry: entry, catalog: group.catalog, downloads: search.downloads,
                                       isInLibrary: search.isOnShelf(entry))
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { selected = hit }
                }
                if case .failed(let message) = group.status {
                    Text(message).font(.caption).foregroundStyle(.secondary)
                }
            } header: {
                HStack {
                    Text(group.catalog.title)
                    Spacer()
                    StatusBadge(status: group.status)
                }
            }
        }
    }

    @ViewBuilder
    private var mergedList: some View {
        Section {
            if search.merged.isEmpty, !search.board.isRunning, !search.board.groups.isEmpty {
                Text("Ничего не нашлось").foregroundStyle(.secondary)
            }
            ForEach(search.merged) { item in
                let marks = search.marks(item)
                HitRow(entry: item.hits[0].entry, client: search.clients[item.hits[0].catalog.id],
                       detail: item.catalogs.map(\.title).joined(separator: " · "), isOnShelf: marks.onShelf) {
                    OfferMenu(item: item, marks: marks, downloads: search.downloads)
                }
                .contentShape(Rectangle())
                .onTapGesture { selected = item.hits[0] }
            }
        } header: {
            if search.board.isRunning {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Ещё отвечают каталоги")
                }
            }
        }
    }
}

/// Строка найденной книги: обложка, название, авторы, откуда, пометка «на полке».
private struct HitRow<Accessory: View>: View {
    let entry: OPDSEntry
    let client: OPDSClient?
    let detail: String?
    let isOnShelf: Bool
    @ViewBuilder let accessory: () -> Accessory

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            if let client {
                RemoteThumbnail(url: entry.thumbnailURL, client: client, title: entry.title)
                    .frame(width: 40, height: 58)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(entry.title).font(.subheadline.weight(.medium)).lineLimit(2)
                if !entry.authors.isEmpty {
                    Text(entry.authors.joined(separator: ", ")).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                if let detail {
                    Label(detail, systemImage: "globe").font(.caption2).foregroundStyle(.tertiary).lineLimit(1)
                }
                if isOnShelf {
                    Label("Уже на полке", systemImage: "books.vertical").font(.caption2).foregroundStyle(.green)
                }
            }
            Spacer(minLength: 4)
            accessory()
        }
        .padding(.vertical, 2)
    }
}

/// Загрузка схлопнутой книги: выбор каталога и формата. Качается любая из ссылок —
/// показываем «качается»; повторно в очередь не ставим.
private struct OfferMenu: View {
    let item: FederatedSearch.Merged
    let marks: FederatedSearch.Marks
    let downloads: DownloadCenter

    var body: some View {
        let offers = item.offers
        if marks.downloading {
            VStack(spacing: 2) {
                ProgressView().controlSize(.small)
                Text("Качается").font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Уже качается")
        } else if offers.contains(where: { isDone($0) }) {
            Image(systemName: "checkmark.circle.fill").font(.title2).foregroundStyle(.green)
                .accessibilityLabel("На полке")
        } else if offers.isEmpty {
            Text("PDF и др.").font(.caption2).foregroundStyle(.tertiary)
                .accessibilityLabel("Формат не поддерживается")
        } else {
            Menu {
                ForEach(offers) { offer in
                    Button {
                        downloads.enqueue(offer.acquisition.url, catalog: offer.catalog, title: offer.entry.title)
                    } label: {
                        Text(verbatim: "\(offer.format.title) — \(offer.catalog.title)")
                    }
                }
            } label: {
                VStack(spacing: 2) {
                    Image(systemName: marks.onShelf ? "checkmark.circle" : "arrow.down.circle").font(.title2)
                    Text(verbatim: offers[0].format.title).font(.system(size: 9, weight: .semibold))
                }
            } primaryAction: {
                let best = offers[0]
                downloads.enqueue(best.acquisition.url, catalog: best.catalog, title: best.entry.title)
            }
            .menuStyle(.button)
            .buttonStyle(.borderless)
            .fixedSize()
            .accessibilityLabel(marks.onShelf ? "Уже на полке. Скачать ещё раз" : "Скачать: выбрать каталог и формат")
        }
    }

    private func isDone(_ offer: FederatedSearch.Offer) -> Bool {
        if case .done? = downloads.state(for: offer.acquisition.url) { return true }
        return false
    }
}

/// Статус каталога в общем поиске.
struct StatusBadge: View {
    let status: FederatedSearch.Status

    var body: some View {
        switch status {
        case .waiting:
            Text("В очереди").foregroundStyle(.secondary)
        case .searching:
            HStack(spacing: 4) {
                ProgressView().controlSize(.mini)
                Text("Ищу…")
            }
            .foregroundStyle(.secondary)
        case .found(let count):
            Text(count == 0 ? String(localized: "Ничего") : String(localized: "Найдено: \(count)"))
                .foregroundStyle(count == 0 ? Color.secondary : Color.accentColor)
        case .needsLogin:
            Text("Нужен вход").foregroundStyle(.orange)
        case .unsupported:
            Text("Поиск не поддерживается").foregroundStyle(.secondary)
        case .timedOut:
            Text("Не ответил вовремя").foregroundStyle(.orange)
        case .failed:
            Text("Ошибка").foregroundStyle(.red)
        }
    }
}

/// Отдельный экран общего поиска — панель Mac: поле запроса и выдача.
public struct AllCatalogsSearchView: View {
    let downloads: DownloadCenter
    let initialQuery: String

    @State private var search: AllCatalogsSearch
    @State private var text = ""
    @State private var selected: FederatedSearch.Hit?

    public init(downloads: DownloadCenter, query: String) {
        self.downloads = downloads
        initialQuery = query
        _search = State(initialValue: AllCatalogsSearch(downloads: downloads))
        _text = State(initialValue: query)
    }

    public var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack {
                        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                        TextField("Название или автор", text: $text)
                            .textFieldStyle(.plain)
                            .onSubmit { search.search(text) }
                        if search.board.isRunning {
                            ProgressView().controlSize(.small)
                        }
                    }
                }
                if search.isActive {
                    AllCatalogsResults(search: search, selected: $selected)
                } else {
                    Section {
                        Text("Один запрос — во все каталоги, где есть поиск. Каталоги без поиска не трогаем, пароль спрашивать не будем: каталог, где нужен вход, просто помечается.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("Поиск по каталогам")
            .catalogHitDetail($selected, search: search)
        }
        .task(id: initialQuery) {
            text = initialQuery
            if !initialQuery.isEmpty { search.search(initialQuery) }
        }
        .onChange(of: downloads.importedCount) { Task { await search.refreshShelf() } }
    }
}

extension View {
    /// Карточка найденной книги — тем же видом, что в каталоге.
    func catalogHitDetail(_ selected: Binding<FederatedSearch.Hit?>, search: AllCatalogsSearch) -> some View {
        sheet(item: selected) { hit in
            if let session = search.session(for: hit.catalog) {
                EntryDetail(entry: hit.entry, session: session, downloads: search.downloads,
                            isInLibrary: search.isOnShelf(hit.entry))
                    .presentationDetents([.medium, .large])
                    #if os(macOS)
                    .frame(minWidth: 460, minHeight: 360)
                    #endif
            }
        }
    }
}
