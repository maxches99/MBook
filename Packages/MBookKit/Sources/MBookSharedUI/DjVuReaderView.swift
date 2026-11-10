import CoreGraphics
import MBookDjVu
import MBookDomain
import MBookFormats
import MBookLibrary
import MBookOCR
import SwiftUI

/// Готовые страницы DjVu: декодирование — в фоне и под ширину на экране,
/// в памяти — несколько последних (NSCache сам отдаёт память под давлением).
final class DjVuPageCache: @unchecked Sendable {
    private final class Entry {
        let image: CGImage
        init(_ image: CGImage) { self.image = image }
    }

    private let cache = NSCache<NSString, Entry>()
    let document: DjVuDocument

    init(document: DjVuDocument) {
        self.document = document
        cache.countLimit = 12
        cache.totalCostLimit = 200 * 1024 * 1024
    }

    func cached(page: Int, width: Int) -> CGImage? { cache.object(forKey: "\(page):\(width)" as NSString)?.image }

    func image(page: Int, width: Int) async -> CGImage? {
        if let hit = cached(page: page, width: width) { return hit }
        let document = document
        let rendered = await Task.detached(priority: .userInitiated) { () -> CGImage? in
            try? document.render(page: page, width: width)
        }.value
        if let rendered {
            cache.setObject(Entry(rendered), forKey: "\(page):\(width)" as NSString, cost: rendered.bytesPerRow * rendered.height)
        }
        return rendered
    }
}

/// Просмотрщик DjVu: страницы лентой, как PDF. Место чтения — номер страницы,
/// поиск — по скрытому текстовому слою, если он есть в файле.
@MainActor
@Observable
public final class DjVuReaderModel {
    public let record: BookRecord
    let document: DjVuBookDocument
    let pages: DjVuPageCache
    /// Есть ли у страницы свой текстовый слой; у остальных — распознанный текст (ADR-062).
    let scan: DjVuScanSource
    public var pageIndex: Int
    /// Страница, к которой надо прокрутить (оглавление, поиск).
    var target: Int?
    var query = ""
    private(set) var results: [Int: [[CGRect]]] = [:]
    private(set) var resultPages: [Int] = []
    /// Страница, текст которой открыт листом «Текст страницы».
    var textPage: Int?
    private(set) var isSearching = false
    private(set) var searchedQuery = ""
    let store: LibraryStore
    private var saveTask: Task<Void, Never>?
    private var searchTask: Task<Void, Never>?

    public init(record: BookRecord, document: DjVuBookDocument, store: LibraryStore) {
        self.record = record
        self.document = document
        self.store = store
        pages = DjVuPageCache(document: document.djvu)
        scan = DjVuScanSource(document: document.djvu)
        pageIndex = min(max(record.locator?.spineIndex ?? 0, 0), document.djvu.pageCount - 1)
        // Открыли из поиска по библиотеке: страница совпадения и то же слово в поиске
        // по страницам — оно и подсветится.
        if let jump = IntentRouter.shared.takeTextJump(for: record.id) {
            pageIndex = min(max(jump.hit.spineIndex, 0), document.djvu.pageCount - 1)
            query = jump.text
        }
    }

    var pageCount: Int { document.djvu.pageCount }

    func pageChanged(to index: Int) {
        guard index != pageIndex, index >= 0, index < pageCount else { return }
        pageIndex = index
        let locator = ReadingLocator(spineIndex: index, characterOffset: 0, progression: Double(index + 1) / Double(max(pageCount, 1)))
        saveTask?.cancel()
        let store = store
        let id = record.id
        saveTask = Task {
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            await store.updateProgress(bookID: id, locator: locator)
        }
    }

    func go(to index: Int) {
        target = min(max(index, 0), pageCount - 1)
    }

    func showText(page: Int) {
        textPage = page
    }

    func open() async {
        await store.markOpened(bookID: record.id)
        if !query.isEmpty, searchedQuery.isEmpty { search() }
    }

    /// Поиск по текстовому слою всех страниц — в фоне, результаты по мере нахождения.
    func search() {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        searchTask?.cancel()
        results = [:]
        resultPages = []
        searchedQuery = needle
        guard !needle.isEmpty else {
            isSearching = false
            return
        }
        isSearching = true
        let djvu = document.djvu
        let scan = scan
        let hash = record.contentHash
        let count = pageCount
        searchTask = Task {
            var jumped = false
            for page in 0..<count {
                guard !Task.isCancelled else { return }
                let found = await Task.detached(priority: .userInitiated) {
                    Self.matches(djvu: djvu, scan: scan, page: page, needle: needle, hash: hash)
                }.value
                guard !Task.isCancelled else { return }
                if !found.isEmpty {
                    results[page] = found
                    resultPages.append(page)
                    if !jumped {
                        jumped = true
                        // Первое совпадение не раньше текущей страницы — туда и прыгаем.
                        if page >= pageIndex { go(to: page) }
                    }
                }
            }
            if !jumped, let first = resultPages.first { go(to: first) }
            isSearching = false
        }
    }

