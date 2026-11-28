import MBookLibrary
import MBookOPDS
import SwiftUI
import ImageIO

/// Страница каталога: разделы, книги, подгрузка следующих страниц, поиск,
/// порядок и отбор (грани), ярлыки каталога и подборки (ADR-125).
struct FeedView: View {
    let route: FeedRoute
    let downloads: DownloadCenter
    let libraryTitles: Set<String>

    @State private var feed: OPDSFeed?
    @State private var entries: [OPDSEntry] = []
    @State private var nextURL: URL?
    @State private var isLoadingMore = false
    @State private var error: String?
    @State private var query = ""
    @State private var searchRoute: FeedRoute?
    @State private var selected: OPDSEntry?
    @State private var searchError: String?
    @State private var checking: BrowserCheckTarget?
    @State private var checkTarget: URL?
    @State private var reads = ChapterReadCenter.shared
    /// Выдача с другой гранью («популярные», «на русском») — та же страница стека.
    @State private var facetURL: URL?
    @State private var isSwitchingFacet = false
    /// Переход из карточки книги: стек меняется, когда лист уже закрылся.
    @State private var pendingRoute: FeedRoute?
    @Environment(UpdateCenter.self) private var updates: UpdateCenter?
    @Environment(\.catalogNavigation) private var navigation

    /// Адрес того, что сейчас на экране: страница стека или она же с другой гранью.
    private var pageURL: URL { facetURL ?? route.url }

    /// Набранное в поле поиска — сразу отбирает уже загруженное, Ввод ищет по каталогу.
    private var filterText: String { query.trimmingCharacters(in: .whitespaces) }

    private var visibleEntries: [OPDSEntry] {
        let text = filterText
        guard !text.isEmpty else { return entries }
        return entries.filter { entry in
            entry.title.localizedStandardContains(text)
                || entry.authors.contains { $0.localizedStandardContains(text) }
        }
    }

    private var client: OPDSClient { route.session.client }
    /// Каталог в отметках прочитанного (ADR-075): выпуски OPDS-PSE — главы его серий.
    private var readSource: String { ChapterReadMarks.catalog(route.session.catalog.id) }

    /// Выпуск, с которого продолжать: последний открытый, а если он дочитан — следующий.
    private var continuation: OPDSEntry? {
        let streamed = entries.filter { $0.pageStream != nil }
        guard !streamed.isEmpty,
              let found = reads.continuation(source: readSource, chapters: streamed.compactMap { $0.pageStream?.template })
        else { return nil }
        return streamed[found.index]
    }

