import ImageIO
import MBookLibrary
import MBookOPDS
import SwiftUI
import UniformTypeIdentifiers

/// Открытый источник по правилам: правила и клиент с его cookies.
struct RuleSourceSession: Hashable {
    let source: RuleSource
    let client: RuleSourceClient

    init(source: RuleSource) {
        self.source = source
        client = RuleSourceClient(rules: source)
    }

    /// Сессия с уже работающим клиентом — например, у главы в очереди загрузок.
    init(source: RuleSource, client: RuleSourceClient) {
        self.source = source
        self.client = client
    }

    static func == (lhs: RuleSourceSession, rhs: RuleSourceSession) -> Bool { lhs.source == rhs.source }
    func hash(into hasher: inout Hasher) { hasher.combine(source.id) }
}

/// Лента и поиск источника в стеке навигации каталогов, а с `section` — раздел
/// каталога сайта (ADR-126).
struct RuleSourceRoute: Hashable {
    let session: RuleSourceSession
    var section: SectionRules?
}

/// Значения одной группы подразделов раздела: «Marvel → Жанр» (ADR-128).
struct RuleFilterRoute: Hashable {
    let session: RuleSourceSession
    let section: SectionRules
    let group: RuleSourceFilterGroup
}

/// Карточка серии источника.
struct RuleSeriesRoute: Hashable {
    let session: RuleSourceSession
    let entry: RuleSourceEntry
}

// MARK: - Список источников

/// Раздел списка каталогов: источники комиксов по правилам — открыть, добавить,
/// изменить, удалить, поделиться; подписки на наборы правил и исправность
/// источников (ADR-075).
struct RuleSourcesSection: View {
    let store: RuleSourceStore
    /// Меняется после сохранения в редакторе — список перечитывается.
    let reloadToken: Int
    /// Лист редактора показывает экран каталогов: лист из секции списка внутри
    /// другого листа закрывает оба.
    let edit: (EditTarget) -> Void

    @State private var sources: [RuleSource] = []
    @State private var checking: Set<String> = []
    @State private var updating: RuleSource?
    @Environment(UpdateCenter.self) private var updates: UpdateCenter?

    enum EditTarget: Identifiable {
        case new
        case existing(RuleSource)
        /// «Подписаться на набор правил…».
        case subscribe
        var id: String {
            switch self {
            case .new: "new"
            case .existing(let source): source.id
            case .subscribe: "subscribe"
            }
        }
    }

    var body: some View {
        Section {
            ForEach(sources) { source in
                NavigationLink(value: RuleSourceRoute(session: RuleSourceSession(source: source))) {
                    row(source)
                }
                .swipeActions {
                    Button(role: .destructive) {
                        Task { await delete(source) }
                    } label: { Label("Удалить", systemImage: "trash") }
                    Button { edit(.existing(source)) } label: { Label("Изменить", systemImage: "pencil") }
                        .tint(.indigo)
                }
                .contextMenu {
                    Button { edit(.existing(source)) } label: { Label("Изменить правила", systemImage: "pencil") }
                    ShareLink(item: RuleSourcesFile(sources: [source]), preview: SharePreview(source.title)) {
                        Label("Поделиться правилами", systemImage: "square.and.arrow.up")
                    }
                    if updates != nil {
                        Button { Task { await check(source) } } label: {
                            Label("Проверить сейчас", systemImage: "stethoscope")
                        }
                    }
                    Button(role: .destructive) {
                        Task { await delete(source) }
                    } label: { Label("Удалить", systemImage: "trash") }
                }
            }
            if let updates {
                ForEach(updates.ruleSubscriptions) { subscription in
                    subscriptionRow(subscription, updates: updates)
                }
            }
            Button {
                edit(.new)
            } label: {
                Label("Добавить правила", systemImage: "plus")
            }
            if updates != nil {
                Button {
                    edit(.subscribe)
                } label: {
                    Label("Подписаться на набор правил…", systemImage: "arrow.triangle.2.circlepath")
                }
            }
            if sources.count > 1 {
                ShareLink(item: RuleSourcesFile(sources: sources), preview: SharePreview(String(localized: "Источники комиксов"))) {
                    Label("Поделиться всеми правилами", systemImage: "square.and.arrow.up.on.square")
                }
            }
        } header: {
            Text("Источники комиксов")
        } footer: {
            if sources.isEmpty {
                Text("Сайт с комиксами, описанный правилами в JSON: где список серий, главы и картинки страниц. Формат — в docs/RULE-SOURCES.md. Файл .mbookrules добавляется, если его открыть.")
            }
        }
        .task(id: "\(reloadToken)|\(RuleImportCenter.shared.revision)|\(updates?.ruleRevision ?? 0)") { await reload() }
        .confirmationDialog(
            String(localized: "Есть обновление правил «\(updating?.title ?? "")»"),
            isPresented: Binding(get: { updating != nil }, set: { if !$0 { updating = nil } }),
            titleVisibility: .visible, presenting: updating
        ) { source in
            Button("Применить новые правила", role: .destructive) {
                Task {
                    try? await updates?.acceptRuleUpdate(forSource: source.id)
                    await reload()
                }
            }
            Button("Оставить мои") { Task { await updates?.declineRuleUpdate(forSource: source.id) } }
            Button("Отмена", role: .cancel) {}
        } message: { _ in
            Text("Вы правили эти правила, а в наборе вышла новая версия. Если применить её, ваши правки пропадут.")
        }
    }

