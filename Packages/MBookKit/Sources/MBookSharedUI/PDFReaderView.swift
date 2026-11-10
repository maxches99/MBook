import MBookDomain
import MBookLibrary
import MBookOCR
import PDFKit
import SwiftUI

/// Просмотрщик PDF на PDFKit: листание, масштаб, поиск и выделение — системные.
/// Место чтения — номер страницы, как глава у остальных книг.
@MainActor
@Observable
public final class PDFReaderModel {
    public let record: BookRecord
    public let document: PDFDocument?
    public private(set) var pageIndex = 0
    /// Найденное поиском по библиотеке: страница и диапазон в её тексте.
    private(set) var found: (page: Int, range: NSRange)?
    let store: LibraryStore
    private let data: Data?
    private var saveTask: Task<Void, Never>?
    private var searchTask: Task<Void, Never>?
    private var searchGeneration = 0
    private var searchJumped = false

    // Поиск по тексту страниц: свой текстовый слой, а у сканов — распознанный (ADR-062).
    var query = ""
    private(set) var searchedQuery = ""
    private(set) var isSearching = false
    private(set) var resultPages: [Int] = []
    private var matches: [Int: [NSRange]] = [:]
    /// Страница, текст которой открыт листом «Текст страницы».
    var textPage: Int?
    /// Смотрит на страницы; ставит представитель PDFKit.
    weak var view: PDFView?
    /// Подсветка распознанного текста — заметками-маркерами на странице; их убираем при смене подсветки.
    private var ocrMarks: [(page: PDFPage, annotation: PDFAnnotation)] = []

    public init(record: BookRecord, data: Data?, store: LibraryStore) {
        self.record = record
        self.store = store
        self.data = data
        document = data.flatMap(PDFDocument.init(data:))
        fileOutline = Self.outline(document)
        pageIndex = record.locator?.spineIndex ?? 0
        // Открыли из поиска по библиотеке: смещение — в тексте страницы (своём или распознанном).
        if let jump = IntentRouter.shared.takeTextJump(for: record.id), jump.hit.spineIndex < pageCount {
            pageIndex = jump.hit.spineIndex
            found = (jump.hit.spineIndex, NSRange(location: jump.hit.characterOffset, length: jump.hit.length))
        }
    }

    public var pageCount: Int { document?.pageCount ?? 0 }

    /// Оглавление файла плоским списком с уровнями; пусто — соберём по тексту (ADR-113).
    @ObservationIgnored private(set) var fileOutline: [TOCEntry] = []

    static func outline(_ document: PDFDocument?) -> [TOCEntry] {
        guard let document else { return [] }
        func walk(_ node: PDFOutline?, level: Int) -> [TOCEntry] {
            guard let node else { return [] }
            return (0..<node.numberOfChildren).flatMap { index -> [TOCEntry] in
                guard let child = node.child(at: index) else { return [] }
                let page = child.destination?.page.map { document.index(for: $0) } ?? 0
                let title = child.label?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let entry = TOCEntry(title: title.isEmpty ? String(localized: "Страница \(page + 1)") : title, spineIndex: page, level: level)
                return [entry] + walk(child, level: level + 1)
            }
        }
        return walk(document.outlineRoot, level: 0)
    }

    public func pageChanged(to index: Int) {
        guard index != pageIndex else { return }
        pageIndex = index
        let count = max(pageCount, 1)
        let locator = ReadingLocator(spineIndex: index, characterOffset: 0, progression: Double(index + 1) / Double(count))
        saveTask?.cancel()
        let store = store
        let id = record.id
        let key = record.layoutKey
        saveTask = Task {
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            // Только в том виде, в каком книга открыта: переключили на вёрстку — не писать (ADR-109).
            await store.updateProgress(bookID: id, locator: locator, layoutKey: key)
        }
    }

    /// Записать страницу сразу — перед переключением вида (ADR-109).
    public func saveNow() async {
        saveTask?.cancel()
        let locator = ReadingLocator(spineIndex: pageIndex, characterOffset: 0,
                                     progression: Double(pageIndex + 1) / Double(max(pageCount, 1)))
        await store.updateProgress(bookID: record.id, locator: locator, layoutKey: record.layoutKey)
    }

    public func open() async {
        await store.markOpened(bookID: record.id)
    }

    // MARK: - Текст страницы

    /// Текст страницы: свой, а без него — распознанный.
    func pageContent(_ index: Int) -> OCRPage? {
        if let native = document?.page(at: index)?.string, NativeText.isUsable(native) { return OCRPage(text: native) }
        guard let page = OCRPageStore.shared.page(hash: record.contentHash, index: index), !page.isEmpty else { return nil }
        return page
    }

    func showText(page: Int) {
        textPage = page
    }

