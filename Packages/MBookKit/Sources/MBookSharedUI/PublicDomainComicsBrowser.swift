import MBookLibrary
import SwiftUI

extension PublicDomainComics {
    /// Метаданные страницы — в запись книги. Своё у файла (ComicInfo.xml) важнее:
    /// страница заполняет пустое, а название заменяет, только если у файла его не
    /// было (название — имя файла вроде `The_Beyond__26__Ace___1954.04`) или нет серии.
    public static func apply(_ page: ComicPage, to record: BookRecord) -> BookRecord {
        var record = record
        let stem = record.originalFileName.map { ($0 as NSString).deletingPathExtension }
        if let title = page.title, !title.isEmpty, record.series == nil || record.title == stem {
            record.title = title
        }
        if record.series == nil, let series = page.series {
            record.series = series
            if record.seriesIndex == nil { record.seriesIndex = page.issue }
        }
        if record.annotation?.isEmpty ?? true, let summary = page.summary { record.annotation = summary }
        if record.language == nil { record.language = page.language }
        return record
    }
}

/// Файлы, скачанные в браузере комиксов, — на полку, с метаданными страницы.
@MainActor
@Observable
final class ComicDownloads {
    private(set) var added: [String] = []
    private(set) var skipped = 0
    private(set) var failures: [String] = []
    private let store: LibraryStore

    init(store: LibraryStore) {
        self.store = store
    }

    func importDownloaded(_ file: URL, page: ComicPage?, source: URL?) async {
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        do {
            switch try await store.importBook(from: file) {
            case .imported(let record):
                var result = record
                if let page {
                    result = PublicDomainComics.apply(page, to: record)
                    if result != record { try? await store.update(result) }
                }
                if let source { await store.setSource(bookID: record.id, url: source) }
                added.append(result.title)
            case .duplicate(let record):
                if record.sourceURL == nil, let source { await store.setSource(bookID: record.id, url: source) }
                skipped += 1
            }
        } catch {
            failures.append(error.localizedDescription)
        }
    }
}

/// Браузер комиксов: общий браузер источника и распознанная страница комикса.
@MainActor
@Observable
final class ComicsBrowserModel {
    let browser: SourceBrowserModel
    private(set) var site: ComicSite
    /// Открытая страница комикса — что на ней нашлось.
    private(set) var page: ComicPage?
    /// «В MBook» нажата, а ссылки на странице нет.
    var hint: ComicHint?

    enum ComicHint: Equatable {
        case logIn
        case pressSiteButton
    }

    init(site: ComicSite) {
        self.site = site
        browser = SourceBrowserModel(
            home: site.home,
            fileTypes: ["application/zip", "application/x-zip-compressed", "application/octet-stream", "application/pdf",
                        "application/x-cbz", "application/x-cbr", "application/x-cb7", "application/vnd.comicbook+zip",
                        "application/vnd.comicbook-rar", "application/x-rar-compressed", "application/vnd.rar",
                        "application/x-7z-compressed", "application/epub+zip"],
            folderPrefix: "comics"
        )
        browser.onPageLoaded = { [weak self] in await self?.recognize() }
    }

    func switchTo(_ site: ComicSite) {
        self.site = site
        page = nil
        hint = nil
        browser.open(site.home)
    }

    func recognize() async {
        guard let url = browser.url else { return }
        if let found = ComicSite.site(for: url), found != site { site = found }
        guard ComicSite.site(for: url)?.comicID(url) != nil else {
            page = nil
            hint = nil
            return
        }
        let found = PublicDomainComics.page(html: await browser.html(), url: url)
        if found?.id != page?.id { hint = nil }
        page = found
    }

    /// «В MBook»: найти ссылку скачивания в отрисованной странице и перейти по
    /// ней тем же браузером — файл перехватит скачивание.
    func download() async {
        await recognize()
        guard let page else { return }
        if let link = page.downloadURL {
            hint = nil
            browser.follow(link)
        } else {
            hint = page.needsLogin ? .logIn : .pressSiteButton
        }
    }

    /// Страница, с которой скачали файл, → её разбор (если это открытый комикс) и источник.
    func origin(of pageURL: URL?) -> (ComicPage?, URL?) {
        guard let pageURL, let site = ComicSite.site(for: pageURL), let id = site.comicID(pageURL) else {
            return (nil, nil)
        }
        let known = page?.site == site && page?.id == id ? page : nil
        return (known, site.comicPage(id))
    }

    var loginURL: URL {
        switch site {
        case .comicBookPlus: URL(string: "https://comicbookplus.com/forum/?action=login")!
        case .digitalComicMuseum: URL(string: "https://digitalcomicmuseum.com/login.php")!
        }
    }
}

