#if os(macOS)
import AppKit
import MBookDomain
import MBookLibrary
import MBookReader
import MBookSpeech
import MBookTypeset
import SwiftUI

/// Окно книги на Mac: слева оглавление и поиск, справа страница или разворот.
public struct MacReaderView: View {
    @State private var model: ReaderViewModel
    @State private var readAloud: ReadAloudController
    @State private var sidebar = NavigationSplitViewVisibility.detailOnly
    @State private var sidebarTab = SidebarTab.contents
    @State private var query = ""
    @State private var viewSize = CGSize.zero
    private let settingsStore: ReaderSettingsStore

    enum SidebarTab: Hashable { case contents, bookmarks, search }

    public init(record: BookRecord, document: any BookDocument, store: LibraryStore, settingsStore: ReaderSettingsStore) {
        let model = ReaderViewModel(record: record, document: document, store: store, settings: settingsStore.settings)
        _model = State(wrappedValue: model)
        _readAloud = State(wrappedValue: ReadAloudController(model: model))
        self.settingsStore = settingsStore
    }

    public var body: some View {
        NavigationSplitView(columnVisibility: $sidebar) {
            sidebarContent
                .navigationSplitViewColumnWidth(min: 220, ideal: 280)
        } detail: {
            page
        }
        .navigationTitle(model.title)
        .navigationSubtitle(model.chapterTitle)
        .toolbar { toolbar }
        .onChange(of: settingsStore.settings) { _, new in model.settings = new }
        .onChange(of: model.position) { _, position in readAloud.positionChanged(to: position) }
        .onDisappear {
            readAloud.stop()
            model.close()
            Task { await model.saveNow() }
        }
    }

    // MARK: - Страница

    private var page: some View {
        GeometryReader { proxy in
            VStack(spacing: 0) {
                MacPageRepresentable(content: content(for: proxy.size), onClick: handle, onTurn: turn)
                footer
            }
            .background(Color(cgColor: model.settings.theme.background))
            .task(id: proxy.size) {
                viewSize = proxy.size
                let layout = pageLayout(for: proxy.size)
                await model.prepare(columnSize: layout.column, columns: layout.columns)
            }
        }
        .overlay {
            if model.chapter == nil, model.errorMessage == nil { ProgressView() }
            if let message = model.errorMessage {
                ContentUnavailableView("Не открывается", systemImage: "exclamationmark.triangle", description: Text(message))
            }
        }
    }

    private var footer: some View {
        HStack {
            if readAloud.isActive { readAloudControls }
            Spacer()
            Button(model.footerText) { model.cycleFooterMode() }
                .buttonStyle(.plain)
                .font(.caption.monospacedDigit())
                .foregroundStyle(Color(cgColor: model.settings.theme.foreground).opacity(0.5))
        }
        .padding(.horizontal, 16)
        .frame(height: Self.footerHeight)
    }

    private var readAloudControls: some View {
        HStack(spacing: 12) {
            Button { readAloud.skip(forward: false) } label: { Image(systemName: "backward.fill") }
            Button { readAloud.togglePause() } label: {
                Image(systemName: readAloud.state == .speaking ? "pause.fill" : "play.fill")
            }
            Button { readAloud.skip(forward: true) } label: { Image(systemName: "forward.fill") }
            Button(readAloud.rate.formatted() + "×") { readAloud.cycleRate() }.monospacedDigit()
            Button { readAloud.stop() } label: { Image(systemName: "xmark") }
        }
        .buttonStyle(.borderless)
        .font(.caption)
    }

    static let footerHeight: CGFloat = 30
    static let verticalMargin: CGFloat = 36

