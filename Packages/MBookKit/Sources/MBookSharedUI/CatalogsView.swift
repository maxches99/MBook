import MBookLibrary
import MBookOPDS
import MBookSync
import MBookUpdates
import SwiftUI

/// Открытый каталог: сам каталог и клиент с его паролем.
struct CatalogSession: Hashable {
    let catalog: OPDSCatalog
    let client: OPDSClient

    static func == (lhs: CatalogSession, rhs: CatalogSession) -> Bool { lhs.catalog.id == rhs.catalog.id }
    func hash(into hasher: inout Hasher) { hasher.combine(catalog.id) }
}

/// Страница каталога в стеке навигации: адрес фида (или выдачи поиска).
struct FeedRoute: Hashable {
    let session: CatalogSession
    let url: URL
    let title: String
}

/// Переходы по стеку каталога из его страниц: открыть фид поверх (из карточки
/// книги, из выдачи поиска) и вернуться к первой странице каталога.
struct CatalogNavigation {
    var push: (FeedRoute) -> Void
    /// Раздел источника по правилам — тоже в общий стек: экран из
    /// `navigationDestination(item:)` поверх стека SwiftUI ставит заново после
    /// каждого перехода, и раздел открывался второй раз.
    var pushSource: (RuleSourceRoute) -> Void
    /// Нет — уже на первой странице.
    var home: (() -> Void)?
}

private struct CatalogNavigationKey: EnvironmentKey {
    static var defaultValue: CatalogNavigation? { nil }
}

extension EnvironmentValues {
    var catalogNavigation: CatalogNavigation? {
        get { self[CatalogNavigationKey.self] }
        set { self[CatalogNavigationKey.self] = newValue }
    }
}

/// Список каталогов: добавить по адресу, изменить, удалить, открыть.
public struct CatalogsView: View {
    let catalogStore: CatalogStore
    let downloads: DownloadCenter
    /// Книги библиотеки — чтобы показывать «уже есть» у того, что скачано раньше.
    let libraryTitles: Set<String>
    /// Встроен в боковую панель iPad, а не открыт листом: закрывать нечего.
    var isEmbedded = false

    public init(catalogStore: CatalogStore, downloads: DownloadCenter, libraryTitles: Set<String>, isEmbedded: Bool = false) {
        self.catalogStore = catalogStore
        self.downloads = downloads
        self.libraryTitles = libraryTitles
        self.isEmbedded = isEmbedded
        ruleStore = RuleSourceStore.shared(root: catalogStore.root)
        _allSearch = State(initialValue: AllCatalogsSearch(downloads: downloads))
    }

    let ruleStore: RuleSourceStore

    @State private var catalogs: [OPDSCatalog] = []
    /// Каталоги с логином, но без пароля на этом устройстве — пришли с другого (ADR-074).
    @State private var needsPassword: Set<UUID> = []
    // Разнотипный путь: фиды каталогов и экраны источников по правилам.
    @State private var path = NavigationPath()
    @State private var editing: EditTarget?
    @State private var ruleEditing: RuleSourcesSection.EditTarget?
    @State private var ruleReload = 0
    @State private var showsDownloads = false
    /// Поиск сразу по всем каталогам (ADR-114) — из поля поиска этого экрана.
    @State private var allSearch: AllCatalogsSearch
    @State private var searchText = ""
    @State private var selectedHit: FederatedSearch.Hit?
    @Environment(UpdateCenter.self) private var updates: UpdateCenter?
    @Environment(\.dismiss) private var dismiss

    enum EditTarget: Identifiable {
        case new(prefill: URL?)
        case existing(OPDSCatalog)
        var id: String {
            switch self {
            case .new(let url): "new-\(url?.absoluteString ?? "")"
            case .existing(let catalog): catalog.id.uuidString
            }
        }
    }

    /// Публичный каталог книг, перешедших в общественное достояние, — как пример,
    /// с чего начать. Добавляется только по нажатию.
    static let gutenberg = URL(string: "https://www.gutenberg.org/ebooks.opds/")!