/// «Комиксы из общественного достояния»: Comic Book Plus и Digital Comic Museum
/// во встроенном браузере. «В MBook» на странице комикса, закладки разделов, поиск.
public struct PublicDomainComicsBrowser: View {
    @State private var model: ComicsBrowserModel
    @State private var downloads: ComicDownloads
    @State private var asksSearch = false
    @State private var query = ""
    let onChange: () -> Void
    @Environment(\.dismiss) private var dismiss

    public init(store: LibraryStore, site: ComicSite = .comicBookPlus, onChange: @escaping () -> Void) {
        _model = State(wrappedValue: ComicsBrowserModel(site: site))
        _downloads = State(wrappedValue: ComicDownloads(store: store))
        self.onChange = onChange
    }

    public var body: some View {
        NavigationStack {
            SourceBrowserScaffold(
                browser: model.browser,
                fallbackTitle: model.site.name,
                errorTitle: String(localized: "Сайт не открылся"),
                errorHint: String(localized: "Проверьте сеть и попробуйте ещё раз. Если сайт показывает проверку «Вы человек?», пройдите её на странице."),
                onDone: {
                    onChange()
                    dismiss()
                },
                tools: { sectionsMenu },
                bottom: { bottomBar }
            )
            .alert("Поиск на \(model.site.name)", isPresented: $asksSearch) {
                TextField("Название или серия", text: $query)
                Button("Найти") {
                    if let request = model.site.searchRequest(query) { model.browser.open(request) }
                }
                Button("Отменить", role: .cancel) {}
            }
            .onChange(of: downloads.added.count) { onChange() }
            .onAppear {
                model.browser.onFile = { file, pageURL in
                    let (page, source) = model.origin(of: pageURL)
                    Task { await downloads.importDownloaded(file, page: page, source: source) }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 900, minHeight: 700)
        #endif
    }

    private var sectionsMenu: some View {
        Menu {
            Picker("Сайт", selection: Binding(get: { model.site }, set: { model.switchTo($0) })) {
                ForEach(ComicSite.allCases) { Text($0.name).tag($0) }
            }
            Section {
                Button("Поиск…", systemImage: "magnifyingglass") { asksSearch = true }
                ForEach(model.site.bookmarks) { bookmark in
                    Button(bookmark.title) { model.browser.open(bookmark.url) }
                }
            }
        } label: {
            Label("Разделы", systemImage: "list.bullet")
        }
    }

    @ViewBuilder
    private var bottomBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            status
            if let page = model.page {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(page.title ?? page.series ?? model.site.name)
                            .font(.subheadline.weight(.semibold)).lineLimit(1)
                        if let details = details(page) {
                            Text(details).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    Spacer(minLength: 0)
                    Button {
                        Task { await model.download() }
                    } label: {
                        Label("В MBook", systemImage: "arrow.down.to.line")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.browser.isDownloading)
                }
                hint
            } else if downloads.added.isEmpty, !model.browser.isDownloading {
                Text("Откройте страницу комикса — появится «В MBook». Файл, скачанный кнопкой самого сайта, тоже ляжет на полку.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var status: some View {
        if model.browser.isDownloading {
            HStack { ProgressView().controlSize(.small); Text("Скачиваю…").font(.caption) }
        }
        if let last = downloads.added.last {
            Text("«\(last)» — на полке").font(.caption).foregroundStyle(.secondary).lineLimit(1)
        } else if downloads.skipped > 0 {
            Text("Этот комикс уже на полке").font(.caption).foregroundStyle(.secondary)
        }
        if let failure = downloads.failures.last {
            Text("Не вышло: \(failure)").font(.caption).foregroundStyle(.orange).lineLimit(3)
        }
    }

    @ViewBuilder
    private var hint: some View {
        switch model.hint {
        case .logIn:
            VStack(alignment: .leading, spacing: 6) {
                Text("Скачивать сайт даёт только тем, кто вошёл, — регистрация бесплатная. Войдите на сайте и нажмите «В MBook» ещё раз.")
                    .font(.caption).foregroundStyle(.orange)
                Button("Войти на сайте") { model.browser.open(model.loginURL) }
                    .font(.caption.weight(.semibold))
            }
        case .pressSiteButton:
            Text("Ссылку на файл на странице не нашло. Нажмите кнопку скачивания самого сайта — файл всё равно ляжет на полку.")
                .font(.caption).foregroundStyle(.orange)
        case nil:
            EmptyView()
        }
    }

    private func details(_ page: ComicPage) -> String? {
        var parts: [String] = []
        if let series = page.series {
            parts.append(page.issue.map { "\(series) #\(Self.number($0))" } ?? series)
        }
        if let publisher = page.publisher { parts.append(publisher) }
        if let year = page.year { parts.append(String(year)) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    static func number(_ value: Double) -> String {
        value.rounded() == value ? String(Int(value)) : String(value)
    }
}
