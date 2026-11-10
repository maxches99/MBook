import Foundation
import MBookDomain
import MBookFormatEPUB
import MBookFormats
import MBookLibrary
import MBookTypeset
import Observation

/// Список литературы открытой книги и ссылки на него в тексте (ADR-118): раздел ищется в
/// фоне один раз и хранится рядом с книгой; тап по «[12]» или «(Иванов, 2019)» находит
/// записи. Здесь же — печатная страница места для «Скопировать с источником».
@MainActor
@Observable
public final class ReferenceController {
    public private(set) var bibliography: Bibliography?
    public private(set) var isLoaded = false

    /// Ссылка под пальцем: где она в строке вёрстки и на какие записи указывает.
    public struct Hit: Sendable {
        public let range: NSRange
        public let marker: CitationMarker
        public let entries: [BibEntry]
    }

    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var markers: [PageMarker]?
    @ObservationIgnored private var markersSource: (@MainActor () async -> [PageMarker])?

    public init() {}

    /// Сколько глав с конца смотреть, если оглавление не подсказало, где список.
    static let tailChapters = 3

    /// Найти список литературы — из кэша или по тексту глав: где оглавление называет раздел
    /// («Список литературы», «References»), и последние главы книги.
    func start(record: BookRecord, document: any BookDocument, search: BookSearchService, store: LibraryStore) {
        guard task == nil else { return }
        let key = record.layoutKey
        let bookID = record.id
        let spineCount = document.spine.count
        var candidates = Set(document.toc.flattened.filter { BibliographyParser.isHeading($0.title) }.map(\.spineIndex))
        let tail = document is PDFReflowDocument ? 8 : Self.tailChapters
        candidates.formUnion(max(0, spineCount - tail)..<spineCount)
        let ordered = candidates.filter { $0 >= 0 && $0 < spineCount }.sorted()
        markersSource = { [weak self] in await self?.pageMarkers(record: record, document: document, store: store) ?? [] }
        task = Task(priority: .utility) { [weak self] in
            if let cached = await store.cachedBibliography(for: bookID, key: key) {
                self?.finish(cached)
                return
            }
            var texts: [String] = []
            for index in ordered {
                if Task.isCancelled { return }
                texts.append(await search.chapterText(at: index))
            }
            let found = await Task.detached(priority: .utility) { BibliographyParser.find(in: texts) }.value
            guard !Task.isCancelled else { return }
            var bibliography = found
            if let found { bibliography?.startText = ordered[found.startText] }
            await store.saveBibliography(bibliography, for: bookID, key: key)
            self?.finish(bibliography)
        }
    }

    private func finish(_ bibliography: Bibliography?) {
        self.bibliography = bibliography
        isLoaded = true
    }

    func close() {
        task?.cancel()
        task = nil
    }

    // MARK: - Ссылки в тексте

    /// Ссылка на источник в позиции строки вёрстки — если она указывает на записи списка.
    public func hit(atTypesetIndex index: Int, in typeset: TypesetChapter) -> Hit? {
        guard let bibliography, !bibliography.entries.isEmpty else { return nil }
        let text = typeset.attributed.string
        guard let marker = CitationMarkers.marker(at: index, in: text) else { return nil }
        let entries = bibliography.entries(for: marker)
        return entries.isEmpty ? nil : Hit(range: marker.range, marker: marker, entries: entries)
    }

    /// Ссылки в видимом куске главы, у которых есть записи, — для попадания кликом на Mac.
    public func ranges(in typeset: TypesetChapter, visible: NSRange) -> [NSRange] {
        guard let bibliography, !bibliography.entries.isEmpty else { return [] }
        let ns = typeset.attributed.string as NSString
        let window = NSIntersectionRange(visible, NSRange(location: 0, length: ns.length))
        guard window.length > 0 else { return [] }
        return CitationMarkers.markers(in: ns.substring(with: window)).compactMap { marker in
            bibliography.entries(for: marker).isEmpty ? nil : NSRange(location: marker.range.location + window.location, length: marker.range.length)
        }
    }

    /// Записи для диапазона, найденного `ranges`.
    public func entries(for range: NSRange, in typeset: TypesetChapter) -> [BibEntry] {
        hit(atTypesetIndex: range.location, in: typeset)?.entries ?? []
    }

    // MARK: - Печатная страница

    /// Печатная страница места: page-list EPUB или якоря страниц PDF «вашей вёрсткой».
    public func pageLabel(spine: Int, offset: Int, anchors: [String: Int]) async -> String? {
        if markers == nil { markers = await markersSource?() ?? [] }
        guard let markers, !markers.isEmpty else { return nil }
        let label = PageLabels.label(spine: spine, offset: offset, markers: markers, anchors: anchors)
        return label?.isEmpty == false ? label : nil
    }

    private func pageMarkers(record: BookRecord, document: any BookDocument, store: LibraryStore) async -> [PageMarker] {
        if let epub = document as? EPUBDocument {
            return await Task.detached(priority: .userInitiated) {
                epub.pageList().map { PageMarker(spine: $0.spineIndex, anchor: $0.anchor, label: $0.label) }
            }.value
        }
        if let reflow = document as? PDFReflowDocument {
            let printed = await store.autoTOC(for: record.id)?.map
            let pages = record.scholarly?.pages
            let book = reflow.book
            var result: [PageMarker] = []
            for (spine, chapter) in book.chapters.enumerated() {
                for block in chapter.blocks {
                    for anchor in Self.anchors(in: block) {
                        guard let page = ReflowBook.page(ofAnchor: anchor) else { continue }
                        let label = PageLabels.pdfLabel(page: page, pageCount: book.pageCount, printed: printed, articlePages: pages)
                        result.append(PageMarker(spine: spine, anchor: anchor, label: label ?? ""))
                    }
                }
            }
            return result
        }
        return []
    }

    static func anchors(in block: ReflowBook.Block) -> [String] {
        switch block {
        case .paragraph(let spans), .heading(_, let spans): spans.compactMap(\.anchor)
        case .image(_, _, _, _, _, let anchors): anchors
        }
    }
}

extension Array where Element == TOCEntry {
    /// Оглавление плоским списком — с вложенными пунктами.
    var flattened: [TOCEntry] { flatMap { [$0] + $0.children.flattened } }
}