    /// Разворот, когда окно шире 1000 точек и шире, чем выше; строка — не длиннее
    /// ~34 кеглей, лишнее уходит в поля.
    private func pageLayout(for size: CGSize) -> (columns: Int, gutter: CGFloat, insets: NSEdgeInsets, column: CGSize) {
        let height = size.height - Self.footerHeight
        let columns = size.width > height && size.width >= 1000 ? 2 : 1
        let gutter: CGFloat = columns > 1 ? max(56, model.settings.horizontalMargin * 2) : 0
        var side = max(model.settings.horizontalMargin, 32)
        let measure = CGFloat(model.settings.fontSize) * 34
        let available = (size.width - side * 2 - gutter * CGFloat(columns - 1)) / CGFloat(columns)
        if available > measure { side += (available - measure) * CGFloat(columns) / 2 }
        let insets = NSEdgeInsets(top: Self.verticalMargin, left: side, bottom: 12, right: side)
        let column = CGSize(
            width: max(1, (size.width - side * 2 - gutter * CGFloat(columns - 1)) / CGFloat(columns)),
            height: max(1, height - insets.top - insets.bottom)
        )
        return (columns, gutter, insets, column)
    }

    private func content(for size: CGSize) -> MacPageView.Content? {
        guard let chapter = model.chapter, !model.currentPages.isEmpty else { return nil }
        let layout = pageLayout(for: size)
        let theme = model.settings.theme
        guard let visible = model.visibleRange else { return nil }
        var highlights = model.chapterHighlights
            .filter { NSIntersectionRange($0.range, visible).length > 0 }
            .map { PageHighlight(range: $0.range, color: $0.highlight.color.fill(in: theme)) }
        if let speech = model.speechRange, speech.spineIndex == chapter.typeset.spineIndex {
            highlights.append(PageHighlight(range: speech.range, color: theme.link.copy(alpha: 0.16) ?? theme.link))
        }
        if let search = model.highlight {
            highlights.append(PageHighlight(range: search, color: theme.searchHighlight))
        }
        return MacPageView.Content(
            chapter: chapter.typeset, pages: model.currentPages, images: chapter.images, theme: theme,
            insets: layout.insets, gutter: layout.gutter, columns: model.columns, highlights: highlights
        )
    }

    private func turn(_ forward: Bool) {
        Task {
            if forward { await model.goToNextPage() } else { await model.goToPreviousPage() }
            model.pageDrawn()
        }
    }

    private func handle(_ click: MacPageView.Click, in view: NSView) {
        model.noteActivity()
        switch click {
        case .turn(let forward): turn(forward)
        case .link(let link):
            switch link.target {
            case .internalAnchor(let target): Task { await model.follow(link: target) }
            case .external(let url): NSWorkspace.shared.open(url)
            }
        case .footnote(let mark, let rect):
            Task {
                let text = await model.footnote(mark.id).map { TextNormalizer.normalize($0.plainText).trimmingCharacters(in: .whitespacesAndNewlines) }
                showFootnote(text ?? "Текст сноски в книге не найден.", label: mark.label, rect: rect, in: view)
            }
        case .none: break
        }
    }

