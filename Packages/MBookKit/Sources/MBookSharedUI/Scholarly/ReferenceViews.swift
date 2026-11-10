import MBookDomain
import MBookLibrary
import Observation
import SwiftUI

/// Записи списка литературы, на которые указывает ссылка в тексте (ADR-118): поповер по
/// тапу на «[12]» или «(Иванов, 2019)». «Открыть» — работа по DOI, arXiv или адресу
/// в «Книге по ссылке»; показывает её тот, кто открыл поповер.
public struct ReferencePopoverView: View {
    let entries: [BibEntry]
    let locator: String?
    let onOpen: (String) -> Void

    public init(entries: [BibEntry], locator: String? = nil, onOpen: @escaping (String) -> Void) {
        self.entries = entries
        self.locator = locator
        self.onOpen = onOpen
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                    if index > 0 { Divider() }
                    BibEntryRow(entry: entry, onOpen: onOpen)
                }
                if let locator {
                    Text("Место в источнике: \(locator)").font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(16)
        }
        .frame(minWidth: 280, idealWidth: 360, maxWidth: 440, maxHeight: 440)
    }
}

/// Запись списка: номер или «Автор, год», текст, «Открыть» и «Скопировать».
struct BibEntryRow: View {
    let entry: BibEntry
    let onOpen: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !entry.label.isEmpty {
                Text(entry.label).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            }
            Text(entry.text)
                .font(.callout)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 16) {
                if let target = entry.openTarget {
                    Button {
                        onOpen(target)
                    } label: {
                        Label(entry.identifier != nil ? String(localized: "Открыть") : String(localized: "Открыть ссылку"),
                              systemImage: "arrow.down.circle")
                    }
                    .help(Text(verbatim: target))
                }
                Button {
                    Clipboard.copy(entry.text)
                } label: {
                    Label("Скопировать", systemImage: "doc.on.doc")
                }
            }
            .buttonStyle(.borderless)
            .font(.callout)
        }
    }
}

/// Список литературы книги, разбитой на страницы (PDF и DjVu): ищется по тексту страниц —
/// своему слою или распознанному — и хранится рядом с книгой (ADR-118).
@MainActor
@Observable
public final class PageBibliographyModel {
    public private(set) var bibliography: Bibliography?
    public private(set) var isLoading = false
    public private(set) var isLoaded = false
    let record: BookRecord
    let store: LibraryStore
    let pageCount: Int
    @ObservationIgnored let pageText: @MainActor (Int) -> String?

    public init(record: BookRecord, store: LibraryStore, pageCount: Int, pageText: @escaping @MainActor (Int) -> String?) {
        self.record = record
        self.store = store
        self.pageCount = pageCount
        self.pageText = pageText
    }

    /// Ключ кэша: страницы, а не главы вёрстки — номера текстов у них разные.
    var cacheKey: String { "pages-" + record.layoutKey }

    public func load() async {
        guard !isLoaded, !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        if let cached = await store.cachedBibliography(for: record.id, key: cacheKey) {
            bibliography = cached
            isLoaded = true
            return
        }
        var texts: [String] = []
        texts.reserveCapacity(pageCount)
        for index in 0..<pageCount {
            if Task.isCancelled { return }
            texts.append(pageText(index) ?? "")
            if index % 8 == 7 { await Task.yield() }
        }
        let found = await Task.detached(priority: .userInitiated) { BibliographyParser.find(in: texts, continues: true) }.value
        guard !Task.isCancelled else { return }
        await store.saveBibliography(found, for: record.id, key: cacheKey)
        bibliography = found
        isLoaded = true
    }

    /// Ссылки на странице, у которых есть записи, — по порядку, без повторов.
    public func entries(onPage index: Int) -> [BibEntry] {
        guard let bibliography, let text = pageText(index) else { return [] }
        var seen: Set<Int> = []
        return CitationMarkers.markers(in: text).flatMap { bibliography.entries(for: $0) }.filter { seen.insert($0.id).inserted }
    }
}

extension PageBibliographyModel: Identifiable {}

/// Лист «Список литературы»: ссылки текущей страницы, ниже — весь список. В просмотрщиках
/// PDF и DjVu тапа по «[12]» нет (там страница — картинка с системным выделением), поэтому
/// так; в вёрстке MBook ссылки открываются тапом.
public struct BibliographySheet: View {
    @State private var model: PageBibliographyModel
    let page: Int
    let store: LibraryStore
    @State private var importTarget: ImportTarget?
    @Environment(\.dismiss) private var dismiss

    struct ImportTarget: Identifiable {
        let text: String
        var id: String { text }
    }

    public init(model: PageBibliographyModel, page: Int, store: LibraryStore) {
        _model = State(wrappedValue: model)
        self.page = page
        self.store = store
    }

    public var body: some View {
        NavigationStack {
            List {
                if !model.isLoaded {
                    HStack { ProgressView(); Text("Ищу список литературы…").foregroundStyle(.secondary) }
                } else if let bibliography = model.bibliography {
                    let here = model.entries(onPage: page)
                    if !here.isEmpty {
                        Section("Ссылки на этой странице") {
                            ForEach(here) { BibEntryRow(entry: $0, onOpen: open) }
                        }
                    }
                    Section {
                        ForEach(bibliography.entries) { BibEntryRow(entry: $0, onOpen: open) }
                    } header: {
                        Text(bibliography.heading)
                    } footer: {
                        Text("Записей: \(bibliography.entries.count). Список найден по тексту страниц — у скана без распознанного текста его не будет.")
                    }
                } else {
                    ContentUnavailableView {
                        Label("Списка литературы не нашлось", systemImage: "text.book.closed")
                    } description: {
                        Text("Нужен раздел с заголовком «Список литературы», «Литература» или «References» и записями после него. У скана сначала распознайте текст.")
                    }
                }
            }
            .navigationTitle("Список литературы")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Готово") { dismiss() } }
            }
            .task { await model.load() }
            .sheet(item: $importTarget) { target in
                LinkImportView(store: store, text: target.text, autoStart: true)
            }
        }
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 420)
        #endif
    }

    private func open(_ target: String) {
        importTarget = ImportTarget(text: target)
    }
}