    func go(to index: Int) {
        guard let page = view?.document?.page(at: index) else { return }
        view?.go(to: page)
        pageChanged(to: index)
    }

    // MARK: - Поиск

    func search() {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        searchTask?.cancel()
        matches = [:]
        resultPages = []
        searchedQuery = needle
        clearHighlights()
        guard !needle.isEmpty, let data else {
            isSearching = false
            return
        }
        isSearching = true
        searchGeneration += 1
        let generation = searchGeneration
        searchJumped = false
        let hash = record.contentHash
        let count = pageCount
        let start = pageIndex
        searchTask = Task { [weak self] in
            await Task.detached(priority: .userInitiated) {
                // Свой экземпляр документа: PDFKit не рассчитан на обращения из двух потоков.
                guard let copy = PDFDocument(data: data) else { return }
                for page in 0..<count {
                    if Task.isCancelled { return }
                    let ranges = Self.ranges(of: needle, in: copy, page: page, hash: hash)
                    if ranges.isEmpty { continue }
                    await MainActor.run { self?.found(ranges, on: page, generation: generation, start: start) }
                }
            }.value
            self?.finishSearch(generation: generation)
        }
    }

    private func found(_ ranges: [NSRange], on page: Int, generation: Int, start: Int) {
        guard generation == searchGeneration else { return }
        matches[page] = ranges
        resultPages.append(page)
        if !searchJumped, page >= start {
            searchJumped = true
            showResult(on: page)
        }
    }

    private func finishSearch(generation: Int) {
        guard generation == searchGeneration else { return }
        if !searchJumped, let first = resultPages.first { showResult(on: first) }
        isSearching = false
    }

    /// Вхождения строки в тексте страницы (своём или распознанном), без учёта регистра и диакритики.
    nonisolated static func ranges(of needle: String, in document: PDFDocument, page: Int, hash: String) -> [NSRange] {
        let native = document.page(at: page)?.string
        let text = NativeText.isUsable(native) ? native ?? "" : OCRPageStore.shared.text(hash: hash, index: page) ?? ""
        var result: [NSRange] = []
        var searchRange = text.startIndex..<text.endIndex
        while let range = text.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive], range: searchRange) {
            result.append(NSRange(range, in: text))
            searchRange = range.upperBound..<text.endIndex
        }
        return result
    }

    func nextResult(forward: Bool) {
        guard !resultPages.isEmpty else { return }
        let next = forward ? resultPages.first { $0 > pageIndex } ?? resultPages[0]
                           : resultPages.last { $0 < pageIndex } ?? resultPages[resultPages.count - 1]
        showResult(on: next)
    }

    private func showResult(on page: Int) {
        guard let ranges = matches[page] else { return }
        highlight(page: page, ranges: ranges)
    }

    // MARK: - Подсветка

    func clearHighlights() {
        view?.highlightedSelections = nil
        for mark in ocrMarks { mark.page.removeAnnotation(mark.annotation) }
        ocrMarks = []
    }

    /// Показать страницу и выделить на ней диапазоны её текста. Свой текст — выделением PDFKit;
    /// распознанный — маркерами по рамкам строк (у повёрнутых страниц маркеров нет: рамки в другой системе координат).
    func highlight(page index: Int, ranges: [NSRange]) {
        guard let view, let page = view.document?.page(at: index) else { return }
        clearHighlights()
        let selections = ranges.compactMap { page.selection(for: $0) }
        let native = NativeText.isUsable(page.string)
        if native, !selections.isEmpty {
            for selection in selections {
                #if os(iOS)
                selection.color = UIColor.systemYellow.withAlphaComponent(0.5)
                #else
                selection.color = NSColor.systemYellow.withAlphaComponent(0.5)
                #endif
            }
            view.highlightedSelections = selections
            view.go(to: selections[0])
        } else if let recognized = OCRPageStore.shared.page(hash: record.contentHash, index: index) {
            view.go(to: page)
            guard page.rotation == 0 else { return }
            let bounds = page.bounds(for: .cropBox)
            for range in ranges {
                for rect in recognized.rects(for: range) {
                    let frame = CGRect(x: bounds.minX + rect.minX * bounds.width, y: bounds.minY + (1 - rect.maxY) * bounds.height,
                                       width: rect.width * bounds.width, height: rect.height * bounds.height)
                    let mark = PDFAnnotation(bounds: frame, forType: .highlight, withProperties: nil)
                    #if os(iOS)
                    mark.color = UIColor.systemYellow.withAlphaComponent(0.5)
                    #else
                    mark.color = NSColor.systemYellow.withAlphaComponent(0.5)
                    #endif
                    page.addAnnotation(mark)
                    ocrMarks.append((page, mark))
                }
            }
        } else {
            view.go(to: page)
        }
        pageChanged(to: index)
    }
}

