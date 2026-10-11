import ImageIO
import MBookFormats
import MBookLibrary
import SwiftUI

/// Обложка из сети — через тот же вежливый клиент, что и сведения (свой
/// User-Agent, частота, кэш), а не `AsyncImage`.
struct MetadataCoverImage: View {
    let url: URL?
    var lookup = MetadataLookup()

    @State private var image: CGImage?
    @State private var failed = false

    var body: some View {
        ZStack {
            if let image {
                Image(decorative: image, scale: 1).resizable().aspectRatio(contentMode: .fill)
            } else {
                Rectangle().fill(.quaternary)
                    .overlay {
                        if url != nil, !failed { ProgressView().controlSize(.small) } else { Image(systemName: "book.closed").foregroundStyle(.secondary) }
                    }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 4))
        .task(id: url) {
            image = nil
            failed = false
            guard let url else { return }
            if let data = try? await lookup.image(url), let loaded = WishlistModel.image(data) {
                image = loaded
            } else {
                failed = true
            }
        }
    }
}

/// «Найти сведения»: поиск книги в FantLab или Open Library → выбор → экран
/// «было / станет». Источник — по языку книги, переключается вручную. Комиксы и
/// манга — Metron, ComicVine, MangaUpdates, AniList, источник — по типу (ADR-092).
public struct MetadataLookupView: View {
    let record: BookRecord
    let store: LibraryStore
    let currentCover: CGImage?
    let onApplied: (UUID) -> Void

    @State private var source: MetadataSource
    @State private var query: String
    @State private var candidates: [MetadataCandidate] = []
    @State private var isSearching = false
    @State private var error: String?
    @State private var searched = false
    /// ComicInfo.xml из файла комикса — читается один раз, до первого поиска.
    @State private var info: ComicInfo?
    @State private var infoLoaded = false
    @Environment(\.dismiss) private var dismiss
    private let lookup: MetadataLookup

    public init(record: BookRecord, store: LibraryStore, currentCover: CGImage?, onApplied: @escaping (UUID) -> Void) {
        self.record = record
        self.store = store
        self.currentCover = currentCover
        self.onApplied = onApplied
        let lookup = MetadataLookup()
        self.lookup = lookup
        _source = State(initialValue: Self.initialSource(record, info: nil, lookup: lookup))
        _query = State(initialValue: MetadataLookup.query(for: record, info: nil))
        _infoLoaded = State(initialValue: !record.isComic)
    }

    /// Комикс: манга — MangaUpdates; западный — Metron, а без его токена — ComicVine, если есть ключ.
    static func initialSource(_ record: BookRecord, info: ComicInfo?, lookup: MetadataLookup) -> MetadataSource {
        guard record.isComic else { return MetadataSource.preferred(for: record) }
        let comic = ComicQuery(record: record, info: info)
        return lookup.comicSources(for: comic).first ?? (comic.isManga ? .mangaUpdates : .metron)
    }

    private var choices: [MetadataSource] { MetadataSource.choices(for: record) }

    private var defaultQuery: String { MetadataLookup.query(for: record, info: info) }

    private var lacksCredentials: Bool { source.needsCredentials && !lookup.credentials.has(source) }