    private func row(_ source: RuleSource) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "photo.stack")
                .font(.title3)
                .foregroundStyle(Color.accentColor)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(source.title).foregroundStyle(.primary)
                Text(source.baseURL.host() ?? source.baseURL.absoluteString)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let updates {
                    status(source, updates: updates)
                }
            }
        }
    }

    /// «Похоже, сломался с…», «есть обновление правил».
    @ViewBuilder
    private func status(_ source: RuleSource, updates: UpdateCenter) -> some View {
        if updates.pendingRuleUpdate(forSource: source.id) != nil {
            Button { updating = source } label: {
                Label("Есть обновление правил", systemImage: "arrow.down.circle")
                    .font(.caption)
            }
            .buttonStyle(.borderless)
        }
        if let health = updates.ruleHealth[source.id], health.isBroken {
            VStack(alignment: .leading, spacing: 4) {
                Label(
                    String(localized: "Похоже, сломался с \((health.failingSince ?? Date()).formatted(date: .abbreviated, time: .omitted))"),
                    systemImage: "exclamationmark.triangle.fill"
                )
                .font(.caption.weight(.medium))
                .foregroundStyle(.orange)
                if let error = health.lastError {
                    Text(error).font(.caption2).foregroundStyle(.secondary).lineLimit(3)
                }
                HStack {
                    if checking.contains(source.id) {
                        ProgressView().controlSize(.small)
                    } else {
                        Button("Проверить сейчас") { Task { await check(source) } }
                    }
                    if let subscription = updates.ruleSubscription(forSource: source.id) {
                        Button("Обновить правила") {
                            Task {
                                await updates.refreshRuleSubscriptions(only: subscription.id)
                                await reload()
                            }
                        }
                    }
                }
                .font(.caption)
                .buttonStyle(.borderless)
            }
            .padding(.top, 2)
        }
    }

    private func subscriptionRow(_ subscription: RuleSubscription, updates: UpdateCenter) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "arrow.triangle.2.circlepath")
                .font(.title3)
                .foregroundStyle(.secondary)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(subscription.title)
                Text(subscription.url.host() ?? subscription.url.absoluteString)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let error = subscription.lastError {
                    Text(error).font(.caption2).foregroundStyle(.orange).lineLimit(2)
                } else if let checked = subscription.checkedAt {
                    Text("Набор правил, проверен \(checked.formatted(.relative(presentation: .named)))")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .swipeActions {
            Button(role: .destructive) {
                Task { await updates.unsubscribeFromRules(subscription.id) }
            } label: { Label("Отписаться", systemImage: "bell.slash") }
            Button {
                Task {
                    await updates.refreshRuleSubscriptions(only: subscription.id)
                    await reload()
                }
            } label: { Label("Обновить", systemImage: "arrow.clockwise") }
        }
        .contextMenu {
            Button {
                Task {
                    await updates.refreshRuleSubscriptions(only: subscription.id)
                    await reload()
                }
            } label: { Label("Обновить правила", systemImage: "arrow.clockwise") }
            Button(role: .destructive) {
                Task { await updates.unsubscribeFromRules(subscription.id) }
            } label: { Label("Отписаться — источники останутся", systemImage: "bell.slash") }
        }
    }

    private func check(_ source: RuleSource) async {
        guard let updates else { return }
        checking.insert(source.id)
        await updates.checkHealth(source)
        checking.remove(source.id)
    }

    private func delete(_ source: RuleSource) async {
        try? await store.delete(id: source.id)
        await updates?.resetHealth(source.id)
        await reload()
    }

    private func reload() async {
        sources = await store.sources().sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }
}

// MARK: - Правка правил

/// Правила текстом: вставить из буфера, взять из файла или поправить руками.
/// Сохраняются только правила, которые разбираются целиком.
struct RuleSourceEditor: View {
    let target: RuleSourcesSection.EditTarget
    let store: RuleSourceStore
    let onSave: () -> Void

    @State private var text = ""
    @State private var error: String?
    @State private var isPicking = false
    @State private var didFill = false
    @Environment(UpdateCenter.self) private var updates: UpdateCenter?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextEditor(text: $text)
                        .font(.system(.footnote, design: .monospaced))
                        .autocorrectionDisabled()
                        .urlKeyboard()
                        .frame(minHeight: 320)
                } header: {
                    Text("Правила (JSON)")
                } footer: {
                    Text("Правила хранятся только на этом устройстве.")
                }
                Section {
                    PasteButton(payloadType: String.self) { strings in
                        guard let pasted = strings.first else { return }
                        Task { @MainActor in text = pasted }
                    }
                    Button {
                        isPicking = true
                    } label: {
                        Label("Из файла", systemImage: "doc")
                    }
                }
                if let error {
                    Section { Text(error).foregroundStyle(.red).font(.footnote) }
                }
            }
            .navigationTitle(isNew ? String(localized: "Новый источник") : String(localized: "Правила источника"))
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Отмена") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Сохранить") { Task { await save() } }
                        .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .fileImporter(isPresented: $isPicking, allowedContentTypes: [.json, .plainText]) { result in
                guard case .success(let url) = result else { return }
                let access = url.startAccessingSecurityScopedResource()
                defer { if access { url.stopAccessingSecurityScopedResource() } }
                if let data = try? Data(contentsOf: url) {
                    text = String(decoding: data, as: UTF8.self)
                } else {
                    error = String(localized: "Не удалось прочитать файл.")
                }
            }
            .onAppear(perform: fill)
        }
    }

    private var isNew: Bool {
        if case .new = target { return true }
        return false
    }

    private func fill() {
        guard !didFill else { return }
        didFill = true
        if case .existing(let source) = target { text = source.prettyJSON }
    }

    private func save() async {
        error = nil
        do {
            // Кавычки-«ёлочки» и типографские от автозамены ломают JSON.
            let cleaned = text
                .replacingOccurrences(of: "\u{201C}", with: "\"").replacingOccurrences(of: "\u{201D}", with: "\"")
            let source = try RuleSource.decode(Data(cleaned.utf8))
            try source.validate()
            // Правка с другим id — это переименование, а не второй источник.
            if case .existing(let old) = target, old.id != source.id { try await store.delete(id: old.id) }
            try await store.save(source)
            // Поправленные правила — счёт неудач заново.
            await updates?.resetHealth(source.id)
            onSave()
        } catch {
            self.error = RuleSource.describe(error)
        }
    }
}

