import ImageIO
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

    static func == (lhs: RuleSourceSession, rhs: RuleSourceSession) -> Bool { lhs.source == rhs.source }
    func hash(into hasher: inout Hasher) { hasher.combine(source.id) }
}

/// Лента и поиск источника в стеке навигации каталогов.
struct RuleSourceRoute: Hashable {
    let session: RuleSourceSession
}

/// Карточка серии источника.
struct RuleSeriesRoute: Hashable {
    let session: RuleSourceSession
    let entry: RuleSourceEntry
}

// MARK: - Список источников

/// Раздел списка каталогов: источники комиксов по правилам — открыть, добавить,
/// изменить, удалить.
struct RuleSourcesSection: View {
    let store: RuleSourceStore
    /// Меняется после сохранения в редакторе — список перечитывается.
    let reloadToken: Int
    /// Лист редактора показывает экран каталогов: лист из секции списка внутри
    /// другого листа закрывает оба.
    let edit: (EditTarget) -> Void

    @State private var sources: [RuleSource] = []

    enum EditTarget: Identifiable {
        case new
        case existing(RuleSource)
        var id: String {
            switch self {
            case .new: "new"
            case .existing(let source): source.id
            }
        }
    }

    var body: some View {
        Section {
            ForEach(sources) { source in
                NavigationLink(value: RuleSourceRoute(session: RuleSourceSession(source: source))) {
                    HStack(spacing: 12) {
                        Image(systemName: "photo.stack")
                            .font(.title3)
                            .foregroundStyle(Color.accentColor)
                            .frame(width: 28)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(source.title).foregroundStyle(.primary)
                            Text(source.baseURL.host() ?? source.baseURL.absoluteString)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .swipeActions {
                    Button(role: .destructive) {
                        Task {
                            try? await store.delete(id: source.id)
                            await reload()
                        }
                    } label: { Label("Удалить", systemImage: "trash") }
                    Button { edit(.existing(source)) } label: { Label("Изменить", systemImage: "pencil") }
                        .tint(.indigo)
                }
                .contextMenu {
                    Button { edit(.existing(source)) } label: { Label("Изменить правила", systemImage: "pencil") }
                    Button(role: .destructive) {
                        Task {
                            try? await store.delete(id: source.id)
                            await reload()
                        }
                    } label: { Label("Удалить", systemImage: "trash") }
                }
            }
            Button {
                edit(.new)
            } label: {
                Label("Добавить правила", systemImage: "plus")
            }
        } header: {
            Text("Источники комиксов")
        } footer: {
            if sources.isEmpty {
                Text("Сайт с комиксами, описанный правилами в JSON: где список серий, главы и картинки страниц. Формат — в docs/RULE-SOURCES.md.")
            }
        }
        .task(id: reloadToken) { await reload() }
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
            onSave()
        } catch let decoding as DecodingError {
            error = Self.describe(decoding)
        } catch {
            self.error = String(describing: error)
        }
    }

    /// Ошибка разбора JSON с путём до ключа: «series.chapters.link: нет значения».
    static func describe(_ error: DecodingError) -> String {
        func path(_ context: DecodingError.Context) -> String {
            let keys = context.codingPath.map { $0.intValue.map { "[\($0)]" } ?? $0.stringValue }
            return keys.isEmpty ? "" : keys.joined(separator: ".") + ": "
        }
        switch error {
        case .keyNotFound(let key, let context):
            return path(context) + String(localized: "нет обязательного ключа «\(key.stringValue)»")
        case .typeMismatch(_, let context), .valueNotFound(_, let context):
            return path(context) + context.debugDescription
        case .dataCorrupted(let context):
            let underlying = (context.underlyingError as NSError?)?.userInfo[NSDebugDescriptionErrorKey] as? String
            return path(context) + (underlying ?? context.debugDescription)
        @unknown default:
            return error.localizedDescription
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

/// Адрес, с которого начинать проверку, если ошибка — она.
func browserCheckURL(_ error: Error) -> URL? {
    if case RuleSourceClient.Failure.browserCheck(let url) = error { return url }
    return nil
}

/// Адрес проверки для листа — `Identifiable`.
struct BrowserCheckTarget: Identifiable {
    let url: URL
    var id: URL { url }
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
    /// Запрос, по которому показаны результаты: поле может уже быть другим.
    @State private var shownQuery = ""

    private var session: RuleSourceSession { route.session }
    private var rules: RuleSource { session.source }
    private var isSearch: Bool { !shownQuery.isEmpty }

    var body: some View {
        List {
            if entries.isEmpty, !isLoading {
                Section {
                    if let error {
                        RuleSourceErrorView(message: error, checkURL: checkURL) {
                            Task { await load(reset: true) }
                        } check: { checking = BrowserCheckTarget(url: $0) }
                    } else if rules.latest == nil, !isSearch {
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
        .navigationTitle(rules.title)
        .inlineNavigationTitle()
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
        guard isSearch || rules.latest != nil else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            let result = isSearch
                ? try await session.client.search(shownQuery, page: page)
                : try await session.client.latest(page: page)
            append(result)
        } catch {
            self.error = error.localizedDescription
            checkURL = browserCheckURL(error)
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
                result = try await session.client.list(at: next, search: isSearch)
            } else {
                page += 1
                result = isSearch
                    ? try await session.client.search(shownQuery, page: page)
                    : try await session.client.latest(page: page)
            }
            append(result)
        } catch {
            self.error = error.localizedDescription
            checkURL = browserCheckURL(error)
        }
    }

    private func append(_ result: (entries: [RuleSourceEntry], next: URL?)) {
        let known = Set(entries.map(\.url))
        let fresh = result.entries.filter { !known.contains($0.url) }
        entries += fresh
        next = result.next
        let listRules = isSearch ? rules.search : rules.latest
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

    struct ChapterReading: Identifiable {
        var id: URL { chapter.url }
        let chapter: RuleSourceChapter
        let images: [URL]
        let next: RuleSourceChapter?
    }

    private var session: RuleSourceSession { route.session }
    private var lastReadKey: String { "rule-source.last-chapter." + route.entry.url.absoluteString }

    var body: some View {
        List {
            if let series {
                header(series)
                Section {
                    if let lastRead, let chapter = series.chapters.first(where: { $0.url == lastRead }) {
                        Button {
                            Task { await open(chapter, in: series) }
                        } label: {
                            Label("Продолжить: \(chapter.title)", systemImage: "book")
                        }
                    }
                    ForEach(series.chapters) { chapter in
                        Button {
                            Task { await open(chapter, in: series) }
                        } label: {
                            HStack {
                                Text(chapter.title)
                                    .foregroundStyle(.primary)
                                Spacer()
                                if let state = downloads.chapterState(for: chapter.url) {
                                    RuleChapterDownloadMark(state: state)
                                }
                                if opening == chapter.url {
                                    ProgressView()
                                } else if chapter.url == lastRead {
                                    Image(systemName: "bookmark.fill").foregroundStyle(Color.accentColor)
                                        .accessibilityLabel("Последняя открытая")
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(opening != nil)
                        .contextMenu {
                            Button { toShelf([chapter], of: series) } label: {
                                Label("На полку", systemImage: "arrow.down.to.line")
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
                    Text("Главы: \(series.chapters.count)")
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
            if let series, !series.chapters.isEmpty {
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button { confirmsAll = true } label: {
                            Label("Все главы на полку (\(series.chapters.count))", systemImage: "square.and.arrow.down.on.square")
                        }
                        if let lastRead, let index = series.chapters.firstIndex(where: { $0.url == lastRead }),
                           index + 1 < series.chapters.count {
                            Button { toShelf(Array(series.chapters[(index + 1)...]), of: series) } label: {
                                Label("Непрочитанные на полку (\(series.chapters.count - index - 1))", systemImage: "arrow.down.to.line")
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
            RuleChapterReader(reading: reading, client: session.client) { next in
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

    /// Главы — в общую очередь загрузок: скачиваются, даже если уйти с карточки.
    /// Номер выпуска — место главы в серии.
    private func toShelf(_ chapters: [RuleSourceChapter], of series: RuleSourceSeries) {
        downloads.enqueueChapters(chapters.compactMap { chapter in
            series.chapters.firstIndex(of: chapter).map { (chapter, $0 + 1) }
        }, series: series, client: session.client)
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
        do {
            let loaded = try await session.client.series(route.entry.url)
            series = loaded
            // Последняя глава из профиля (ADR-074) — может быть, читали на другом устройстве.
            if let place = await StreamPlaceStore.shared.place(source: session.source.id, url: StreamPlace.canonical(route.entry.url)),
               let chapter = place.chapter,
               let match = loaded.chapters.first(where: { StreamPlace.canonical($0.url) == chapter }) {
                lastRead = match.url
            }
        } catch {
            self.error = error.localizedDescription
            checkURL = browserCheckURL(error)
        }
    }

    private func open(_ chapter: RuleSourceChapter, in series: RuleSourceSeries) async {
        guard opening == nil else { return }
        opening = chapter.url
        checkURL = nil
        defer { opening = nil }
        do {
            let images = try await session.client.pages(of: chapter.url)
            let index = series.chapters.firstIndex(of: chapter)
            let next = index.flatMap { $0 + 1 < series.chapters.count ? series.chapters[$0 + 1] : nil }
            UserDefaults.standard.set(chapter.url, forKey: lastReadKey)
            lastRead = chapter.url
            await StreamPlaceStore.shared.setChapter(StreamPlace.canonical(chapter.url), source: session.source.id,
                                                     url: StreamPlace.canonical(route.entry.url))
            reading = ChapterReading(chapter: chapter, images: images, next: next)
        } catch {
            checkURL = browserCheckURL(error)
            openError = error.localizedDescription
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

    init(reading: RuleSeriesView.ChapterReading, client: RuleSourceClient, onNext: @escaping (RuleSourceChapter) -> Void) {
        self.reading = reading
        self.onNext = onNext
        _model = State(wrappedValue: PageStreamModel(cache: client.pageCache(chapter: reading.chapter.url, images: reading.images),
                                                     place: (client.rules.id, StreamPlace.canonical(reading.chapter.url))))
    }

    var body: some View {
        ComicPagesView(model: model, title: reading.chapter.title) {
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