    public var body: some View {
        NavigationStack {
            List {
                Section {
                    if choices.count > 2 {
                        Picker("Источник", selection: $source) {
                            ForEach(choices) { Text($0.title).tag($0) }
                        }
                        .pickerStyle(.menu)
                    } else {
                        Picker("Источник", selection: $source) {
                            ForEach(choices) { Text($0.title).tag($0) }
                        }
                        .pickerStyle(.segmented)
                    }
                    HStack {
                        TextField(record.isComic ? String(localized: "Серия и номер") : String(localized: "Название и автор"), text: $query)
                            .onSubmit { Task { await search() } }
                            .autocorrectionDisabled()
                        Button("Найти") { Task { await search() } }
                            .disabled(query.trimmingCharacters(in: .whitespaces).isEmpty || isSearching)
                    }
                } footer: {
                    if record.isComic {
                        Text("Западные комиксы — Metron и ComicVine (нужны токен и ключ: Настройки → «Сведения о комиксах»), манга и манхва — MangaUpdates и AniList. Ничего не изменится, пока вы не отметите поля и не нажмёте «Применить».")
                    } else {
                        Text("Для книг на русском — FantLab, для остальных — Open Library. Ничего не изменится, пока вы не отметите поля и не нажмёте «Применить».")
                    }
                }
                if lacksCredentials {
                    Section {
                        Label(MetadataError.missingCredentials(source).localizedDescription, systemImage: "key")
                            .foregroundStyle(.secondary)
                    }
                }
                if let error {
                    Section { Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
                }
                results
            }
            .navigationTitle("Найти сведения")
            .inlineNavigationTitle()
            .navigationDestination(for: MetadataCandidate.self) { candidate in
                MetadataCompareView(record: record, candidate: candidate, store: store, currentCover: currentCover, info: info) { id in
                    onApplied(id)
                    dismiss()
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Закрыть") { dismiss() } }
            }
            .task { await prepare() }
            .onChange(of: source) { _, _ in
                guard infoLoaded else { return }
                Task { await search() }
            }
        }
        #if os(macOS)
        .frame(minWidth: 520, minHeight: 600)
        #endif
    }

    @ViewBuilder
    private var results: some View {
        if isSearching {
            Section { HStack { Spacer(); ProgressView(); Spacer() } }
        } else if candidates.isEmpty, searched, error == nil {
            Section {
                Text("В \(source.title) ничего не нашлось. Попробуйте изменить запрос или другой источник.")
                    .foregroundStyle(.secondary)
            }
        } else if !candidates.isEmpty {
            let key = BookMatching.key(record)
            Section("Найдено") {
                ForEach(candidates) { candidate in
                    NavigationLink(value: candidate) {
                        CandidateRow(candidate: candidate, matches: BookMatching.matches(key, candidate.matchKey), lookup: lookup)
                    }
                }
            }
        }
    }

    /// Комикс: сначала ComicInfo.xml — по нему точнее серия, номер и манга ли это.
    private func prepare() async {
        if !infoLoaded {
            let untouchedQuery = query == defaultQuery
            let untouchedSource = source == Self.initialSource(record, info: nil, lookup: lookup)
            info = await store.comicInfo(for: record)
            if untouchedQuery { query = defaultQuery }
            if untouchedSource { source = Self.initialSource(record, info: info, lookup: lookup) }
            infoLoaded = true
        }
        await search()
    }

    private func search() async {
        guard !lacksCredentials else {
            candidates = []
            error = nil
            searched = false
            return
        }
        isSearching = true
        error = nil
        defer {
            isSearching = false
            searched = true
        }
        do {
            // Запрос не трогали — ищем по книге: в Open Library ещё и по ISBN.
            if query == defaultQuery {
                candidates = try await lookup.search(for: record, in: source, info: info)
            } else {
                candidates = try await lookup.search(query, in: source)
            }
        } catch is CancellationError {
        } catch {
            candidates = []
            self.error = error.localizedDescription
        }
    }
}

struct CandidateRow: View {
    let candidate: MetadataCandidate
    let matches: Bool
    let lookup: MetadataLookup

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            MetadataCoverImage(url: candidate.coverURL, lookup: lookup)
                .frame(width: 44, height: 66)
            VStack(alignment: .leading, spacing: 3) {
                Text(candidate.title).font(.body.weight(.medium))
                if !candidate.authors.isEmpty {
                    Text(candidate.authors.joined(separator: ", ")).font(.subheadline).foregroundStyle(.secondary)
                }
                let facts = [candidate.kind, candidate.year.map(String.init), candidate.publisher,
                             candidate.seriesYear.map { String(localized: "серия с \(String($0))") },
                             candidate.source.isComic ? nil : candidate.series.map { MetadataMerge.seriesLine($0, candidate.seriesIndex) }]
                    .compactMap { $0 }
                if !facts.isEmpty {
                    Text(facts.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
                }
                if matches {
                    Label("Похоже, это ваша книга", systemImage: "checkmark.seal").font(.caption).foregroundStyle(.green)
                }
            }
        }
        .padding(.vertical, 2)
    }
}

/// «Было / станет»: по полю — галочка. Пустое у книги отмечено сразу,
/// заполненное — нет. Ниже — весь цикл с отметками, что уже на полке.
struct MetadataCompareView: View {
    let record: BookRecord
    let candidate: MetadataCandidate
    let store: LibraryStore
    let currentCover: CGImage?
    var info: ComicInfo?
    let onApplied: (UUID) -> Void

