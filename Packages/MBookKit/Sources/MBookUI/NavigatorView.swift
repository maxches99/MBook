#if canImport(UIKit)
import MBookReader
import MBookDomain
import MBookLibrary
import MBookSharedUI
import SwiftUI

/// Оглавление, закладки и цитаты в одном листе (ARCHITECTURE §8: три вкладки).
struct NavigatorView: View {
    @Environment(ExportController.self) private var export: ExportController?
    enum Tab: String, CaseIterable, Identifiable {
        case contents, bookmarks, quotes, names, words, heatmap
        var id: String { rawValue }
        var title: String {
            switch self {
            case .contents: String(localized: "Оглавление")
            case .bookmarks: String(localized: "Закладки")
            case .quotes: String(localized: "Цитаты")
            case .names: String(localized: "Имена")
            case .words: String(localized: "Слова")
            case .heatmap: String(localized: "Карта")
            }
        }
    }

    let model: ReaderViewModel
    let onClose: () -> Void
    /// Открыть поиск — для «все упоминания имени».
    var onFind: (() -> Void)?
    /// Открыть атлас книги — места из «Имён» на карте (ADR-101).
    var onAtlas: (() -> Void)?
    /// Карта аргументов глав — лист рядом с оглавлением (ADR-110); nil — активное чтение выключено.
    var onArguments: (() -> Void)?

    @State private var tab: Tab = .contents
    @State private var editingNote: EditingNote?
    @State private var editingTags: Highlight?
    /// Отбор цитат по тегу (ключ тега), nil — все.
    @State private var tagFilter: String?