    func nextResult(forward: Bool) {
        guard !resultPages.isEmpty else { return }
        let next = forward ? resultPages.first { $0 > pageIndex } ?? resultPages[0]
                           : resultPages.last { $0 < pageIndex } ?? resultPages[resultPages.count - 1]
        go(to: next)
    }

    /// Рамки совпадений на странице: по своему текстовому слою, а если его нет — по распознанному
    /// (рамки строк; у распознанного они в координатах уже повёрнутой страницы, а `rotate` ждёт до поворота).
    nonisolated static func matches(djvu: DjVuDocument, scan: DjVuScanSource, page: Int, needle: String, hash: String) -> [[CGRect]] {
        if scan.hasNativeText(page: page) { return djvu.text(ofPage: page)?.rects(matching: needle) ?? [] }
        guard let recognized = OCRPageStore.shared.page(hash: hash, index: page) else { return [] }
        let back = (360 - djvu.info(ofPage: page).rotation % 360) % 360
        return recognized.rects(matching: needle).map { $0.map { DjVuPageView.rotate($0, by: back) } }
    }

    /// Текст страницы для просмотра, копирования, цитат и чтения вслух: свой или распознанный.
    func pageContent(_ index: Int) -> OCRPage? {
        if scan.hasNativeText(page: index), let text = document.djvu.text(ofPage: index)?.text { return OCRPage(text: text) }
        guard let page = OCRPageStore.shared.page(hash: record.contentHash, index: index), !page.isEmpty else { return nil }
        return page
    }

    func pageText(_ index: Int) -> String? { pageContent(index)?.text }

    var outline: [TOCEntry] {
        func flatten(_ entries: [TOCEntry]) -> [TOCEntry] { entries.flatMap { [$0] + flatten($0.children) } }
        return flatten(document.toc)
    }
}

/// Одна страница: картинка под свою ширину, до готовности — белый лист.
struct DjVuPageView: View {
    let model: DjVuReaderModel
    let index: Int
    let width: CGFloat
    /// Ширина, под которую декодировать: без учёта ещё не законченного щипка.
    let renderWidth: CGFloat
    @Environment(\.displayScale) private var displayScale
    @State private var image: CGImage?

    private var info: DjVuPageInfo { model.document.djvu.info(ofPage: index) }

    private var height: CGFloat {
        let size = info.displaySize
        return width * size.height / max(size.width, 1)
    }

    private var pixelWidth: Int { max(64, Int(renderWidth * displayScale)) }

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.white
            if let image {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .interpolation(.high)
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if let matches = model.results[index] {
                ForEach(Array(matches.joined().enumerated()), id: \.offset) { _, rect in
                    let frame = Self.rotate(rect, by: info.rotation)
                    Rectangle()
                        .fill(Color.yellow.opacity(0.35))
                        .frame(width: frame.width * width, height: frame.height * height)
                        .offset(x: frame.minX * width, y: frame.minY * height)
                }
            }
        }
        .frame(width: width, height: height)
        .shadow(color: .black.opacity(0.15), radius: 2, y: 1)
        .contextMenu {
            if model.pageText(index) != nil {
                Button("Текст страницы", systemImage: "text.viewfinder") { model.showText(page: index) }
                Button("Скопировать текст страницы", systemImage: "doc.on.doc") {
                    if let text = model.pageText(index) { Self.copy(text) }
                }
            }
            // Ссылка на источник с печатной страницей (ADR-118).
            Button("Скопировать ссылку на страницу", systemImage: "link") {
                Task { Self.copy(await PageCitation.reference(record: model.record, store: model.store, page: index, pageCount: model.pageCount)) }
            }
        }
        .accessibilityLabel(Text("Страница \(index + 1)"))
        .task(id: pixelWidth) {
            if let hit = model.pages.cached(page: index, width: pixelWidth) {
                image = hit
                return
            }
            let rendered = await model.pages.image(page: index, width: pixelWidth)
            if !Task.isCancelled, let rendered { image = rendered }
        }
    }

    /// Рамка слова на повёрнутой странице (доли, начало — левый верхний угол).
    static func rotate(_ rect: CGRect, by degrees: Int) -> CGRect {
        switch degrees {
        case 90: CGRect(x: 1 - rect.maxY, y: rect.minX, width: rect.height, height: rect.width)
        case 180: CGRect(x: 1 - rect.maxX, y: 1 - rect.maxY, width: rect.width, height: rect.height)
        case 270: CGRect(x: rect.minY, y: 1 - rect.maxX, width: rect.height, height: rect.width)
        default: rect
        }
    }

    static func copy(_ text: String) {
        #if os(iOS)
        UIPasteboard.general.string = text
        #else
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #endif
    }
}

public struct DjVuReaderView: View {
    @State private var model: DjVuReaderModel
    @State private var zoom: CGFloat = 1
    @State private var pinch: CGFloat = 1
    @State private var visiblePage: Int?
    @State private var showsOutline = false
    /// Список литературы по тексту страниц (ADR-118).
    @State private var bibliography: PageBibliographyModel?
    let onClose: (() -> Void)?

    public init(record: BookRecord, document: DjVuBookDocument, store: LibraryStore, onClose: (() -> Void)? = nil) {
        _model = State(wrappedValue: DjVuReaderModel(record: record, document: document, store: store))
        self.onClose = onClose
    }