    @State private var details: MetadataDetails?
    @State private var changes: [MetadataChange] = []
    @State private var selected: Set<MetadataField> = []
    @State private var series: SeriesListing?
    @State private var books: [BookRecord] = []
    @State private var wishlist: [WishlistItem] = []
    @State private var error: String?
    @State private var isApplying = false
    @State private var addedToWishlist: Int?
    private let lookup = MetadataLookup()

    var body: some View {
        List {
            if let error {
                Section { Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
            }
            if let details {
                Section {
                    Link(destination: details.link) {
                        Label("Открыть на \(details.source.title)", systemImage: "safari")
                    }
                } footer: {
                    if ComicMetadataSettings.writesComicInfo, ComicInfoExport.canWrite(record) {
                        Text("Отмеченное заменит то, что сейчас в книге, и запишется в ComicInfo.xml внутри файла. Пустые поля отмечены сразу, заполненные — нет.")
                    } else {
                        Text("Отмеченное заменит то, что сейчас в книге. Пустые поля отмечены сразу, заполненные — нет.")
                    }
                }
                if changes.isEmpty {
                    Section { Text("Всё, что знает \(details.source.title), у книги уже есть.").foregroundStyle(.secondary) }
                } else {
                    Section("Что поменять") {
                        ForEach(changes) { change in row(change, details: details) }
                    }
                }
                seriesSection
                if !details.links.isEmpty {
                    Section("Ещё") {
                        ForEach(details.links) { link in
                            Link(destination: link.url) { Label(link.title, systemImage: "link") }
                        }
                    }
                }
            } else if error == nil {
                Section { HStack { Spacer(); ProgressView(); Spacer() } }
            }
        }
        .navigationTitle(candidate.title)
        .inlineNavigationTitle()
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Применить") { Task { await apply() } }
                    .disabled(selected.isEmpty || details == nil || isApplying)
            }
        }
        .task { await load() }
    }