// MARK: - Ошибка и проверка «не робот»

/// «Не загрузилось» с повтором; если сайт показал проверку «не робот» — ещё и
/// кнопка пройти её.
struct RuleSourceErrorView: View {
    let message: String
    let checkURL: URL?
    let retry: () -> Void
    let check: (URL) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Не загрузилось", systemImage: "exclamationmark.triangle").font(.headline)
            Text(message).font(.footnote).foregroundStyle(.secondary)
            HStack {
                if let checkURL {
                    Button("Пройти проверку") { check(checkURL) }
                        .buttonStyle(.borderedProminent)
                }
                Button("Повторить", action: retry)
                    .buttonStyle(.bordered)
            }
        }
        .padding(.vertical, 4)
    }
}


// MARK: - Лента и поиск

struct RuleSourceView: View {
    let route: RuleSourceRoute

    @State private var entries: [RuleSourceEntry] = []
    @State private var next: URL?
    @State private var page = 1
    @State private var isAtEnd = false
    @State private var isLoading = false
    @State private var error: String?
    @State private var checkURL: URL?
    @State private var checking: BrowserCheckTarget?
    @State private var query = ""
    /// Раздел, выбранный в меню разделов.
    @State private var openedSection: RuleSourceRoute?
    /// Подразделы этого раздела, ещё не выбранные (ADR-128).
    @State private var filterGroups: [RuleSourceFilterGroup] = []
    @Environment(\.catalogNavigation) private var navigation
    /// Запрос, по которому показаны результаты: поле может уже быть другим.
    @State private var shownQuery = ""

    private var session: RuleSourceSession { route.session }
    private var rules: RuleSource { session.source }
    private var isSearch: Bool { !shownQuery.isEmpty }
    private var section: SectionRules? { route.section }
    /// Разделы — на главной источника, не в самом разделе и не в выдаче поиска.
    private var sections: [SectionRules] { section == nil ? rules.sections ?? [] : [] }
    /// Есть что показать без запроса: раздел или лента.
    private var hasFeed: Bool { section != nil || rules.latest != nil }

    var body: some View {
        List {
            if !sections.isEmpty, !isSearch {
                sectionChips
            }
            if let section, !filterGroups.isEmpty, !isSearch {
                Section("Подразделы") {
                    ForEach(filterGroups) { group in
                        NavigationLink(value: RuleFilterRoute(session: session, section: section, group: group)) {
                            LabeledContent(group.title, value: String(group.values.count))
                        }
                    }
                }
            }
            if entries.isEmpty, !isLoading {
                Section {
                    if let error {
                        RuleSourceErrorView(message: error, checkURL: checkURL) {
                            Task { await load(reset: true) }
                        } check: { checking = BrowserCheckTarget(url: $0) }
                    } else if !hasFeed, !isSearch {
                        Text(rules.search == nil
                             ? String(localized: "В правилах нет ни ленты (latest), ни поиска (search).")
                             : String(localized: "Введите запрос — ленты в правилах источника нет."))
                            .foregroundStyle(.secondary)
                    } else {
                        Text("Ничего не нашлось.").foregroundStyle(.secondary)
                    }
                }
            }
            ForEach(entries) { entry in
                NavigationLink(value: RuleSeriesRoute(session: session, entry: entry)) {
                    HStack(spacing: 12) {
                        RuleCoverImage(url: entry.cover, referer: entry.url, client: session.client)
                            .frame(width: 48, height: 68)
                        Text(entry.title)
                            .lineLimit(3)
                    }
                }
                .onAppear {
                    if entry == entries.last { Task { await loadMore() } }
                }
            }
            if isLoading {
                HStack { Spacer(); ProgressView(); Spacer() }
                    .listRowSeparator(.hidden)
            } else if let error, !entries.isEmpty {
                Button {
                    if let checkURL {
                        checking = BrowserCheckTarget(url: checkURL)
                    } else {
                        Task { await loadMore() }
                    }
                } label: {
                    Label(error, systemImage: checkURL == nil ? "arrow.clockwise" : "checkmark.shield").font(.footnote)
                }
            }
        }
        .navigationTitle(section?.title ?? rules.title)
        .inlineNavigationTitle()
        .navigationDestination(item: $openedSection) { route in
            RuleSourceView(route: route)
        }
        .toolbar {
            if sections.count > 1 {
                ToolbarItem(placement: .primaryAction) { sectionMenu }
            }
        }
        .searchable(text: $query, placement: .alwaysVisible, prompt: Text("Поиск по источнику"))
        .onSubmit(of: .search) {
            guard rules.search != nil else {
                error = RuleSourceClient.Failure.notSupported("search").localizedDescription
                return
            }
            shownQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
            Task { await load(reset: true) }
        }
        .onChange(of: query) { _, value in
            // Очистили поле — обратно к ленте.
            if value.isEmpty, !shownQuery.isEmpty {
                shownQuery = ""
                Task { await load(reset: true) }
            }
        }
        .refreshable { await load(reset: true) }
        .task {
            guard entries.isEmpty else { return }
            await RuleSourceBrowserSession.restore(session)
            await load(reset: true)
            await loadFilters()
        }
        .sheet(item: $checking) { target in
            RuleSourceCheckView(session: session, start: target.url) {
                Task {
                    if entries.isEmpty { await load(reset: true) } else { await loadMore() }
                }
            }
        }
    }