    public var body: some View {
        NavigationStack(path: $path) {
            List {
                if allSearch.isActive {
                    AllCatalogsResults(search: allSearch, selected: $selectedHit)
                } else {
                    catalogSections
                }
            }
            .allCatalogsSearchField($searchText, search: allSearch)
            .catalogHitDetail($selectedHit, search: allSearch)
            .onChange(of: downloads.importedCount) { Task { await allSearch.refreshShelf() } }
            .navigationTitle("Каталоги")
            .inlineNavigationTitle()
            .toolbar {
                if !isEmbedded {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Закрыть") { dismiss() }
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button { editing = .new(prefill: nil) } label: { Image(systemName: "plus") }
                        .accessibilityLabel("Добавить каталог")
                }
            }
            .navigationDestination(for: FeedRoute.self) { route in
                FeedView(route: route, downloads: downloads, libraryTitles: libraryTitles)
                    .environment(\.catalogNavigation, catalogNavigation)
            }
            .navigationDestination(for: RuleSourceRoute.self) { route in
                RuleSourceView(route: route)
                    .environment(\.catalogNavigation, catalogNavigation)
            }
            .navigationDestination(for: RuleFilterRoute.self) { route in
                RuleFilterValuesView(route: route)
            }
            .navigationDestination(for: RuleSeriesRoute.self) { route in
                RuleSeriesView(route: route, downloads: downloads)
            }
            .sheet(item: $editing) { target in
                CatalogEditor(target: target, store: catalogStore) { saved in
                    editing = nil
                    Task { await reload(opening: saved) }
                }
            }
            .sheet(item: $ruleEditing) { target in
                if case .subscribe = target {
                    RuleSubscribeView { ruleReload += 1 }
                } else {
                    RuleSourceEditor(target: target, store: ruleStore) {
                        ruleEditing = nil
                        ruleReload += 1
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                if downloads.activeCount > 0 {
                    Button { showsDownloads = true } label: {
                        Label("Загружается: \(downloads.activeCount)", systemImage: "arrow.down.circle")
                            .font(.footnote.weight(.medium))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(.regularMaterial, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .padding(.bottom, 8)
                }
            }
            .sheet(isPresented: $showsDownloads) {
                DownloadsListView(downloads: downloads)
            }
        }
        .task { await reload(opening: nil) }
        // Каталоги и источники пришли с другого устройства или из файла профиля.
        .onReceive(NotificationCenter.default.publisher(for: .profileDidSync)) { _ in
            ruleReload += 1
            Task { await reload(opening: nil) }
        }
    }

    /// Первая страница стека — каталог (или раздел подписки), с которого его открыли.
    private var catalogNavigation: CatalogNavigation {
        CatalogNavigation(
            push: { path.append($0) },
            pushSource: { path.append($0) },
            home: path.count > 1 ? { path.removeLast(path.count - 1) } : nil
        )
    }

    /// Список каталогов, подписок и источников по правилам — когда общий поиск не идёт.
    @ViewBuilder
    private var catalogSections: some View {
        if catalogs.isEmpty {
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Каталоги OPDS")
                        .font(.headline)
                    Text("Свой Calibre, домашний сервер или публичная библиотека: книги из каталога скачиваются прямо на полку.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)
                Button {
                    editing = .new(prefill: nil)
                } label: {
                    Label("Добавить по адресу", systemImage: "plus")
                }
                Button {
                    editing = .new(prefill: Self.gutenberg)
                } label: {
                    Label("Попробовать Project Gutenberg", systemImage: "books.vertical")
                }
            }
        } else {
            Section {
                ForEach(catalogs) { catalog in
                    catalogRow(catalog)
                }
            }
            if let updates, !updates.subscriptions.isEmpty {
                Section("Подписки") {
                    ForEach(updates.subscriptions) { subscription in
                        Button { Task { await open(subscription) } } label: {
                            HStack {
                                Label(subscription.title, systemImage: "bell")
                                Spacer()
                                if !subscription.newEntries.isEmpty {
                                    Text("+\(subscription.newEntries.count)")
                                        .font(.caption.weight(.semibold))
                                        .padding(.horizontal, 7).padding(.vertical, 2)
                                        .background(Color.accentColor.opacity(0.15), in: Capsule())
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        if let updates, !updates.seriesSubscriptions.isEmpty {
            seriesSubscriptions(updates)
        }
        RuleSourcesSection(store: ruleStore, reloadToken: ruleReload) { ruleEditing = $0 }
    }

    /// Колокольчики на сериях источников по правилам: «+N» новых глав, переход к серии.
    private func seriesSubscriptions(_ updates: UpdateCenter) -> some View {
        Section("Серии") {
            ForEach(updates.seriesSubscriptions) { subscription in
                Button { Task { await open(subscription) } } label: {
                    HStack {
                        Label(subscription.title, systemImage: "bell")
                        Spacer()
                        if !subscription.newChapters.isEmpty {
                            Text("+\(subscription.newChapters.count)")
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 7).padding(.vertical, 2)
                                .background(Color.accentColor.opacity(0.15), in: Capsule())
                                .accessibilityLabel("Новых глав: \(subscription.newChapters.count)")
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .swipeActions {
                    Button(role: .destructive) {
                        Task { await updates.unsubscribeSeries(subscription.id) }
                    } label: { Label("Не следить", systemImage: "bell.slash") }
                }
                .swipeActions(edge: .leading) {
                    if !subscription.newChapters.isEmpty, updates.canDownloadChapters {
                        Button {
                            Task { try? await updates.downloadNewChapters(series: subscription.id) }
                        } label: { Label("Догрузить", systemImage: "arrow.down.circle") }
                            .tint(.accentColor)
                    }
                }
                .contextMenu {
                    if !subscription.newChapters.isEmpty, updates.canDownloadChapters {
                        Button("Догрузить новые главы", systemImage: "arrow.down.circle") {
                            Task { try? await updates.downloadNewChapters(series: subscription.id) }
                        }
                    }
                }
            }
        }
    }

    private func open(_ subscription: RuleSeriesSubscription) async {
        guard let source = await ruleStore.source(id: subscription.sourceID) else { return }
        let entry = RuleSourceEntry(title: subscription.title, url: subscription.seriesURL, cover: subscription.cover)
        path.append(RuleSeriesRoute(session: RuleSourceSession(source: source), entry: entry))
    }

    private func catalogRow(_ catalog: OPDSCatalog) -> some View {
        let missingPassword = needsPassword.contains(catalog.id)
        return Button {
            // Пароля нет — сначала спросить его, а не ловить отказ сервера.
            if missingPassword { editing = .existing(catalog) } else { Task { await open(catalog) } }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: missingPassword ? "key" : catalog.username == nil ? "globe" : "lock.shield")
                    .font(.title3)
                    .foregroundStyle(missingPassword ? Color.orange : Color.accentColor)
                    .frame(width: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text(catalog.title).foregroundStyle(.primary)
                    HStack(spacing: 4) {
                        if catalog.isInsecure {
                            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                                .accessibilityLabel("Незащищённое соединение")
                        }
                        Text(catalog.url.host() ?? catalog.url.absoluteString)
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    if missingPassword {
                        Text("Нужен пароль — нажмите, чтобы ввести")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
                Spacer()
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
            }
            .contentShape(Rectangle())
        }
        // Без этого список красит весь текст строки в цвет кнопки.
        .buttonStyle(.plain)
        .swipeActions {
            Button(role: .destructive) {
                Task {
                    try? await catalogStore.delete(catalog)
                    await reload(opening: nil)
                }
            } label: { Label("Удалить", systemImage: "trash") }
            Button { editing = .existing(catalog) } label: { Label("Изменить", systemImage: "pencil") }
                .tint(.indigo)
        }
        .contextMenu {
            Button { editing = .existing(catalog) } label: { Label("Изменить", systemImage: "pencil") }
        }
    }

    private func reload(opening saved: OPDSCatalog?) async {
        catalogs = await catalogStore.catalogs().sorted {
            ($0.lastUsedAt ?? $0.addedAt) > ($1.lastUsedAt ?? $1.addedAt)
        }
        var missing: Set<UUID> = []
        for catalog in catalogs where await catalogStore.needsPassword(catalog) { missing.insert(catalog.id) }
        needsPassword = missing
        if let saved { await open(saved) }
    }

    /// Подписка открывается прямо своим разделом.
    private func open(_ subscription: FeedSubscription) async {
        guard let catalog = catalogs.first(where: { $0.id == subscription.catalogID }) else { return }
        let credentials = await catalogStore.credentials(for: catalog)
        let session = CatalogSession(catalog: catalog, client: OPDSClient(credentials: credentials))
        path = NavigationPath([FeedRoute(session: session, url: subscription.url, title: subscription.title)])
    }

    private func open(_ catalog: OPDSCatalog) async {
        let credentials = await catalogStore.credentials(for: catalog)
        await catalogStore.touch(catalog)
        let session = CatalogSession(catalog: catalog, client: OPDSClient(credentials: credentials))
        path = NavigationPath([FeedRoute(session: session, url: catalog.url, title: catalog.title)])
    }
}

/// Добавление и правка каталога. Адрес проверяется запросом: если по нему
/// не каталог — сохранять нечего, а название берётся из самого фида.
struct CatalogEditor: View {
    let target: CatalogsView.EditTarget
    let store: CatalogStore
    let onSave: (OPDSCatalog) -> Void

    @State private var address = ""
    @State private var title = ""
    @State private var needsLogin = false
    @State private var username = ""
    @State private var password = ""
    @State private var isChecking = false
    @State private var error: String?
    @State private var didFill = false
    /// Каталог пришёл с другого устройства без пароля: его надо ввести.
    @State private var missingPassword = false
    @Environment(\.dismiss) private var dismiss

    private var existing: OPDSCatalog? {
        if case .existing(let catalog) = target { return catalog }
        return nil
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField(text: $address, prompt: Text(verbatim: "https://example.org/opds")) {
                        Text("Адрес")
                    }
                        .urlKeyboard()
                        .autocorrectionDisabled()
                    TextField("Название (по умолчанию — из каталога)", text: $title)
                } header: {
                    Text("Адрес каталога")
                } footer: {
                    if normalizedURL?.scheme == "http" {
                        Label("Соединение без шифрования: логин, пароль и книги идут по сети открытым текстом. Для домашнего Calibre это обычно нормально, для интернета — нет.",
                              systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.orange)
                    } else {
                        Text(verbatim: "Для Calibre: адрес сервера и /opds, например http://192.168.1.10:8080/opds.")
                    }
                }
                Section {
                    Toggle("Нужен логин", isOn: $needsLogin.animation())
                    if needsLogin {
                        TextField("Логин", text: $username)
                            .urlKeyboard()
                            .autocorrectionDisabled()
                            .textContentType(.username)
                        SecureField(existing?.username != nil && !missingPassword
                                        ? String(localized: "Пароль (оставьте пустым, чтобы не менять)") : String(localized: "Пароль"),
                                    text: $password)
                            .textContentType(.password)
                    }
                } footer: {
                    if missingPassword {
                        Text("Каталог пришёл с другого устройства, а пароли не синхронизируются: введите пароль на этом.")
                    } else if needsLogin {
                        Text("Пароль хранится в Связке ключей только на этом устройстве.")
                    }
                }
                if let error {
                    Section { Text(error).foregroundStyle(.red).font(.footnote) }
                }
            }
            .navigationTitle(existing == nil ? String(localized: "Новый каталог") : String(localized: "Каталог"))
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Отмена") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    if isChecking {
                        ProgressView()
                    } else {
                        Button("Сохранить") { Task { await save() } }
                            .disabled(normalizedURL == nil)
                    }
                }
            }
            .onAppear(perform: fill)
            .task { if let existing { missingPassword = await store.needsPassword(existing) } }
        }
    }

    /// Адрес без схемы дополняем https — люди редко её пишут.
    private var normalizedURL: URL? {
        let raw = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return nil }
        let withScheme = raw.contains("://") ? raw : "https://\(raw)"
        guard let url = URL(string: withScheme), url.host() != nil,
              ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return nil }
        return url
    }

    /// Поля заполняются один раз: форма может «появиться» снова (например, когда
    /// раскрываются поля логина), и повторное заполнение сбрасывало бы ввод.
    private func fill() {
        guard !didFill else { return }
        didFill = true
        switch target {
        case .new(let prefill):
            address = prefill?.absoluteString ?? ""
        case .existing(let catalog):
            address = catalog.url.absoluteString
            title = catalog.title
            needsLogin = catalog.username != nil
            username = catalog.username ?? ""
        }
    }

    private func save() async {
        guard let url = normalizedURL else { return }
        isChecking = true
        error = nil
        defer { isChecking = false }

        var credentials: OPDSClient.Credentials?
        if needsLogin {
            let keep = existing.flatMap { password.isEmpty ? $0 : nil }
            if let keep, let saved = await store.credentials(for: keep) {
                credentials = OPDSClient.Credentials(user: username, password: saved.password)
            } else {
                credentials = OPDSClient.Credentials(user: username, password: password)
            }
        }
        do {
            let feed = try await OPDSClient(credentials: credentials).feed(at: url)
            var catalog = existing ?? OPDSCatalog(title: "", url: url)
            catalog.url = url
            catalog.title = title.trimmingCharacters(in: .whitespaces).isEmpty ? feed.title : title
            catalog.username = needsLogin ? username : nil
            try await store.save(catalog, password: needsLogin && !password.isEmpty ? password : nil)
            onSave(catalog)
        } catch {
            self.error = error.localizedDescription
        }
    }
}

private extension View {
    /// Поле общего поиска по каталогам (ADR-114). На iPhone и iPad — поле поиска экрана
    /// «Каталоги»; на Mac у окна своё поле в панели инструментов (поиск по полке), а
    /// общий поиск — в боковой панели.
    @ViewBuilder
    func allCatalogsSearchField(_ text: Binding<String>, search: AllCatalogsSearch) -> some View {
        #if os(iOS)
        searchable(text: text, prompt: Text("Искать во всех каталогах"))
            .onSubmit(of: .search) { search.search(text.wrappedValue) }
            .onChange(of: text.wrappedValue) { _, value in
                if value.trimmingCharacters(in: .whitespaces).isEmpty { search.reset() }
            }
        #else
        self
        #endif
    }
}