#if os(iOS)
typealias PlatformViewRepresentable = UIViewRepresentable
#else
typealias PlatformViewRepresentable = NSViewRepresentable
#endif

struct PDFKitView: PlatformViewRepresentable {
    let model: PDFReaderModel

    func makeCoordinator() -> Coordinator { Coordinator(model: model) }

    #if os(iOS)
    func makeUIView(context: Context) -> PDFView { make(context) }
    func updateUIView(_ view: PDFView, context: Context) {}
    #else
    func makeNSView(context: Context) -> PDFView { make(context) }
    func updateNSView(_ view: PDFView, context: Context) {}
    #endif

    private func make(_ context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        view.displayDirection = .vertical
        view.document = model.document
        if let page = model.document?.page(at: model.pageIndex) { view.go(to: page) }
        model.view = view
        context.coordinator.observe(view)
        if let found = model.found {
            // Из поиска по библиотеке: сразу на найденное место. Отложено — у представления ещё нет размеров.
            DispatchQueue.main.async { MainActor.assumeIsolated { model.highlight(page: found.page, ranges: [found.range]) } }
        }
        return view
    }

    @MainActor
    final class Coordinator: NSObject {
        let model: PDFReaderModel
        private var observer: (any NSObjectProtocol)?

        init(model: PDFReaderModel) {
            self.model = model
        }

        func observe(_ view: PDFView) {
            observer = NotificationCenter.default.addObserver(forName: .PDFViewPageChanged, object: view, queue: .main) { [weak self, weak view] _ in
                guard let view, let page = view.currentPage, let document = view.document else { return }
                let index = document.index(for: page)
                MainActor.assumeIsolated { self?.model.pageChanged(to: index) }
            }
        }
    }
}

public struct PDFReaderView: View {
    @State private var model: PDFReaderModel
    @State private var showsCorrector = false
    @State private var showsOutline = false
    /// Список литературы по тексту страниц (ADR-118).
    @State private var bibliography: PageBibliographyModel?
    let onClose: (() -> Void)?

    public init(record: BookRecord, data: Data?, store: LibraryStore, onClose: (() -> Void)? = nil) {
        _model = State(wrappedValue: PDFReaderModel(record: record, data: data, store: store))
        self.onClose = onClose
    }

    public var body: some View {
        Group {
            if model.document != nil {
                PDFKitView(model: model)
                    .ignoresSafeArea(edges: .bottom)
                    .overlay(alignment: .bottom) { footer }
            } else {
                ContentUnavailableView("PDF не открывается", systemImage: "doc.richtext")
            }
        }
        .navigationTitle(model.record.title)
        .searchable(text: $model.query, prompt: "Найти в тексте страниц")
        .onSubmit(of: .search) { model.search() }
        .toolbar {
            if let onClose {
                ToolbarItem(placement: .cancellationAction) { Button("Закрыть", action: onClose) }
            }
            if model.document != nil {
                ToolbarItem(placement: .primaryAction) {
                    Button("Оглавление", systemImage: "list.bullet") { showsOutline = true }
                }
                ToolbarItem(placement: .primaryAction) {
                    Menu("Текст", systemImage: "text.viewfinder") {
                        Button("Текст страницы", systemImage: "text.alignleft") { model.showText(page: model.pageIndex) }
                        // Своей вёрсткой: шрифт, кегль, темы, как у EPUB (ADR-109).
                        Button("Вашей вёрсткой…", systemImage: "text.justify.leading") { showsCorrector = true }
                        OCRReaderMenu(record: model.record)
                        PageCitationMenu(record: model.record, store: model.store, page: model.pageIndex, pageCount: model.pageCount,
                                         selection: { model.selectedQuote() }) { bibliography = model.bibliographyModel() }
                    }
                }
            }
        }
        .task {
            await model.open()
            // Своего оглавления нет — собрать по уже имеющемуся тексту, в фоне (ADR-113).
            if model.fileOutline.isEmpty { AutoTOCCenter.shared.prepare(model.record, library: model.store) }
        }
        .sheet(isPresented: $showsOutline) {
            PageOutlineView(record: model.record, library: model.store, fileOutline: model.fileOutline,
                            currentPage: model.pageIndex, pageCount: model.pageCount) { model.go(to: $0) }
        }
        .sheet(item: $bibliography) { list in
            BibliographySheet(model: list, page: model.pageIndex, store: model.store)
        }
        .sheet(isPresented: $showsCorrector) {
            TextCorrectorView(store: model.store, bookID: model.record.id, title: model.record.title) {
                await model.saveNow()
            }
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

    /// Плашка снизу: результаты поиска, ход распознавания и номер страницы.
    private var footer: some View {
        HStack(spacing: 10) {
            if !model.searchedQuery.isEmpty {
                if model.isSearching { ProgressView().controlSize(.small) }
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