    private func load(reset: Bool) async {
        if reset {
            entries = []
            next = nil
            page = 1
            isAtEnd = false
        }
        error = nil
        checkURL = nil
        guard isSearch || hasFeed else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            let page = page
            let result = try await session.run { try await fetchPage(page) }
            append(result)
        } catch {
            self.error = error.localizedDescription
            showCheck(for: error)
        }
    }

    /// Следующая страница: по ссылке «дальше», а без неё — по номеру, пока
    /// приходит новое.
    private func loadMore() async {
        guard !isLoading, !isAtEnd, !entries.isEmpty else { return }
        isLoading = true
        error = nil
        checkURL = nil
        defer { isLoading = false }
        do {
            let result: (entries: [RuleSourceEntry], next: URL?)
            if let next {
                result = try await session.run {
                    if !isSearch, let section {
                        try await session.client.list(at: next, section: section)
                    } else {
                        try await session.client.list(at: next, search: isSearch)
                    }
                }
            } else {
                page += 1
                let page = page
                result = try await session.run { try await fetchPage(page) }
            }
            append(result)
        } catch {
            self.error = error.localizedDescription
            showCheck(for: error)
        }
    }

    /// Подразделы раздела — без тех групп, что уже выбраны. Не нашлись — их просто нет.
    private func loadFilters() async {
        guard let section, section.acceptsFilter, rules.filters != nil else { return }
        let applied = Set(section.appliedFilters ?? [])
        let groups = (try? await session.run { try await session.client.filters(for: section) }) ?? []
        filterGroups = groups.filter { !applied.contains($0.title) }
    }

    /// Страница по номеру: выдача поиска, раздел или лента.
    private func fetchPage(_ page: Int) async throws -> (entries: [RuleSourceEntry], next: URL?) {
        if isSearch { return try await session.client.search(shownQuery, page: page) }
        if let section { return try await session.client.section(section, page: page) }
        return try await session.client.latest(page: page)
    }

    /// Разделы каталога сайта капсулами над лентой.
    private var sectionChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(sections) { section in
                    NavigationLink(value: RuleSourceRoute(session: session, section: section)) {
                        Text(section.title)
                            .font(.subheadline.weight(.medium))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(Color.accentColor.opacity(0.12), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 4)
        }
        .listRowInsets(EdgeInsets())
        .listRowSeparator(.hidden)
    }

    /// Все разделы по группам правил — когда капсул много и листать их неудобно.
    private var sectionMenu: some View {
        Menu {
            // Ссылки навигации в меню панели срабатывают не везде — открываем кнопкой.
            ForEach(sectionGroups, id: \.title) { group in
                if group.title.isEmpty {
                    sectionButtons(group.sections)
                } else {
                    Section(group.title) { sectionButtons(group.sections) }
                }
            }
        } label: {
            Label("Разделы", systemImage: "square.grid.2x2")
        }
        .help("Разделы каталога сайта")
    }

    private func sectionButtons(_ sections: [SectionRules]) -> some View {
        ForEach(sections) { section in
            Button(section.title) {
                let route = RuleSourceRoute(session: session, section: section)
                if let navigation { navigation.pushSource(route) } else { openedSection = route }
            }
        }
    }

    /// Группы в порядке первого появления; без группы — первым блоком без заголовка.
    private var sectionGroups: [(title: String, sections: [SectionRules])] {
        var groups: [(title: String, sections: [SectionRules])] = []
        for section in sections {
            let title = section.group ?? ""
            if let index = groups.firstIndex(where: { $0.title == title }) {
                groups[index].sections.append(section)
            } else {
                groups.append((title, [section]))
            }
        }
        return groups
    }

    /// Проверку не прошёл невидимый браузер — сайт просит человека: окно
    /// открывается само, без кнопки.
    private func showCheck(for error: Error) {
        checkURL = siteCheckURL(error)
        if let checkURL, checking == nil { checking = BrowserCheckTarget(url: checkURL) }
    }

    private func append(_ result: (entries: [RuleSourceEntry], next: URL?)) {
        let known = Set(entries.map(\.url))
        let fresh = result.entries.filter { !known.contains($0.url) }
        entries += fresh
        next = result.next
        let listRules = isSearch ? rules.search : section.flatMap(rules.listRules(for:)) ?? rules.latest
        // Без ссылки «дальше» в правилах идём по номерам, пока приходит новое.
        if fresh.isEmpty || (listRules?.next != nil && result.next == nil) { isAtEnd = true }
    }
}

// MARK: - Серия

struct RuleSeriesView: View {
    let route: RuleSeriesRoute
    let downloads: DownloadCenter

    @State private var series: RuleSourceSeries?
    @State private var error: String?
    @State private var reading: ChapterReading?
    @State private var opening: URL?
    @State private var openError: String?
    @State private var checkURL: URL?
    @State private var checking: BrowserCheckTarget?
    @State private var lastRead: URL?
    @State private var isDescriptionExpanded = false
    @State private var confirmsAll = false
    @State private var reads = ChapterReadCenter.shared
    /// Главы этой серии, которые уже лежат на полке (ADR-115).
    @State private var onShelf: Set<URL> = []
    /// Выбор глав: по одной или диапазоном «с № по №» (ADR-115).
    @State private var isSelecting = false
    @State private var selected: Set<URL> = []
    @State private var choosingRange = false
    @Environment(UpdateCenter.self) private var updates: UpdateCenter?

    struct ChapterReading: Identifiable {
        var id: URL { chapter.url }
        let chapter: RuleSourceChapter
        let images: [URL]
        let next: RuleSourceChapter?
        /// Серия — по её адресу помнятся настройки просмотра (лента у манхвы, ADR-076).
        var series: String?
    }

    private var session: RuleSourceSession { route.session }
    private var lastReadKey: String { "rule-source.last-chapter." + route.entry.url.absoluteString }
    /// Источник в отметках прочитанного (ADR-075).
    private var readSource: String { ChapterReadMarks.ruleSource(session.source.id) }

    /// «Продолжить»: по отметкам прочитанного, а у серий, читанных до них, —
    /// последняя открытая глава.
    private func continuation(_ series: RuleSourceSeries) -> (chapter: RuleSourceChapter, page: Int)? {
        if let found = reads.continuation(source: readSource, chapters: series.chapters.map(\.url.absoluteString)) {
            return (series.chapters[found.index], found.page)
        }
        guard reads.marks(source: readSource).isEmpty, let lastRead,
              let chapter = series.chapters.first(where: { $0.url == lastRead }) else { return nil }
        return (chapter, 0)
    }