    private var scale: CGFloat { min(max(zoom * pinch, 1), 4) }

    public var body: some View {
        GeometryReader { geometry in
            let pageWidth = max(100, (geometry.size.width - 24) * scale)
            let renderWidth = max(100, (geometry.size.width - 24) * zoom)
            ScrollViewReader { proxy in
                ScrollView(scale > 1.01 ? [.vertical, .horizontal] : .vertical) {
                    LazyVStack(spacing: 12) {
                        ForEach(0..<model.pageCount, id: \.self) { index in
                            DjVuPageView(model: model, index: index, width: pageWidth, renderWidth: renderWidth)
                                .id(index)
                        }
                    }
                    .scrollTargetLayout()
                    .padding(12)
                    .frame(minWidth: geometry.size.width)
                }
                .scrollPosition(id: $visiblePage, anchor: .top)
                .background(Color.gray.opacity(0.2))
                .simultaneousGesture(
                    MagnifyGesture()
                        .onChanged { pinch = $0.magnification }
                        .onEnded { value in
                            zoom = min(max(zoom * value.magnification, 1), 4)
                            pinch = 1
                        }
                )
                .onAppear {
                    visiblePage = model.pageIndex
                    proxy.scrollTo(model.pageIndex, anchor: .top)
                }
                .onChange(of: visiblePage) { _, page in
                    if let page { model.pageChanged(to: page) }
                }
                .onChange(of: model.target) { _, target in
                    guard let target else { return }
                    withAnimation { proxy.scrollTo(target, anchor: .top) }
                    // Прокрутка кодом не всегда обновляет scrollPosition — номер ставим сами.
                    model.pageChanged(to: target)
                    model.target = nil
                }
            }
        }
        .safeAreaInset(edge: .bottom) { footer }
        .navigationTitle(model.record.title)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .searchable(text: $model.query, prompt: "Найти в тексте страниц")
        .onSubmit(of: .search) { model.search() }
        .toolbar {
            if let onClose {
                ToolbarItem(placement: .cancellationAction) { Button("Закрыть", action: onClose) }
            }
            ToolbarItemGroup(placement: .primaryAction) {
                Button("Уменьшить", systemImage: "minus.magnifyingglass") { zoom = max(1, zoom / 1.25) }
                    .disabled(zoom <= 1)
                Button("Увеличить", systemImage: "plus.magnifyingglass") { zoom = min(4, zoom * 1.25) }
                    .disabled(zoom >= 4)
                Menu("Текст", systemImage: "text.viewfinder") {
                    Button("Текст страницы", systemImage: "text.alignleft") { model.showText(page: model.pageIndex) }
                    OCRReaderMenu(record: model.record)
                    PageCitationMenu(record: model.record, store: model.store, page: model.pageIndex, pageCount: model.pageCount) {
                        bibliography = model.bibliographyModel()
                    }
                }
                // Своё оглавление (NAVM) или собранное по тексту страниц (ADR-113).
                Button("Оглавление", systemImage: "list.bullet") { showsOutline = true }
            }
        }
        .task {
            await model.open()
            // Своего оглавления нет — собрать по уже имеющемуся тексту, в фоне (ADR-113).
            if model.outline.isEmpty { AutoTOCCenter.shared.prepare(model.record, library: model.store) }
        }
        .sheet(item: $bibliography) { list in
            BibliographySheet(model: list, page: model.pageIndex, store: model.store)
        }
        .sheet(isPresented: $showsOutline) {
            PageOutlineView(record: model.record, library: model.store, fileOutline: model.outline,
                            currentPage: model.pageIndex, pageCount: model.pageCount) { model.go(to: $0) }
        }
        .sheet(isPresented: Binding(get: { model.textPage != nil }, set: { if !$0 { model.textPage = nil } })) {
            if let page = model.textPage {
                RecognizedTextView(model: {
                    let text = RecognizedTextModel(record: model.record, store: model.store, page: page, pageCount: model.pageCount) { model.pageContent($0) }
                    text.onPage = { model.go(to: $0) }
                    return text
                }())
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            if !model.searchedQuery.isEmpty {
                if model.isSearching {
                    ProgressView().controlSize(.small)
                }
                if model.resultPages.isEmpty {
                    Text(model.isSearching ? "Ищу…" : "Не найдено")
                } else {
                    Button("Предыдущее", systemImage: "chevron.up") { model.nextResult(forward: false) }
                        .labelStyle(.iconOnly)
                    Text("Страниц с совпадениями: \(model.resultPages.count)")
                    Button("Следующее", systemImage: "chevron.down") { model.nextResult(forward: true) }
                        .labelStyle(.iconOnly)
                }
                Divider().frame(height: 14)
            }
            OCRProgressChip(record: model.record)
            PrintedPageChip(bookID: model.record.id, page: model.pageIndex)
            Text("\(model.pageIndex + 1) / \(model.pageCount)")
                .monospacedDigit()
        }
        .font(.caption)
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(.regularMaterial, in: Capsule())
        .padding(10)
    }
}