    struct EditingNote: Identifiable {
        let id: UUID
        let title: String
        var text: String
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("Раздел", selection: $tab) {
                    ForEach(Tab.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)

                switch tab {
                case .contents:
                    // Порядок книги или маршрут (ADR-108).
                    RouteAwareContents(routes: model.routes, onGo: onClose) { contents }
                case .heatmap:
                    ReaderHeatmapList(model: model) { progression in
                        onClose()
                        Task { await model.go(toProgression: progression) }
                    }
                case .bookmarks: bookmarks
                case .quotes: quotes
                case .words:
                    // Словарик этой книги: слова, которые смотрели в словаре и переводе.
                    VocabularyList(store: model.store, bookID: model.record.id) { entry in
                        onClose()
                        Task { await model.go(to: entry.word) }
                    }
                case .names:
                    NamesList(
                        load: { await model.names() },
                        chapterTitle: { model.title(forSpineIndex: $0) },
                        onGo: { entry in
                            onClose()
                            Task { await model.go(toFirstMentionOf: entry) }
                        },
                        onAll: { entry in
                            onClose()
                            model.runSearch(entry.stem)
                            onFind?()
                        },
                        onAtlas: onAtlas
                    )
                }
            }
            .navigationTitle(tab == .heatmap ? String(localized: "Карта чтения") : tab.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Закрыть", action: onClose)
                }
                if tab == .contents, let onArguments {
                    ToolbarItem(placement: .primaryAction) {
                        Button(action: onArguments) { Image(systemName: "list.bullet.indent") }
                            .accessibilityLabel("Карта аргументов")
                    }
                }
                if tab == .bookmarks || tab == .quotes, !isEmptyAnnotations {
                    ToolbarItem(placement: .primaryAction) {
                        ShareLink(
                            item: model.exportMarkdown(),
                            subject: Text(model.title),
                            preview: SharePreview(String(localized: "Цитаты и закладки — \(model.title)"))
                        ) {
                            Image(systemName: "square.and.arrow.up")
                        }
                        .accessibilityLabel("Экспорт в Markdown")
                    }
                    if let export, export.isObsidianReady || export.isNotionReady {
                        ToolbarItem(placement: .primaryAction) {
                            Menu {
                                if export.isObsidianReady {
                                    Button("В Obsidian", systemImage: "doc.text") {
                                        Task { await export.export(await model.notesDocument(), to: .obsidian) }
                                    }
                                }
                                if export.isNotionReady {
                                    Button("В Notion", systemImage: "square.stack") {
                                        Task { await export.export(await model.notesDocument(), to: .notion) }
                                    }
                                }
                                if let message = export.lastMessage { Text(message) }
                            } label: {
                                Image(systemName: export.isExporting ? "hourglass" : "arrow.up.doc")
                            }
                            .accessibilityLabel("Экспорт заметок")
                        }
                    }
                }
            }
            .alert(
                editingNote?.title ?? "",
                isPresented: Binding(get: { editingNote != nil }, set: { if !$0 { editingNote = nil } })
            ) {
                TextField("Заметка", text: Binding(
                    get: { editingNote?.text ?? "" },
                    set: { editingNote?.text = $0 }
                ))
                Button("Отмена", role: .cancel) { editingNote = nil }
                Button("Сохранить") {
                    if let note = editingNote { model.setNote(note.text, for: note.id) }
                    editingNote = nil
                }
            }
            .sheet(item: $editingTags) { highlight in
                HighlightTagEditor(quote: highlight.text, tags: highlight.tags, store: model.store) { tags in
                    model.setTags(tags, for: highlight.id)
                }
            }
        }
    }

    private var isEmptyAnnotations: Bool {
        model.annotations.bookmarks.isEmpty && model.annotations.highlights.isEmpty
    }

    // MARK: - Оглавление

    private var contents: some View {
        ScrollViewReader { proxy in
            List {
                ForEach(flatten(model.toc), id: \.id) { entry in
                    Button {
                        onClose()
                        Task { await model.go(to: entry) }
                    } label: {
                        HStack {
                            Text(entry.title.isEmpty ? String(localized: "Без названия") : entry.title)
                                .padding(.leading, CGFloat(entry.level) * 14)
                                .foregroundStyle(entry.spineIndex == model.position.spineIndex ? Color.accentColor : .primary)
                            Spacer()
                            if entry.spineIndex == model.position.spineIndex {
                                Image(systemName: "book").foregroundStyle(Color.accentColor)
                            }
                        }
                    }
                }
            }
            // В длинном оглавлении текущая глава не должна искаться вручную.
            .onAppear {
                if let current = flatten(model.toc).last(where: { $0.spineIndex <= model.position.spineIndex }) {
                    proxy.scrollTo(current.id, anchor: .center)
                }
            }
        }
    }

    private func flatten(_ entries: [TOCEntry]) -> [TOCEntry] {
        entries.flatMap { [$0] + flatten($0.children) }
    }

    // MARK: - Закладки

    @ViewBuilder
    private var bookmarks: some View {
        let items = model.annotations.sortedBookmarks
        if items.isEmpty {
            ContentUnavailableView(
                String(localized: "Закладок нет"),
                systemImage: "bookmark",
                description: Text("Кнопка с закладкой в верхней панели отмечает текущую страницу.")
            )
        } else {
            List {
                ForEach(items) { bookmark in
                    Button {
                        onClose()
                        Task { await model.go(to: bookmark) }
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(model.title(forSpineIndex: bookmark.spineIndex))
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Text(bookmark.preview)
                                .font(.subheadline)
                                .foregroundStyle(.primary)
                                .lineLimit(3)
                            if let note = bookmark.note {
                                Label(note, systemImage: "square.and.pencil")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            // Заметка надиктована при «Отметить момент» (ADR-117).
                            if let voice = bookmark.voice { MomentVoiceBadge(voice) }
                            Text(bookmark.createdAt, format: .dateTime.day().month().hour().minute())
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .swipeActions {
                        Button(role: .destructive) { model.deleteBookmark(bookmark.id) } label: {
                            Label("Удалить", systemImage: "trash")
                        }
                        Button {
                            editingNote = EditingNote(id: bookmark.id, title: String(localized: "Заметка к закладке"), text: bookmark.note ?? "")
                        } label: {
                            Label("Заметка", systemImage: "square.and.pencil")
                        }
                        .tint(.indigo)
                        if bookmark.voice?.recordings?.isEmpty == false {
                            Button {
                                let store = model.store, bookID = model.record.id
                                Task { await MomentRecordingPlayer.shared.toggle(bookmark, bookID: bookID, store: store) }
                            } label: {
                                Label("Запись", systemImage: "play.circle")
                            }
                            .tint(.teal)
                        }
                    }
                }
            }
        }
    }

    // MARK: - Цитаты

    /// Строка списка заметок: цитата или рукописная заметка — вперемешку, в порядке текста.
    private enum NoteEntry: Identifiable {
        case quote(Highlight)
        case ink(InkNote)

        var id: UUID {
            switch self {
            case .quote(let highlight): highlight.id
            case .ink(let ink): ink.id
            }
        }

        var spineIndex: Int {
            switch self {
            case .quote(let highlight): highlight.spineIndex
            case .ink(let ink): ink.spineIndex
            }
        }

        var offset: Int {
            switch self {
            case .quote(let highlight): highlight.startOffset
            case .ink(let ink): ink.startOffset
            }
        }
    }

    @ViewBuilder
    private var quotes: some View {
        let tagCounts = model.highlightTagCounts
        // Тег, которого больше нет (сняли с последней цитаты), отбор не держит.
        let filter = tagFilter.flatMap { key in tagCounts.contains { $0.key == key } ? key : nil }
        let highlights = filter.map { key in model.annotations.highlights.filter { $0.tagKeys.contains(key) } } ?? model.annotations.highlights
        let items = (highlights.map(NoteEntry.quote) + (filter == nil ? model.annotations.inks.map(NoteEntry.ink) : []))
            .sorted { ($0.spineIndex, $0.offset) < ($1.spineIndex, $1.offset) }
        let layers = filter == nil ? model.visibleLayers : []
        if !tagCounts.isEmpty {
            TagFilterBar(counts: tagCounts, selection: $tagFilter)
                .padding(.horizontal, 16)
                .padding(.bottom, 6)
        }
        if items.isEmpty && layers.isEmpty {
            ContentUnavailableView(
                String(localized: "Цитат нет"),
                systemImage: "highlighter",
                description: Text("Нажмите на слово и подержите, растяните выделение и выберите «Цитата».")
            )
        } else {
            List {
                ForEach(groups(items), id: \.spineIndex) { group in
                    Section(model.title(forSpineIndex: group.spineIndex)) {
                        ForEach(group.items) { entry in
                            switch entry {
                            case .quote(let highlight): quoteRow(highlight)
                            case .ink(let ink): inkRow(ink)
                            }
                        }
                    }
                }
                // Чужие заметки (ADR-063) — отдельными разделами, не вперемешку со своими.
                ForEach(layers) { layer in layerSection(layer) }
            }
        }
    }

    /// Слой чужих заметок: цитаты, закладки и рукописные заметки — только читать и переходить.
    private func layerSection(_ layer: NotesLayer) -> some View {
        Section {
            ForEach(layer.sortedHighlights) { highlight in
                Button {
                    onClose()
                    Task { await model.go(to: highlight) }
                } label: {
                    HStack(alignment: .top, spacing: 10) {
                        RoundedRectangle(cornerRadius: 2).fill(.purple).frame(width: 4)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(model.title(forSpineIndex: highlight.spineIndex)).font(.caption).foregroundStyle(.secondary)
                            Text(highlight.text).font(.subheadline).foregroundStyle(.primary).lineLimit(6)
                            if let note = highlight.note {
                                Label(note, systemImage: "square.and.pencil").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .combine)
                .accessibilityHint("Открыть место цитаты")
            }
            ForEach(layer.sortedBookmarks) { bookmark in
                Button {
                    onClose()
                    Task { await model.go(to: bookmark) }
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(model.title(forSpineIndex: bookmark.spineIndex)).font(.caption).foregroundStyle(.secondary)
                        Label(bookmark.preview, systemImage: "bookmark").font(.subheadline).foregroundStyle(.primary).lineLimit(3)
                        if let note = bookmark.note {
                            Label(note, systemImage: "square.and.pencil").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint("Открыть место закладки")
            }
            ForEach(layer.sortedInks) { ink in
                Button {
                    onClose()
                    Task { await model.go(to: ink) }
                } label: {
                    HStack(alignment: .top, spacing: 10) {
                        InkThumbnail(note: ink)
                        Text("«\(ink.text)»").font(.subheadline).foregroundStyle(.primary).lineLimit(3)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint("Открыть место заметки")
            }
        } header: {
            HStack {
                Text(layer.title)
                Spacer()
                Button("Скрыть") { model.setLayer(layer.id, hidden: true) }
                    .font(.caption)
                    .textCase(nil)
            }
        }
    }

    /// Рукописная заметка: миниатюра рисунка и текст, к которому она привязана.
    private func inkRow(_ ink: InkNote) -> some View {
        Button {
            onClose()
            Task { await model.go(to: ink) }
        } label: {
            HStack(alignment: .top, spacing: 10) {
                InkThumbnail(note: ink)
                VStack(alignment: .leading, spacing: 4) {
                    Label("Рукописная заметка", systemImage: "pencil.tip")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("«\(ink.text)»")
                        .font(.subheadline)
                        .foregroundStyle(.primary)
                        .lineLimit(3)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .swipeActions {
            Button(role: .destructive) { model.deleteInks([ink.id]) } label: {
                Label("Удалить", systemImage: "trash")
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityHint("Открыть место заметки")
    }

    private func quoteRow(_ highlight: Highlight) -> some View {
        Button {
            onClose()
            Task { await model.go(to: highlight) }
        } label: {
            HStack(alignment: .top, spacing: 10) {
                RoundedRectangle(cornerRadius: 2)
                    .fill(Color(uiColor: highlight.color.swatch))
                    .frame(width: 4)
                VStack(alignment: .leading, spacing: 6) {
                    Text(highlight.text)
                        .font(.subheadline)
                        .foregroundStyle(.primary)
                        .lineLimit(6)
                    if let note = highlight.note {
                        Label(note, systemImage: "square.and.pencil")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    TagLine(highlight.tags, highlighted: tagFilter.map { [$0] } ?? [])
                    HighlightVersionLabel(highlight.versionNote)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .swipeActions {
            Button(role: .destructive) { model.deleteHighlight(highlight.id) } label: {
                Label("Удалить", systemImage: "trash")
            }
            Button {
                editingNote = EditingNote(id: highlight.id, title: String(localized: "Заметка к цитате"), text: highlight.note ?? "")
            } label: {
                Label("Заметка", systemImage: "square.and.pencil")
            }
            .tint(.indigo)
            Button {
                editingTags = highlight
            } label: {
                Label("Теги", systemImage: "tag")
            }
            .tint(.teal)
        }
        .contextMenu {
            ForEach(HighlightColor.allCases, id: \.self) { color in
                Button {
                    model.setColor(color, for: highlight.id)
                } label: {
                    Label { Text(color.title) } icon: { Image(uiImage: color.swatchImage) }
                }
            }
            Button {
                editingTags = highlight
            } label: {
                Label("Теги…", systemImage: "tag")
            }
            Button {
                UIPasteboard.general.string = highlight.text
            } label: {
                Label("Копировать", systemImage: "doc.on.doc")
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityHint("Открыть место цитаты")
    }

    private func groups(_ items: [NoteEntry]) -> [(spineIndex: Int, items: [NoteEntry])] {
        var result: [(spineIndex: Int, items: [NoteEntry])] = []
        for item in items {
            if result.last?.spineIndex == item.spineIndex {
                result[result.count - 1].items.append(item)
            } else {
                result.append((item.spineIndex, [item]))
            }
        }
        return result
    }
}
#endif