    var body: some View {
        List {
            if let series {
                header(series)
                Section {
                    if let next = continuation(series) {
                        Button {
                            Task { await open(next.chapter, in: series) }
                        } label: {
                            Label(
                                next.page > 0
                                    ? String(localized: "Продолжить: \(next.chapter.title), стр. \(next.page + 1)")
                                    : String(localized: "Продолжить: \(next.chapter.title)"),
                                systemImage: "book"
                            )
                        }
                    }
                    ForEach(Array(series.chapters.enumerated()), id: \.element.id) { position, chapter in
                        Button {
                            if isSelecting {
                                if selected.contains(chapter.url) { selected.remove(chapter.url) } else { selected.insert(chapter.url) }
                            } else {
                                Task { await open(chapter, in: series) }
                            }
                        } label: {
                            HStack {
                                let mark = reads.mark(source: readSource, chapter: chapter.url.absoluteString)
                                if isSelecting {
                                    Image(systemName: selected.contains(chapter.url) ? "checkmark.circle.fill" : "circle")
                                        .foregroundStyle(selected.contains(chapter.url) ? Color.accentColor : .secondary)
                                        .font(.title3)
                                    // Номер — тот, что получит выпуск на полке, и тот, по которому выбирается диапазон.
                                    Text("\(position + 1)")
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                        .frame(minWidth: 28, alignment: .trailing)
                                }
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(chapter.title)
                                        .foregroundStyle(mark?.finished == true ? .secondary : .primary)
                                    if let mark, mark.isStarted {
                                        Text("стр. \(mark.page + 1) из \(mark.pageCount)")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                Spacer()
                                if mark?.finished == true {
                                    Image(systemName: "checkmark").foregroundStyle(.secondary)
                                        .accessibilityLabel("Прочитана")
                                }
                                if let state = downloads.chapterState(for: chapter.url) {
                                    RuleChapterDownloadMark(state: state)
                                } else if onShelf.contains(chapter.url) {
                                    Image(systemName: "books.vertical").foregroundStyle(.secondary)
                                        .accessibilityLabel("На полке")
                                }
                                if opening == chapter.url {
                                    ProgressView()
                                } else if chapter.url == lastRead {
                                    Image(systemName: "bookmark.fill").foregroundStyle(Color.accentColor)
                                        .accessibilityLabel("Последняя открытая")
                                }
                            }
                            .contentShape(Rectangle())
                            // Глава ещё догружается — строка полупрозрачная, как выпуск на полке.
                            .opacity(downloads.chapterState(for: chapter.url)?.isActive == true ? 0.5 : 1)
                        }
                        .buttonStyle(.plain)
                        .disabled(opening != nil)
                        .accessibilityAddTraits(isSelecting && selected.contains(chapter.url) ? .isSelected : [])
                        .contextMenu {
                            Button { toShelf([chapter], of: series) } label: {
                                Label("На полку", systemImage: "arrow.down.to.line")
                            }
                            if reads.mark(source: readSource, chapter: chapter.url.absoluteString)?.finished == true {
                                Button {
                                    Task { await reads.setFinished(false, source: readSource, chapter: chapter.url.absoluteString) }
                                } label: { Label("Отметить непрочитанной", systemImage: "circle") }
                            } else {
                                Button {
                                    Task { await reads.setFinished(true, source: readSource, chapter: chapter.url.absoluteString) }
                                } label: { Label("Отметить прочитанной", systemImage: "checkmark.circle") }
                            }
                        }
                        .swipeActions(edge: .leading) {
                            Button { toShelf([chapter], of: series) } label: {
                                Label("На полку", systemImage: "arrow.down.to.line")
                            }
                            .tint(.accentColor)
                        }
                    }
                } header: {
                    if isSelecting {
                        Text("Выбрано: \(selected.count) из \(series.chapters.count)")
                    } else {
                        Text("Главы: \(series.chapters.count)")
                    }
                } footer: {
                    if let summary = shelfSummary(series) {
                        Text(summary)
                    }
                }
            } else if let error {
                Section {
                    RuleSourceErrorView(message: error, checkURL: checkURL) {
                        Task { await load() }
                    } check: { checking = BrowserCheckTarget(url: $0) }
                }
            } else {
                HStack { Spacer(); ProgressView(); Spacer() }
                    .listRowSeparator(.hidden)
            }
        }
        .navigationTitle(series?.title ?? route.entry.title)
        .inlineNavigationTitle()
        .toolbar {
            if let series, let updates {
                ToolbarItem(placement: .primaryAction) {
                    RuleSeriesBell(source: session.source, series: series, updates: updates)
                }
            }
            if let series, !series.chapters.isEmpty {
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button { confirmsAll = true } label: {
                            Label("Все главы на полку (\(series.chapters.count))", systemImage: "square.and.arrow.down.on.square")
                        }
                        let absent = missing(series)
                        if !absent.isEmpty, absent.count < series.chapters.count {
                            Button { toShelf(absent, of: series) } label: {
                                Label("Недостающие на полку (\(absent.count))", systemImage: "square.and.arrow.down.badge.checkmark")
                            }
                        }
                        Button {
                            isSelecting = true
                            choosingRange = true
                        } label: {
                            Label("Главы с № по №…", systemImage: "number")
                        }
                        Button {
                            isSelecting = true
                        } label: {
                            Label("Выбрать главы", systemImage: "checkmark.circle")
                        }
                        if let unread = unread(series), !unread.isEmpty, unread.count < series.chapters.count {
                            Button { toShelf(unread, of: series) } label: {
                                Label("Непрочитанные на полку (\(unread.count))", systemImage: "arrow.down.to.line")
                            }
                        }
                        if isDownloading(series) {
                            Button(role: .destructive) { downloads.cancelChapters(series: series.url) } label: {
                                Label("Остановить", systemImage: "stop.circle")
                            }
                        }
                    } label: {
                        Image(systemName: isDownloading(series) ? "arrow.down.circle.dotted" : "arrow.down.circle")
                    }
                    .accessibilityLabel("На полку")
                }
            }
        }
        .confirmationDialog(
            String(localized: "Скачать \(series?.chapters.count ?? 0) глав на полку?"),
            isPresented: $confirmsAll, titleVisibility: .visible
        ) {
            Button("Скачать все") { if let series { toShelf(series.chapters, of: series) } }
        } message: {
            Text("Главы скачаются по одной, каждая ляжет на полку отдельным выпуском серии. Уже скачанные пропускаются.")
        }
        .safeAreaInset(edge: .bottom) {
            if isSelecting, let series { selectionBar(series) }
        }
        .sheet(isPresented: $choosingRange) {
            if let series {
                IssueRangeSheet(
                    numbers: series.chapters.indices.map { Double($0 + 1) },
                    skippable: series.chapters.map { onShelf.contains($0.url) },
                    skipTitle: "Пропустить те, что уже на полке"
                ) { range, skipOnShelf in
                    selected = Set(series.chapters.enumerated()
                        .filter { range.contains(Double($0.offset + 1)) && !(skipOnShelf && onShelf.contains($0.element.url)) }
                        .map(\.element.url))
                }
            }
        }
        // Скачали главу — она на полке: значок и «Недостающие» сразу верные.
        .onChange(of: downloads.importedCount) { Task { await loadShelf() } }
        .refreshable { await load() }
        .task { if series == nil { await load() } }
        .alert("Глава не открылась", isPresented: Binding(get: { openError != nil }, set: { if !$0 { openError = nil } })) {
            if let checkURL {
                Button("Пройти проверку") { checking = BrowserCheckTarget(url: checkURL) }
            }
            Button("OK", role: .cancel) {}
        } message: {
            Text(openError ?? "")
        }
        .comicReader(item: $reading) { reading in
            RuleChapterReader(reading: reading, client: session.client, source: readSource) { next in
                guard let series else { return }
                Task { await open(next, in: series) }
            }
            // Следующая глава — новая модель страниц, а не старая с чужим кэшем.
            .id(reading.id)
        }
        .sheet(item: $checking) { target in
            RuleSourceCheckView(session: session, start: target.url) {
                if series == nil { Task { await load() } }
            }
        }
    }

    private func header(_ series: RuleSourceSeries) -> some View {
        Section {
            HStack(alignment: .top, spacing: 14) {
                RuleCoverImage(url: series.cover ?? route.entry.cover, referer: series.url, client: session.client)
                    .frame(width: 96, height: 136)
                VStack(alignment: .leading, spacing: 6) {
                    Text(series.title).font(.headline)
                    if !series.authors.isEmpty {
                        Text(series.authors.joined(separator: ", "))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    Link(destination: series.url) {
                        Label(series.url.host() ?? "", systemImage: "safari").font(.caption)
                    }
                }
            }
            if let description = series.description {
                Text(description)
                    .font(.footnote)
                    .lineLimit(isDescriptionExpanded ? nil : 5)
                    .onTapGesture { withAnimation { isDescriptionExpanded.toggle() } }
            }
        }
    }

    /// Панель выбора: диапазон, всё или ничего, выбранное — на полку.
    private func selectionBar(_ series: RuleSourceSeries) -> some View {
        HStack(spacing: 12) {
            Button("Готово") {
                isSelecting = false
                selected = []
            }
            Menu {
                Button("С № по №…", systemImage: "number") { choosingRange = true }
                Button("Все", systemImage: "checkmark.circle") { selected = Set(series.chapters.map(\.url)) }
                Button("Которых нет на полке", systemImage: "square.and.arrow.down.badge.checkmark") {
                    selected = Set(missing(series).map(\.url))
                }
                Button("Снять выбор", systemImage: "circle") { selected = [] }
            } label: {
                Label("Выбрать", systemImage: "checklist")
            }
            Spacer()
            Button {
                toShelf(series.chapters.filter { selected.contains($0.url) }, of: series)
                isSelecting = false
                selected = []
            } label: {
                Label("На полку (\(selected.count))", systemImage: "arrow.down.to.line")
            }
            .buttonStyle(.borderedProminent)
            .disabled(selected.isEmpty)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.bar)
    }

    /// Главы, которых нет на полке и которые не стоят в очереди.
    private func missing(_ series: RuleSourceSeries) -> [RuleSourceChapter] {
        series.chapters.filter { chapter in
            guard !onShelf.contains(chapter.url) else { return false }
            switch downloads.chapterState(for: chapter.url) {
            case nil, .failed?: return true
            default: return false
            }
        }
    }

    /// Какие главы этой серии уже на полке — по записи главы у выпуска (ADR-115).
    private func loadShelf() async {
        guard let url = series?.url ?? Optional(route.entry.url) else { return }
        onShelf = Set(await downloads.store.books().compactMap { record in
            record.seriesOrigin.flatMap { $0.series == url ? $0.chapter : nil }
        })
    }

    /// Главы — в общую очередь загрузок: скачиваются, даже если уйти с карточки.
    /// Номер выпуска — место главы в серии.
    private func toShelf(_ chapters: [RuleSourceChapter], of series: RuleSourceSeries) {
        downloads.enqueueChapters(chapters.compactMap { chapter in
            series.chapters.firstIndex(of: chapter).map { (chapter, $0 + 1) }
        }, series: series, client: session.client)
    }

    /// Главы с той, с которой продолжать, кроме отмеченных прочитанными.
    private func unread(_ series: RuleSourceSeries) -> [RuleSourceChapter]? {
        guard let start = continuation(series), let index = series.chapters.firstIndex(of: start.chapter) else { return nil }
        return series.chapters[index...].filter {
            reads.mark(source: readSource, chapter: $0.url.absoluteString)?.finished != true
        }
    }

    private func isDownloading(_ series: RuleSourceSeries) -> Bool {
        series.chapters.contains { downloads.chapterState(for: $0.url)?.isActive == true }
    }

    /// «На полке: 3 из 22» — по главам этой серии, которые ставили в очередь.
    private func shelfSummary(_ series: RuleSourceSeries) -> String? {
        let states = series.chapters.compactMap { downloads.chapterState(for: $0.url) }
        guard !states.isEmpty else { return nil }
        let done = states.filter { if case .done = $0 { true } else { false } }.count
        let failed = states.filter { if case .failed = $0 { true } else { false } }.count
        var text = String(localized: "На полке: \(done) из \(states.count)")
        if failed > 0 { text += String(localized: ", не вышло: \(failed)") }
        return text
    }

    private func load() async {
        error = nil
        checkURL = nil
        lastRead = UserDefaults.standard.url(forKey: lastReadKey)
        await reads.load(source: readSource)
        do {
            let loaded = try await session.run { try await session.client.series(route.entry.url) }
            series = loaded
            await loadShelf()
            // Серию открыли — новые главы колокольчика просмотрены.
            if let updates, let subscription = updates.seriesSubscription(source: session.source.id, series: loaded.url) {
                await updates.markSeen(series: subscription.id, chapters: loaded.chapters)
            }
        } catch {
            self.error = error.localizedDescription
            checkURL = siteCheckURL(error)
            if let checkURL, checking == nil { checking = BrowserCheckTarget(url: checkURL) }
        }
    }

    private func open(_ chapter: RuleSourceChapter, in series: RuleSourceSeries) async {
        guard opening == nil else { return }
        opening = chapter.url
        checkURL = nil
        defer { opening = nil }
        do {
            let images = try await session.run { try await session.client.pages(of: chapter.url) }
            let index = series.chapters.firstIndex(of: chapter)
            let next = index.flatMap { $0 + 1 < series.chapters.count ? series.chapters[$0 + 1] : nil }
            UserDefaults.standard.set(chapter.url, forKey: lastReadKey)
            lastRead = chapter.url
            reading = ChapterReading(chapter: chapter, images: images, next: next, series: series.url.absoluteString)
        } catch {
            checkURL = siteCheckURL(error)
            // Проверка, которую не прошёл невидимый браузер, — сразу окно, без алерта.
            if let checkURL {
                checking = BrowserCheckTarget(url: checkURL)
            } else {
                openError = error.localizedDescription
            }
        }
    }
}