    @ViewBuilder
    private func row(_ change: MetadataChange, details: MetadataDetails) -> some View {
        Toggle(isOn: Binding(
            get: { selected.contains(change.field) },
            set: { if $0 { selected.insert(change.field) } else { selected.remove(change.field) } }
        )) {
            VStack(alignment: .leading, spacing: 6) {
                Text(change.field.title).font(.subheadline.weight(.semibold))
                if change.field == .cover {
                    HStack(spacing: 16) {
                        coverColumn(String(localized: "Было")) {
                            if let currentCover {
                                Image(decorative: currentCover, scale: 1).resizable().aspectRatio(contentMode: .fill)
                                    .clipShape(RoundedRectangle(cornerRadius: 4))
                            } else {
                                RoundedRectangle(cornerRadius: 4).fill(.quaternary)
                                    .overlay(Text("Нет").font(.caption).foregroundStyle(.secondary))
                            }
                        }
                        coverColumn(String(localized: "Станет")) {
                            MetadataCoverImage(url: details.coverURL, lookup: lookup)
                        }
                    }
                } else {
                    valueLine(String(localized: "Было"), change.current ?? String(localized: "пусто"), faded: change.current == nil)
                    valueLine(String(localized: "Станет"), change.proposed, faded: false)
                    if change.field == .isbn {
                        Text("ISBN издания с обложки — у вашего издания он может быть другим.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private func coverColumn(_ title: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(spacing: 4) {
            content().frame(width: 70, height: 105)
            Text(title).font(.caption).foregroundStyle(.secondary)
        }
    }

    private func valueLine(_ label: String, _ value: String, faded: Bool) -> some View {
        (Text("\(label): ").foregroundStyle(.secondary) + Text(value).foregroundStyle(faded ? .secondary : .primary))
            .font(.callout)
            .lineLimit(5)
    }

    @ViewBuilder
    private var seriesSection: some View {
        if let series, !series.entries.isEmpty {
            let shelved = series.shelved(in: books)
            let missing = series.missing(books: books, wishlist: wishlist)
            Section {
                ForEach(series.entries) { entry in
                    HStack(spacing: 10) {
                        Text(entry.index.map { $0 == $0.rounded() ? "\(Int($0))." : "\($0)." } ?? "•")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .frame(minWidth: 28, alignment: .trailing)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(entry.title)
                                .fontWeight(entry.remoteID == candidate.remoteID ? .semibold : .regular)
                            let facts = [entry.kind, entry.year.map(String.init), entry.isExtra && entry.source == .fantLab ? String(localized: "вне основной нумерации") : nil,
                                         entry.isExtra && entry.source.isComic ? String(localized: "без номера") : nil]
                                .compactMap { $0 }
                            if !facts.isEmpty { Text(facts.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary) }
                        }
                        Spacer()
                        if shelved[entry.id] != nil {
                            Label("На полке", systemImage: "checkmark.circle.fill").labelStyle(.iconOnly).foregroundStyle(.green)
                                .accessibilityLabel("На полке")
                        } else if entry.isUnpublished {
                            Text("Не издана").font(.caption).foregroundStyle(.secondary)
                        } else if series.isWished(entry, in: wishlist) {
                            Label("Хочу прочитать", systemImage: "bookmark.fill").labelStyle(.iconOnly).foregroundStyle(.tint)
                                .accessibilityLabel("В списке «Хочу прочитать»")
                        } else {
                            Text("Нет").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                if !missing.isEmpty {
                    Button("Добавить недостающие в «Хочу прочитать» (\(missing.count))", systemImage: "bookmark") {
                        Task { await addMissing(missing, from: series) }
                    }
                } else if let addedToWishlist {
                    Text("Добавлено в «Хочу прочитать»: \(addedToWishlist)").foregroundStyle(.secondary)
                }
            } header: {
                Text(series.ref.source.isComic ? String(localized: "Серия «\(series.ref.name)»") : String(localized: "Цикл «\(series.ref.name)»"))
            } footer: {
                Text("На полке — \(shelved.count) из \(series.entries.count). Порядок — как у \(series.ref.source.title).")
            }
        }
    }

    private func load() async {
        guard details == nil else { return }
        do {
            let loaded = try await lookup.details(candidate, for: record, info: info)
            details = loaded
            changes = MetadataMerge.changes(for: record, details: loaded)
            selected = MetadataMerge.defaultSelection(changes)
            books = await store.books()
            wishlist = await store.wishlist()
            if let ref = loaded.series { series = try? await lookup.series(ref) }
        } catch is CancellationError {
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func apply() async {
        guard let details else { return }
        isApplying = true
        defer { isApplying = false }
        do {
            let updated = MetadataMerge.apply(details, to: record, fields: selected)
            try await store.update(updated)
            if selected.contains(.cover), let url = details.coverURL {
                let data = try await lookup.image(url)
                guard let cover = BookMetadataEditor.prepareCover(data) else { throw MetadataError.badResponse }
                try await store.setCover(bookID: record.id, data: cover)
            }
            if ComicMetadataSettings.writesComicInfo, ComicInfoExport.canWrite(record), let saved = await store.book(id: record.id) {
                do {
                    try await ComicInfoExport.write(saved, store: store)
                } catch {
                    self.error = String(localized: "Сведения сохранены в книге, но ComicInfo.xml не записан: \(error.localizedDescription)")
                    return
                }
            }
            onApplied(record.id)
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func addMissing(_ entries: [SeriesListing.Entry], from series: SeriesListing) async {
        do {
            addedToWishlist = try await store.addToWishlist(entries.map { series.wishlistItem($0) })
            wishlist = await store.wishlist()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

/// «Дополнить сведения» для нескольких книг или всей полки: только пустые
/// поля и только при уверенном совпадении; неуверенные — в список на ручной выбор.
public struct MetadataBatchView: View {
    let store: LibraryStore
    let books: [BookRecord]
    let covers: (UUID) -> CGImage?
    let onFinished: ([UUID]) -> Void

    enum Choice: Hashable {
        case byLanguage
        case only(MetadataSource)
    }

    struct Report {
        var filled: [(book: BookRecord, fields: Set<MetadataField>)] = []
        var unchanged: [BookRecord] = []
        var uncertain: [BookRecord] = []
        var notFound: [BookRecord] = []
        var failed: [(book: BookRecord, message: String)] = []
        var stopped: String?
    }

    @State private var chosen: Set<UUID>
    @State private var choice = Choice.byLanguage
    @State private var progress: (done: Int, total: Int, title: String)?
    @State private var report: Report?
    @State private var changed: [UUID] = []
    @State private var runTask: Task<Void, Never>?
    @State private var manual: BookRecord?
    @Environment(\.dismiss) private var dismiss
    private let lookup = MetadataLookup()

    public init(store: LibraryStore, books: [BookRecord], covers: @escaping (UUID) -> CGImage? = { _ in nil },
                onFinished: @escaping ([UUID]) -> Void) {
        self.store = store
        self.books = books.filter { $0.isArticle != true }
        self.covers = covers
        self.onFinished = onFinished
        _chosen = State(initialValue: Set(books.filter { $0.isArticle != true && !MetadataMerge.missingFields($0).isEmpty }.map(\.id)))
    }

    public var body: some View {
        NavigationStack {
            Form {
                if let report {
                    reportSections(report)
                } else if let progress {
                    Section {
                        ProgressView(value: Double(progress.done), total: Double(max(progress.total, 1)))
                        Text("\(progress.done) из \(progress.total): \(progress.title)")
                            .font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                        Button("Остановить", role: .destructive) { runTask?.cancel() }
                    }
                } else {
                    chooser
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Дополнить сведения")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(report == nil ? String(localized: "Отмена") : String(localized: "Готово")) { close() }
                        .disabled(progress != nil && report == nil)
                }
                if report == nil, progress == nil {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Дополнить") { start() }.disabled(chosen.isEmpty)
                    }
                }
            }
            .sheet(item: $manual) { book in
                MetadataLookupView(record: book, store: store, currentCover: covers(book.id)) { id in
                    changed.append(id)
                    report?.uncertain.removeAll { $0.id == id }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 520, minHeight: 600)
        #endif
    }

    @ViewBuilder
    private var chooser: some View {
        Section {
            Picker("Источник", selection: $choice) {
                Text("По языку и типу книги").tag(Choice.byLanguage)
                ForEach(MetadataSource.allCases) { Text($0.title).tag(Choice.only($0)) }
            }
        } footer: {
            Text("Заполняются только пустые поля — обложка, авторы, серия и номер, год, аннотация, жанры — и только если книга узнана уверенно: по ISBN или по названию и автору. Комиксы — по серии и номеру выпуска (Metron, ComicVine), манга — по названию серии (MangaUpdates, AniList); у них ещё участники, издатель и рейтинг. Остальные попадут в список, где книгу можно выбрать вручную.")
        }
        Section {
            ForEach(books) { book in
                Toggle(isOn: Binding(
                    get: { chosen.contains(book.id) },
                    set: { if $0 { chosen.insert(book.id) } else { chosen.remove(book.id) } }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(book.title).lineLimit(2)
                        let missing = MetadataField.allCases.filter(MetadataMerge.missingFields(book).contains)
                        Text(missing.isEmpty ? String(localized: "Всё заполнено") : String(localized: "Пусто: \(missing.map(\.title).joined(separator: ", "))"))
                            .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                }
            }
        } header: {
            HStack {
                Text("Книги: \(chosen.count) из \(books.count)")
                Spacer()
                Button(chosen.count == books.count ? String(localized: "Снять все") : String(localized: "Выбрать все")) {
                    chosen = chosen.count == books.count ? [] : Set(books.map(\.id))
                }
                .font(.caption)
                .buttonStyle(.borderless)
            }
        }
    }

    @ViewBuilder
    private func reportSections(_ report: Report) -> some View {
        if let stopped = report.stopped {
            Section { Label(stopped, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
        }
        Section("Итог") {
            LabeledContent("Дополнено", value: "\(report.filled.count)")
            LabeledContent("Уже всё было", value: "\(report.unchanged.count)")
            LabeledContent("Выбрать вручную", value: "\(report.uncertain.count)")
            LabeledContent("Не нашлось", value: "\(report.notFound.count)")
            if !report.failed.isEmpty { LabeledContent("Ошибки", value: "\(report.failed.count)") }
        }
        if !report.uncertain.isEmpty {
            Section {
                ForEach(report.uncertain) { book in
                    Button { manual = book } label: {
                        HStack {
                            VStack(alignment: .leading) {
                                Text(book.title).foregroundStyle(.primary)
                                Text(book.authorLine).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName: "chevron.right").foregroundStyle(.tertiary)
                        }
                    }
                }
            } header: {
                Text("Выбрать вручную")
            } footer: {
                Text("Нашлось несколько похожих книг или ни одна не совпала по названию и автору — выберите сами.")
            }
        }
        if !report.filled.isEmpty {
            Section("Дополнено") {
                ForEach(report.filled, id: \.book.id) { item in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.book.title)
                        Text(MetadataField.allCases.filter(item.fields.contains).map(\.title).joined(separator: ", "))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
        if !report.notFound.isEmpty {
            Section("Не нашлось") {
                ForEach(report.notFound) { book in Text(book.title) }
            }
        }
        if !report.failed.isEmpty {
            Section("Ошибки") {
                ForEach(report.failed, id: \.book.id) { item in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.book.title)
                        Text(item.message).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private func start() {
        let list = books.filter { chosen.contains($0.id) }
        let source: MetadataSource? = if case .only(let source) = choice { source } else { nil }
        progress = (0, list.count, "")
        runTask = Task { await run(list, source: source) }
    }

    private func run(_ list: [BookRecord], source: MetadataSource?) async {
        var result = Report()
        for (index, book) in list.enumerated() {
            if Task.isCancelled {
                result.stopped = String(localized: "Остановлено: обработано \(index) из \(list.count).")
                break
            }
            progress = (index, list.count, book.title)
            let info = book.isComic ? await store.comicInfo(for: book) : nil
            switch await lookup.autoFill(book, source: source, info: info) {
            case .filled(let updated, var fields, let details):
                do {
                    if fields.contains(.cover), let url = details.coverURL {
                        if let data = try? await lookup.image(url), let cover = BookMetadataEditor.prepareCover(data) {
                            try await store.setCover(bookID: book.id, data: cover)
                        } else {
                            fields.remove(.cover)
                        }
                    }
                    try await store.update(updated)
                    changed.append(book.id)
                    result.filled.append((book, fields))
                    if ComicMetadataSettings.writesComicInfo, ComicInfoExport.canWrite(book), let saved = await store.book(id: book.id) {
                        do {
                            try await ComicInfoExport.write(saved, store: store)
                        } catch {
                            result.failed.append((book, String(localized: "Сведения сохранены, но ComicInfo.xml не записан: \(error.localizedDescription)")))
                        }
                    }
                } catch {
                    result.failed.append((book, error.localizedDescription))
                }
            case .unchanged:
                result.unchanged.append(book)
            case .uncertain:
                result.uncertain.append(book)
            case .notFound:
                result.notFound.append(book)
            case .failed(let error):
                result.failed.append((book, error.localizedDescription))
                // Без сети дальше идти бессмысленно — остальные не трогаем.
                if error.isOffline || error == .rateLimited {
                    result.stopped = String(localized: "Остановлено на \(index + 1) из \(list.count): \(error.localizedDescription)")
                    break
                }
            }
            if result.stopped != nil { break }
        }
        progress = (list.count, list.count, "")
        report = result
        runTask = nil
    }

    private func close() {
        runTask?.cancel()
        onFinished(changed)
        dismiss()
    }
}