    var body: some View {
        Group {
            if let error, entries.isEmpty {
                ContentUnavailableView {
                    Label("Каталог не открылся", systemImage: "wifi.exclamationmark")
                } description: {
                    Text(error)
                } actions: {
                    Button("Повторить") { Task { await load() } }
                    if let url = checkTarget {
                        Button("Пройти проверку") { checking = BrowserCheckTarget(url: url) }
                    }
                }
            } else if feed == nil {
                ProgressView("Загружаю каталог…")
            } else if entries.isEmpty {
                ContentUnavailableView("Здесь пусто", systemImage: "tray",
                                       description: Text("В этом разделе каталога нет ни книг, ни подразделов."))
            } else {
                list
            }
        }
        .navigationTitle(feed?.title ?? route.title)
        .inlineNavigationTitle()
        // Поле поиска всегда на месте: если его добавлять только когда фид
        // загрузился, SwiftUI пересоздаёт экран — пропадало поле и терялись тапы.
        .searchable(text: $query, placement: .alwaysVisible,
                    prompt: feed == nil || feed?.search != nil
                        ? String(localized: "Отобрать или искать в каталоге") : String(localized: "Отобрать в разделе"))
        .onSubmit(of: .search, search)
        .alert("Поиск", isPresented: Binding(get: { searchError != nil }, set: { if !$0 { searchError = nil } })) {
            Button("Понятно", role: .cancel) {}
        } message: {
            Text(searchError ?? "")
        }
        .navigationDestination(item: $searchRoute) { route in
            FeedView(route: route, downloads: downloads, libraryTitles: libraryTitles)
        }
        .overlay {
            if isSwitchingFacet { ProgressView().padding(20).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12)) }
        }
        .sheet(item: $checking) { target in
            SiteCheckView(gate: route.session.gate, start: target.url) {
                Task { await load(isRefresh: entries.isEmpty) }
            }
        }
        .sheet(item: $selected, onDismiss: {
            if let next = pendingRoute {
                pendingRoute = nil
                open(next)
            }
        }) { entry in
            EntryDetail(entry: entry, session: route.session, downloads: downloads, isInLibrary: isInLibrary(entry)) { link in
                pendingRoute = FeedRoute(session: route.session, url: link.url, title: link.title)
                selected = nil
            }
            .presentationDetents([.medium, .large])
        }
        .toolbar {
            if let home = navigation?.home {
                ToolbarItem(placement: .primaryAction) {
                    Button("В начало каталога", systemImage: "house") { home() }
                        .help("Вернуться на первую страницу каталога")
                }
            }
            if let facets = feed?.facets, !facets.isEmpty {
                ToolbarItem(placement: .primaryAction) { facetMenu(facets) }
            }
            if let updates, feed != nil {
                ToolbarItem(placement: .primaryAction) {
                    let subscription = updates.subscription(for: pageURL)
                    Button {
                        Task {
                            if let subscription {
                                await updates.unsubscribe(subscription.id)
                            } else {
                                await updates.subscribe(catalogID: route.session.catalog.id, url: pageURL,
                                                        title: feed?.title ?? route.title, current: entries)
                            }
                        }
                    } label: {
                        Image(systemName: subscription == nil ? "bell" : "bell.fill")
                    }
                    .accessibilityLabel(subscription == nil ? String(localized: "Следить за новыми книгами") : String(localized: "Не следить"))
                    .help(subscription == nil ? String(localized: "Следить за новыми книгами в разделе") : String(localized: "Не следить за разделом"))
                }
            }
        }
        .task {
            await reads.load(source: readSource)
            if feed == nil { await load() }
        }
        .onAppear { if let updates { Task { await updates.markSeen(pageURL) } } }
        .refreshable { await load(isRefresh: true) }
    }

    private var list: some View {
        List {
            if let next = continuation, filterText.isEmpty {
                Button { selected = next } label: {
                    Label("Продолжить: \(next.title)", systemImage: "book")
                }
            }
            if let shortcuts = feed?.shortcuts, !shortcuts.isEmpty, filterText.isEmpty {
                shortcutRow(shortcuts)
            }
            if !filterText.isEmpty {
                filterHeader
            }
            ForEach(sections(visibleEntries), id: \.id) { section in
                if let group = section.group {
                    Section {
                        rows(section.entries)
                    } header: {
                        groupHeader(group)
                    }
                } else {
                    rows(section.entries)
                }
            }
            // Строка-сторож в конце: пока есть следующая страница, она её грузит.
            // Привязка к числу записей перезапускает загрузку и после обновления
            // списка — `onAppear` последней строки в этом случае не срабатывал.
            // Пока идёт отбор, сторож молчит: короткий отбор иначе выкачал бы весь каталог.
            if let nextURL, filterText.isEmpty {
                HStack { Spacer(); ProgressView(); Spacer() }
                    .listRowSeparator(.hidden)
                    .task(id: "\(nextURL.absoluteString)|\(entries.count)") { await loadMore() }
            }
        }
        .listStyle(.plain)
    }

    @ViewBuilder
    private func rows(_ entries: [OPDSEntry]) -> some View {
        ForEach(entries) { entry in
            if let target = entry.navigationURL, !entry.isBook {
                NavigationLink(value: FeedRoute(session: route.session, url: target, title: entry.title)) {
                    navigationRow(entry)
                }
            } else {
                Button { selected = entry } label: { bookRow(entry) }
                    .buttonStyle(.plain)
            }
        }
    }

    /// Подряд идущие записи одной подборки — одна секция; без подборки — без заголовка.
    private struct EntrySection {
        let id: Int
        let group: OPDSGroup?
        var entries: [OPDSEntry]
    }

    private func sections(_ entries: [OPDSEntry]) -> [EntrySection] {
        var result: [EntrySection] = []
        for entry in entries {
            if let last = result.last, last.group == entry.group {
                result[result.count - 1].entries.append(entry)
            } else {
                result.append(EntrySection(id: result.count, group: entry.group, entries: [entry]))
            }
        }
        return result
    }

    private func groupHeader(_ group: OPDSGroup) -> some View {
        HStack {
            Text(group.title)
            Spacer()
            if let more = group.moreURL {
                NavigationLink(value: FeedRoute(session: route.session, url: more, title: group.title)) {
                    Text("Все")
                }
                .font(.subheadline)
            }
        }
    }

    /// Ярлыки каталога — «Новинки», «Популярное»: лента капсул над списком.
    private func shortcutRow(_ shortcuts: [OPDSLink]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(shortcuts, id: \.url) { link in
                    NavigationLink(value: FeedRoute(session: route.session, url: link.url, title: link.title)) {
                        Label(link.title, systemImage: Self.shortcutIcon(link.rel))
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

    static func shortcutIcon(_ rel: String) -> String {
        switch rel {
        case "http://opds-spec.org/sort/new": "sparkles"
        case "http://opds-spec.org/sort/popular": "flame"
        case "http://opds-spec.org/featured": "star"
        case "http://opds-spec.org/recommended": "hand.thumbsup"
        case "http://opds-spec.org/shelf": "books.vertical"
        case "http://opds-spec.org/subscriptions": "bell"
        default: "arrow.right.circle"
        }
    }

    /// Пока набирается запрос: сколько отобрано из загруженного и поиск по всему каталогу.
    @ViewBuilder
    private var filterHeader: some View {
        if feed?.search != nil {
            Button { search() } label: {
                Label("Искать «\(filterText)» во всём каталоге", systemImage: "magnifyingglass")
            }
        }
        if nextURL != nil || visibleEntries.isEmpty {
            Text(visibleEntries.isEmpty
                 ? String(localized: "В загруженной части раздела совпадений нет.")
                 : String(localized: "Отобрано из загруженного: \(visibleEntries.count) из \(entries.count)."))
                .font(.footnote)
                .foregroundStyle(.secondary)
                .listRowSeparator(.hidden)
        }
    }

    /// Порядок и отбор: по группе граней — выбор одной, выбранная с галочкой.
    private func facetMenu(_ groups: [OPDSFacetGroup]) -> some View {
        Menu {
            ForEach(groups) { group in
                Picker(group.title, selection: Binding(
                    get: { group.active?.url },
                    set: { url in if let url { Task { await switchFacet(to: url) } } }
                )) {
                    ForEach(group.facets, id: \.url) { facet in
                        Text(facet.count.map { "\(facet.title) (\($0))" } ?? facet.title)
                            .tag(Optional(facet.url))
                    }
                }
                .pickerStyle(.inline)
            }
        } label: {
            Label("Порядок и отбор", systemImage: "line.3.horizontal.decrease.circle")
        }
        .help("Порядок и отбор выдачи каталога")
    }

    private func navigationRow(_ entry: OPDSEntry) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(entry.title)
            if let summary = entry.summary {
                Text(summary).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
        }
        .padding(.vertical, 2)
    }

    private func bookRow(_ entry: OPDSEntry) -> some View {
        HStack(alignment: .top, spacing: 12) {
            RemoteThumbnail(url: entry.thumbnailURL, client: client, title: entry.title)
                .frame(width: 48, height: 70)
            VStack(alignment: .leading, spacing: 3) {
                Text(entry.title)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(2)
                if !entry.authors.isEmpty {
                    Text(entry.authors.joined(separator: ", "))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                if let summary = entry.summary {
                    Text(summary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                if let stream = entry.pageStream, let mark = reads.mark(source: readSource, chapter: stream.template) {
                    if mark.finished {
                        Label("Прочитано", systemImage: "checkmark").font(.caption).foregroundStyle(.secondary)
                    } else if mark.isStarted {
                        Text("стр. \(mark.page + 1) из \(mark.pageCount)").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            Spacer(minLength: 4)
            DownloadButton(entry: entry, catalog: route.session.catalog, downloads: downloads, isInLibrary: isInLibrary(entry))
        }
        .contentShape(Rectangle())
        .padding(.vertical, 4)
    }

    private func isInLibrary(_ entry: OPDSEntry) -> Bool {
        libraryTitles.contains(entry.title.lowercased())
    }

    // MARK: - Загрузка фида

    /// Первая страница фида. Если уже подгружены следующие, их не выбрасываем:
    /// закрытие карточки или возврат назад не должны сбрасывать прокрутку.
    /// «Потянуть, чтобы обновить» — тогда начинаем с начала.
    private func load(isRefresh: Bool = false) async {
        error = nil
        checkTarget = nil
        do {
            let loaded = try await route.session.gate.run { try await client.feed(at: pageURL) }
            feed = loaded
            if isRefresh || entries.isEmpty {
                entries = loaded.entries
                nextURL = loaded.nextURL
            }
        } catch {
            self.error = error.localizedDescription
            showCheck(for: error)
        }
    }

    /// Проверку не прошёл невидимый браузер — сайт просит человека: окно
    /// открывается само.
    private func showCheck(for error: Error) {
        checkTarget = siteCheckURL(error)
        if let checkTarget, checking == nil { checking = BrowserCheckTarget(url: checkTarget) }
    }

    /// Следующая страница выдачи — когда долистали до конца. Уже виденные
    /// записи (некоторые каталоги повторяют их на стыке страниц) не дублируем.
    private func loadMore() async {
        guard let next = nextURL, !isLoadingMore else { return }
        isLoadingMore = true
        defer { isLoadingMore = false }
        do {
            let page = try await route.session.gate.run { try await client.feed(at: next) }
            let known = Set(entries.map(\.id))
            entries += page.entries.filter { !known.contains($0.id) }
            nextURL = page.nextURL == next ? nil : page.nextURL
        } catch {
            // Проверка посреди ленты — окно, а следующая страница остаётся на месте.
            if siteCheckURL(error) != nil { showCheck(for: error) } else { nextURL = nil }
        }
    }

    /// Другая грань — та же страница стека с новой выдачей; не открылась — остаётся прежняя.
    private func switchFacet(to url: URL) async {
        guard url != pageURL, !isSwitchingFacet else { return }
        isSwitchingFacet = true
        defer { isSwitchingFacet = false }
        do {
            let loaded = try await route.session.gate.run { try await client.feed(at: url) }
            facetURL = url
            feed = loaded
            entries = loaded.entries
            nextURL = loaded.nextURL
        } catch {
            if siteCheckURL(error) != nil { showCheck(for: error) } else { searchError = error.localizedDescription }
        }
    }

    /// Новая страница поверх: в общем стеке каталога, чтобы «В начало» её снимал.
    private func open(_ next: FeedRoute) {
        if let navigation { navigation.push(next) } else { searchRoute = next }
    }

    private func search() {
        let text = query.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return }
        // Без поиска у каталога поле только отбирает загруженное — Ввод ничего не ищет.
        guard let search = feed?.search else { return }
        Task {
            do {
                let found = try await route.session.gate.run {
                    try await client.searchURL(for: search, query: text, feedURL: route.url)
                }
                guard let url = found else {
                    searchError = String(localized: "Каталог не сообщил, как у него искать.")
                    return
                }
                open(FeedRoute(session: route.session, url: url, title: "«\(text)»"))
            } catch {
                if siteCheckURL(error) != nil { showCheck(for: error) } else { searchError = error.localizedDescription }
            }
        }
    }
}

/// Кнопка загрузки в строке: состояние видно сразу — очередь, прогресс, на полке.
/// Тап по идущей загрузке её отменяет, как в App Store.
struct DownloadButton: View {
    let entry: OPDSEntry
    let catalog: OPDSCatalog
    let downloads: DownloadCenter
    let isInLibrary: Bool

    var body: some View {
        if let acquisition = entry.preferredAcquisition {
            switch downloads.state(for: acquisition.url) {
            case .queued?:
                Button { downloads.cancel(acquisition.url) } label: {
                    ProgressView()
                }
                .buttonStyle(.plain)
                .accessibilityLabel("В очереди, отменить")
            case .downloading(let fraction)?:
                Button { downloads.cancel(acquisition.url) } label: {
                    // Своё кольцо: круговой ProgressView с долей в iOS 26 рисуется
                    // бесконечным спиннером, и процента не видно.
                    ZStack {
                        Circle().stroke(Color.accentColor.opacity(0.2), lineWidth: 3)
                        Circle()
                            .trim(from: 0, to: max(fraction, 0.03))
                            .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                            .animation(.linear(duration: 0.2), value: fraction)
                        Image(systemName: "stop.fill")
                            .font(.system(size: 9))
                            .foregroundStyle(Color.accentColor)
                    }
                    .frame(width: 26, height: 26)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Загружается, \(Int(fraction * 100)) процентов. Отменить")
            case .importing?:
                ProgressView().accessibilityLabel("Добавляется на полку")
            case .done?:
                Image(systemName: "checkmark.circle.fill")
                    .font(.title2)
                    .foregroundStyle(.green)
                    .accessibilityLabel("На полке")
            case .failed?:
                Button { downloads.retry(acquisition.url) } label: {
                    Image(systemName: "arrow.clockwise.circle")
                        .font(.title2)
                        .foregroundStyle(.orange)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Не загрузилось, повторить")
            case nil:
                if isInLibrary {
                    Image(systemName: "checkmark.circle")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("Уже на полке")
                } else {
                    Button { downloads.enqueue(acquisition.url, catalog: catalog, title: entry.title) } label: {
                        VStack(spacing: 2) {
                            Image(systemName: "arrow.down.circle").font(.title2)
                            Text(entry.preferredFormat?.title ?? "").font(.system(size: 9, weight: .semibold))
                        }
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.accentColor)
                    .accessibilityLabel("Скачать \(entry.preferredFormat?.title ?? "")")
                }
            }
        } else if entry.pageStream != nil {
            // Файлом не скачать (CBR, PDF), но читать онлайн можно — из карточки.
            Image(systemName: "photo.on.rectangle")
                .font(.title3)
                .foregroundStyle(.secondary)
                .accessibilityLabel("Можно читать онлайн")
        } else {
            Text("PDF и др.")
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .accessibilityLabel("Формат не поддерживается")
        }
    }
}

/// Карточка книги из каталога: обложка, аннотация, загрузка.
struct EntryDetail: View {
    let entry: OPDSEntry
    let session: CatalogSession
    let downloads: DownloadCenter
    let isInLibrary: Bool
    /// Переход к другому фиду каталога (все книги автора, серии) — там, где
    /// карточка открыта из каталога; иначе переходов нет.
    var onOpenLink: ((OPDSLink) -> Void)?

    @State private var isReadingOnline = false
    /// Запись «Хочу прочитать», созданная из этой карточки.
    @State private var wished: WishlistItem?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .top, spacing: 16) {
                    RemoteThumbnail(url: entry.imageURL ?? entry.thumbnailURL, client: session.client, title: entry.title)
                        .frame(width: 110, height: 160)
                    VStack(alignment: .leading, spacing: 6) {
                        Text(entry.title).font(.title3.weight(.semibold))
                        if !entry.authors.isEmpty {
                            Text(entry.authors.joined(separator: ", ")).foregroundStyle(.secondary)
                        }
                        if let format = entry.preferredFormat {
                            Text(format.title)
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.secondary.opacity(0.15), in: Capsule())
                        }
                        Spacer(minLength: 8)
                        HStack(spacing: 14) {
                            if let stream = entry.pageStream {
                                Button { isReadingOnline = true } label: {
                                    Label("Читать онлайн", systemImage: "book.pages")
                                }
                                .buttonStyle(.borderedProminent)
                                .help("\(stream.count) стр. — страницы грузятся по мере листания, файл не скачивается")
                            }
                            DownloadButton(entry: entry, catalog: session.catalog, downloads: downloads, isInLibrary: isInLibrary)
                        }
                        if !isInLibrary {
                            wishButton
                        }
                    }
                }
                if let acquisition = entry.preferredAcquisition,
                   case .failed(let message)? = downloads.state(for: acquisition.url) {
                    Label(message, systemImage: "exclamationmark.triangle")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                }
                if entry.preferredAcquisition == nil, !entry.acquisitions.isEmpty, entry.pageStream == nil {
                    Text("Каталог предлагает эту книгу только в форматах, которые читалка не открывает (PDF, MOBI и т. п.), или за плату.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                if let onOpenLink, !entry.related.isEmpty {
                    relatedLinks(onOpenLink)
                }
                if let summary = entry.summary {
                    Text(summary).font(.body)
                }
            }
            .padding(20)
        }
        .task { wished = await existingWish() }
        .comicReader(isPresented: $isReadingOnline) {
            if let stream = entry.pageStream {
                PageStreamReader(entry: entry, stream: stream, session: session, downloads: downloads, isInLibrary: isInLibrary)
            }
        }
    }
}

extension EntryDetail {
    /// «Все книги автора», «Все книги серии» — переходы в каталоге из карточки книги.
    func relatedLinks(_ open: @escaping (OPDSLink) -> Void) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(entry.related, id: \.url) { link in
                Button { open(link) } label: {
                    Label(link.title, systemImage: Self.icon(link.kind))
                    .multilineTextAlignment(.leading)
                }
                .buttonStyle(.borderless)
            }
        }
        .font(.subheadline)
    }

    static func icon(_ kind: OPDSLink.Kind) -> String {
        switch kind {
        case .author: "person"
        case .series: "books.vertical"
        case .other: "arrow.turn.down.right"
        }
    }

    /// «Хочу прочитать» вместо скачивания: запись с названием, авторами,
    /// каталогом и обложкой — найти и скачать можно потом.
    @ViewBuilder
    var wishButton: some View {
        if let wished {
            Label(wished.isShelved ? String(localized: "Уже на полке") : String(localized: "В «Хочу прочитать»"),
                  systemImage: "bookmark.fill")
                .font(.footnote)
                .foregroundStyle(.secondary)
        } else {
            Button { Task { await addToWishlist() } } label: {
                Label("Хочу прочитать", systemImage: "bookmark")
            }
            .buttonStyle(.bordered)
            .help("Запомнить книгу, не скачивая")
        }
    }

    private func existingWish() async -> WishlistItem? {
        let key = BookMatching.Key(title: entry.title, authors: entry.authors)
        return await downloads.store.wishlist().first { BookMatching.matches(key, $0.matchKey) }
    }

    private func addToWishlist() async {
        let item = WishlistItem(
            title: entry.title, authors: entry.authors,
            recommendedBy: session.catalog.title, coverURL: entry.imageURL ?? entry.thumbnailURL
        )
        // Обложку берём тем же клиентом, что и фид: у закрытого каталога она за паролем.
        if let url = item.coverURL, let data = try? await session.client.data(at: url) {
            await downloads.store.setWishlistCover(item.id, data: data)
        }
        wished = try? await downloads.store.saveWishlistItem(item)
    }
}

/// Обложка из каталога. Грузится тем же клиентом, что и фид: у закрытых
/// каталогов (Calibre с паролем) картинки тоже за логином.
struct RemoteThumbnail: View {
    let url: URL?
    let client: OPDSClient
    let title: String

    @State private var image: CGImage?

    var body: some View {
        ZStack {
            if let image {
                Image(decorative: image, scale: 1).resizable().aspectRatio(contentMode: .fill)
            } else {
                LinearGradient(colors: [Color.indigo.opacity(0.7), Color.teal.opacity(0.6)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                    .overlay(Text(title).font(.system(size: 8, weight: .semibold)).foregroundStyle(.white)
                        .multilineTextAlignment(.center).padding(4).lineLimit(4))
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 4))
        .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(.quaternary))
        .accessibilityHidden(true)
        .task(id: url) {
            guard let url else { return }
            if let cached = ThumbnailCache.shared.object(forKey: url as NSURL) {
                image = cached.image
                return
            }
            guard let data = try? await client.data(at: url), let thumbnail = Self.thumbnail(data) else { return }
            ThumbnailCache.shared.setObject(ThumbnailCache.Box(image: thumbnail), forKey: url as NSURL)
            image = thumbnail
        }
    }

    /// Уменьшенная обложка через ImageIO — одинаково на iPhone и Mac.
    static func thumbnail(_ data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 360,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}

enum ThumbnailCache {
    final class Box: @unchecked Sendable {
        let image: CGImage
        init(image: CGImage) { self.image = image }
    }

    nonisolated(unsafe) static let shared: NSCache<NSURL, Box> = {
        let cache = NSCache<NSURL, Box>()
        cache.countLimit = 300
        return cache
    }()
}