// MARK: - Диапазон

/// «С № по №» (ADR-115): у глав источника номер — место главы в серии (тот же получит выпуск
/// на полке), у выпусков на полке — номер в серии.
public struct IssueRangeSheet: View {
    let numbers: [Double]
    /// Что можно пропустить («уже на полке», «прочитан») — по порядку `numbers`; nil — нечего.
    let skippable: [Bool]?
    let skipTitle: LocalizedStringKey
    let choose: (IssueRange, _ skip: Bool) -> Void

    @State private var from = 1
    @State private var to = 1
    @State private var text = ""
    @State private var skip = true
    @Environment(\.dismiss) private var dismiss

    public init(numbers: [Double], skippable: [Bool]? = nil, skipTitle: LocalizedStringKey = "",
                choose: @escaping (IssueRange, _ skip: Bool) -> Void) {
        self.numbers = numbers
        self.skippable = skippable
        self.skipTitle = skipTitle
        self.choose = choose
    }

    private var low: Int { Int((numbers.min() ?? 1).rounded(.down)) }
    private var high: Int { max(low, Int((numbers.max() ?? 1).rounded(.up))) }

    private var range: IssueRange? {
        let typed = text.trimmingCharacters(in: .whitespaces)
        return typed.isEmpty ? IssueRange(from: Double(from), to: Double(to)) : IssueRange(typed)
    }