    /// Сноска — поповером у маркера, как на iPhone.
    private func showFootnote(_ text: String, label: String, rect: CGRect, in view: NSView) {
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = NSHostingController(rootView:
            VStack(alignment: .leading, spacing: 8) {
                if !label.isEmpty { Text("Сноска \(label)").font(.caption).foregroundStyle(.secondary) }
                ScrollView { Text(text).font(.body).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                    .frame(maxHeight: 260)
            }
            .padding(14)
            .frame(width: 360)
        )
        popover.show(relativeTo: rect.insetBy(dx: -2, dy: -2), of: view, preferredEdge: .maxY)
    }

    // MARK: - Боковая панель

    private var sidebarContent: some View {
        VStack(spacing: 0) {
            Picker("", selection: $sidebarTab) {
                Image(systemName: "list.bullet").tag(SidebarTab.contents).help("Оглавление")
                Image(systemName: "bookmark").tag(SidebarTab.bookmarks).help("Закладки и цитаты")
                Image(systemName: "magnifyingglass").tag(SidebarTab.search).help("Поиск")
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(8)
            switch sidebarTab {
            case .contents: contents
            case .bookmarks: bookmarks
            case .search: search
            }
        }
    }

    private func flatten(_ entries: [TOCEntry]) -> [TOCEntry] { entries.flatMap { [$0] + flatten($0.children) } }

    private var contents: some View {
        List(flatten(model.toc)) { entry in
            Button { Task { await model.go(to: entry) } } label: {
                Text(entry.title)
                    .padding(.leading, CGFloat(entry.level) * 12)
                    .fontWeight(entry.spineIndex == model.position.spineIndex ? .semibold : .regular)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    private var bookmarks: some View {
        List {
            if model.annotations.bookmarks.isEmpty && model.annotations.highlights.isEmpty {
                Text("Закладок и цитат пока нет. Закладка — ⌘D.").foregroundStyle(.secondary)
            }
            if !model.annotations.bookmarks.isEmpty {
                Section("Закладки") {
                    ForEach(model.annotations.bookmarks) { bookmark in
                        Button { Task { await model.go(to: bookmark) } } label: {
                            VStack(alignment: .leading) {
                                Text(model.title(forSpineIndex: bookmark.spineIndex)).font(.caption).foregroundStyle(.secondary)
                                Text(bookmark.preview).lineLimit(2)
                            }
                        }
                        .buttonStyle(.plain)
                        .contextMenu { Button("Удалить") { model.deleteBookmark(bookmark.id) } }
                    }
                }
            }
            if !model.annotations.highlights.isEmpty {
                Section("Цитаты") {
                    ForEach(model.annotations.highlights) { highlight in
                        Button { Task { await model.go(to: highlight) } } label: {
                            Text(highlight.text).lineLimit(3)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private var search: some View {
        VStack(spacing: 0) {
            TextField("Найти в книге", text: $query)
                .textFieldStyle(.roundedBorder)
                .padding(.horizontal, 8)
                .onSubmit { model.runSearch(query) }
            if model.isSearching { ProgressView(value: model.searchProgress).padding(8) }
            List(model.searchHits) { hit in
                Button { Task { await model.go(to: hit) } } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(model.title(forSpineIndex: hit.spineIndex)).font(.caption).foregroundStyle(.secondary)
                        Text(hit.snippet).lineLimit(3)
                    }
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: - Панель инструментов

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItemGroup {
            Button { Task { await model.goToPreviousPage() } } label: { Image(systemName: "chevron.left") }
                .help("Предыдущая страница")
            Button { Task { await model.goToNextPage() } } label: { Image(systemName: "chevron.right") }
                .help("Следующая страница")
            Button { settingsStore.settings.fontSize = max(12, settingsStore.settings.fontSize - 1) } label: {
                Image(systemName: "textformat.size.smaller")
            }
            .help("Мельче")
            .keyboardShortcut("-", modifiers: .command)
            Button { settingsStore.settings.fontSize = min(40, settingsStore.settings.fontSize + 1) } label: {
                Image(systemName: "textformat.size.larger")
            }
            .help("Крупнее")
            .keyboardShortcut("+", modifiers: .command)
            Menu {
                Picker("Тема", selection: Binding(get: { settingsStore.settings.theme }, set: { settingsStore.settings.theme = $0 })) {
                    ForEach(ReaderTheme.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .pickerStyle(.inline)
            } label: {
                Image(systemName: "circle.lefthalf.filled")
            }
            .help("Тема")
            Button { model.toggleBookmark() } label: {
                Image(systemName: model.isCurrentPageBookmarked ? "bookmark.fill" : "bookmark")
            }
            .help("Закладка")
            .keyboardShortcut("d", modifiers: .command)
            Button { readAloud.isActive ? readAloud.stop() : readAloud.start() } label: {
                Image(systemName: readAloud.isActive ? "speaker.slash" : "speaker.wave.2")
            }
            .help(readAloud.isActive ? "Остановить чтение вслух" : "Читать вслух")
            Button {
                sidebar = .all
                sidebarTab = .search
            } label: { Image(systemName: "magnifyingglass") }
                .help("Поиск по книге")
                .keyboardShortcut("f", modifiers: .command)
        }
    }
}
#endif