    private var chosen: Int {
        guard let range else { return 0 }
        return numbers.indices.filter { range.contains(numbers[$0]) && !(skip && skippable?[$0] == true) }.count
    }

    public var body: some View {
        NavigationStack {
            Form {
                Section {
                    Stepper("С № \(from)", value: $from, in: low...high)
                    Stepper("По № \(to)", value: $to, in: low...high)
                } footer: {
                    Text("Номера от \(low) до \(high)")
                }
                Section {
                    TextField("Например, 1-10 или 1, 3, 7-9", text: $text)
                        #if os(iOS)
                        .keyboardType(.numbersAndPunctuation)
                        #endif
                } header: {
                    Text("Или списком")
                } footer: {
                    if !text.trimmingCharacters(in: .whitespaces).isEmpty, range == nil {
                        Text("Не разобрать: номера через запятую, промежутки через дефис.")
                            .foregroundStyle(.red)
                    }
                }
                if skippable?.contains(true) == true {
                    Toggle(skipTitle, isOn: $skip)
                }
            }
            .navigationTitle("С № по №")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Отменить") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Выбрать \(chosen)") {
                        if let range { choose(range, skip) }
                        dismiss()
                    }
                    .disabled(chosen == 0)
                }
            }
            .onAppear {
                from = low
                to = high
            }
        }
        .presentationDetents([.medium, .large])
    }
}

/// Карточка серии источника для выпусков на полке (ADR-115): «Главы на сайте» на экране
/// серии — увидеть, чего не хватает, и дозагрузить, в том числе диапазоном.
public struct RuleSeriesOriginView: View {
    let origin: SeriesOrigin
    let title: String
    let downloads: DownloadCenter

    @State private var route: RuleSeriesRoute?
    @State private var isMissing = false

    public init(origin: SeriesOrigin, title: String, downloads: DownloadCenter) {
        self.origin = origin
        self.title = title
        self.downloads = downloads
    }

    public var body: some View {
        Group {
            if let route {
                RuleSeriesView(route: route, downloads: downloads)
            } else if isMissing {
                ContentUnavailableView(
                    "Источника больше нет",
                    systemImage: "questionmark.folder",
                    description: Text("Правила источника, с которого качали главы, удалены. Добавьте их снова в «Каталогах».")
                )
            } else {
                ProgressView()
            }
        }
        .task {
            let store = RuleSourceStore.shared(root: downloads.catalogStore.root)
            if let source = await store.source(id: origin.source) {
                route = RuleSeriesRoute(session: RuleSourceSession(source: source), entry: RuleSourceEntry(title: title, url: origin.series))
            } else {
                isMissing = true
            }
        }
    }
}

// MARK: - Колокольчик

/// Следить за новыми главами серии (ADR-075): уведомление в фоне, «+N» в списке
/// подписок и над полкой; по желанию — новые главы сразу на полку по Wi-Fi.
struct RuleSeriesBell: View {
    let source: RuleSource
    let series: RuleSourceSeries
    let updates: UpdateCenter

    var body: some View {
        if let subscription = updates.seriesSubscription(source: source.id, series: series.url) {
            Menu {
                Toggle(isOn: Binding(
                    get: { subscription.autoDownload },
                    set: { on in Task { await updates.setAutoDownload(on, series: subscription.id) } }
                )) {
                    Label("Новые главы — на полку по Wi-Fi", systemImage: "wifi")
                }
                Button(role: .destructive) {
                    Task { await updates.unsubscribeSeries(subscription.id) }
                } label: {
                    Label("Не следить за серией", systemImage: "bell.slash")
                }
            } label: {
                Image(systemName: "bell.fill")
            }
            .accessibilityLabel("Подписка на серию")
            .help("Вы следите за новыми главами")
        } else {
            Button {
                Task { await updates.subscribe(source: source, series: series) }
            } label: {
                Image(systemName: "bell")
            }
            .accessibilityLabel("Следить за новыми главами")
            .help("Следить за новыми главами")
        }
    }
}

// MARK: - На полку

/// Значок главы в очереди на полку.
struct RuleChapterDownloadMark: View {
    let state: DownloadCenter.State

    var body: some View {
        switch state {
        case .queued:
            Image(systemName: "clock").foregroundStyle(.secondary)
                .accessibilityLabel("В очереди")
        case .downloading(let fraction):
            ProgressView(value: fraction)
                .progressViewStyle(.circular)
                .controlSize(.small)
                .accessibilityLabel("Скачивается")
        case .importing:
            ProgressView().controlSize(.small)
                .accessibilityLabel("Кладётся на полку")
        case .done:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                .accessibilityLabel("На полке")
        case .failed(let message):
            Image(systemName: "exclamationmark.circle").foregroundStyle(.orange)
                .help(message)
                .accessibilityLabel("Не скачалось: \(message)")
        }
    }
}

/// Глава источника в общем листании комиксов, с кнопкой следующей главы.
struct RuleChapterReader: View {
    let reading: RuleSeriesView.ChapterReading
    let onNext: (RuleSourceChapter) -> Void

    @State private var model: PageStreamModel

    init(
        reading: RuleSeriesView.ChapterReading, client: RuleSourceClient, source: String,
        onNext: @escaping (RuleSourceChapter) -> Void
    ) {
        self.reading = reading
        self.onNext = onNext
        _model = State(wrappedValue: PageStreamModel(
            cache: client.pageCache(chapter: reading.chapter.url, images: reading.images),
            readKey: ChapterReadKey(source: source, chapter: reading.chapter.url.absoluteString)
        ))
    }

    var body: some View {
        ComicPagesView(model: model, title: reading.chapter.title, series: reading.series) {
            if let next = reading.next {
                Button {
                    onNext(next)
                } label: {
                    Label("Следующая глава", systemImage: "chevron.forward.2")
                }
                .help(next.title)
            }
        }
    }
}

// MARK: - Обложка

/// Обложка через клиент источника: с его Referer и cookies — у многих сайтов
/// картинки без них не отдаются.
struct RuleCoverImage: View {
    let url: URL?
    let referer: URL
    let client: RuleSourceClient

    @State private var image: CGImage?
    @Environment(\.displayScale) private var displayScale

    private static let cache = NSCache<NSURL, CGImage>()

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 4).fill(Color.platformSecondaryBackground)
            if let image {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                Image(systemName: "photo").foregroundStyle(.tertiary)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 4))
        .task(id: url) {
            guard let url else { return }
            if let cached = Self.cache.object(forKey: url as NSURL) {
                image = cached
                return
            }
            guard let data = try? await client.image(url, chapter: referer) else { return }
            let pixels = 300 * displayScale
            let decoded = await Task.detached(priority: .utility) { StreamPage.decode(data, maxPixels: pixels) }.value
            if let decoded {
                Self.cache.setObject(decoded, forKey: url as NSURL)
                image = decoded
            }
        }
    }
}

/// Значения группы подразделов с поиском по ним: жанров у сайта бывает под двести.
struct RuleFilterValuesView: View {
    let route: RuleFilterRoute
    @State private var query = ""

    private var values: [FilterValue] {
        let text = query.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return route.group.values }
        return route.group.values.filter { $0.title.localizedStandardContains(text) }
    }

    var body: some View {
        List(values) { value in
            NavigationLink(value: RuleSourceRoute(
                session: route.session, section: route.section.filtered(by: value, group: route.group.title)
            )) {
                Text(value.title)
            }
        }
        .overlay {
            if values.isEmpty { ContentUnavailableView.search(text: query) }
        }
        .navigationTitle("\(route.section.title): \(route.group.title)")
        .inlineNavigationTitle()
        .searchable(text: $query, placement: .alwaysVisible, prompt: Text("Найти в списке"))
    }
}
