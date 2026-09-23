import CoreGraphics
import Foundation
import ImageIO
import MBookDomain

/// Вёрстка книги: держит сверстанные главы, страницы и картинки, читает и пишет
/// кэш пагинации, считает страницы всей книги в фоне.
///
/// Актор только координирует: сама вёрстка — `nonisolated`, поэтому фоновая
/// индексация не держит актор и не тормозит листание.
public actor TypesetService {
    public struct Chapter: Sendable {
        public let typeset: TypesetChapter
        public let pages: [PageBox]
        public let images: [String: CGImage]
        /// Страницы взяты из кэша на диске, пагинация не считалась.
        public let pagesFromCache: Bool
    }

    /// Ход индексации: сколько глав посчитано и сколько страниц в каждой.
    public struct IndexProgress: Sendable {
        public let pageCounts: [Int: Int]
        public let totalChapters: Int
        public var isComplete: Bool { pageCounts.count == totalChapters }
    }

    private let document: any BookDocument
    private let bookKey: String?
    private let diskCache: PaginationCache?
    private var settings: ReaderSettings
    private var columnSize: CGSize
    /// Растёт при каждой смене макета: результаты старого макета выбрасываются.
    private var generation = 0

    private var cache: [Int: Chapter] = [:]
    private var order: [Int] = []
    private let cacheLimit = 4
    private var inFlight: [Int: Task<Chapter, Error>] = [:]
    private var pageCounts: [Int: Int] = [:]

    public init(
        document: any BookDocument,
        settings: ReaderSettings,
        columnSize: CGSize,
        bookKey: String? = nil,
        diskCache: PaginationCache? = nil
    ) {
        self.document = document
        self.settings = settings
        self.columnSize = columnSize
        self.bookKey = bookKey
        self.diskCache = diskCache
    }

    /// Новые настройки. Пересборка — только если изменилось то, что влияет на разбивку.
    @discardableResult
    public func update(settings: ReaderSettings, columnSize: CGSize) -> Bool {
        let relayout = settings.layout != self.settings.layout || columnSize != self.columnSize
        self.settings = settings
        guard relayout else { return false }
        self.columnSize = columnSize
        generation += 1
        cache.removeAll()
        order.removeAll()
        for task in inFlight.values { task.cancel() }
        inFlight.removeAll()
        pageCounts.removeAll()
        return true
    }

    public var currentColumnSize: CGSize { columnSize }

    private var cacheKey: PaginationCache.Key? {
        guard let bookKey else { return nil }
        return PaginationCache.Key(book: bookKey, signature: settings.layoutSignature(columnSize: columnSize))
    }

    // MARK: - Главы

    public func chapter(at index: Int) async throws -> Chapter {
        if let cached = cache[index] {
            touch(index)
            return cached
        }
        guard document.spine.indices.contains(index) else {
            throw BookError.corrupted("нет главы \(index)")
        }
        // Одну главу могут попросить одновременно страница и предзагрузка.
        if let running = inFlight[index] { return try await running.value }

        let task = Task { [document, settings, columnSize, cacheKey, diskCache] in
            try await Self.compose(
                index: index, document: document, settings: settings,
                columnSize: columnSize, cacheKey: cacheKey, diskCache: diskCache
            )
        }
        let started = generation
        inFlight[index] = task
        defer { if generation == started { inFlight[index] = nil } }

        let chapter = try await task.value
        guard generation == started else {
            // Пока верстали, макет сменился: эта глава уже никому не нужна.
            throw CancellationError()
        }
        cache[index] = chapter
        pageCounts[index] = chapter.pages.count
        touch(index)
        evictIfNeeded()
        return chapter
    }

    /// Прогрев соседних глав: листание через границу главы не должно лагать.
    public func prefetch(around index: Int) async {
        for neighbour in [index + 1, index - 1] where document.spine.indices.contains(neighbour) {
            _ = try? await chapter(at: neighbour)
        }
    }

    // MARK: - Индексация книги

    public func knownPageCounts() -> IndexProgress {
        IndexProgress(pageCounts: pageCounts, totalChapters: document.spine.count)
    }

    /// Страницы всей книги (ARCHITECTURE §4.6, п. 3): что есть на диске — читаем,
    /// остальное верстаем по одной главе и кладём в кэш. Прерывается сменой макета
    /// и отменой задачи; повторный вызов продолжит с того же места.
    public func indexBook(onProgress: @Sendable (IndexProgress) async -> Void) async {
        let started = generation
        let total = document.spine.count
        let interval = Trace.signposter.beginInterval("Индексация книги", id: Trace.signposter.makeSignpostID(), "\(total) глав")
        defer {
            Trace.signposter.endInterval("Индексация книги", interval, "\(self.pageCounts.count) из \(total)")
            Trace.memory("после индексации")
        }

        if let key = cacheKey, let diskCache {
            for index in 0..<total where pageCounts[index] == nil {
                if let count = diskCache.pageCount(for: key, spineIndex: index) { pageCounts[index] = count }
            }
        }
        await onProgress(knownPageCounts())

        for index in 0..<total where pageCounts[index] == nil {
            guard !Task.isCancelled, generation == started else { return }
            let snapshot = (settings, columnSize, cacheKey)
            let composed = try? await Self.compose(
                index: index, document: document, settings: snapshot.0,
                columnSize: snapshot.1, cacheKey: snapshot.2, diskCache: diskCache,
                loadImages: true
            )
            guard let composed, generation == started else { return }
            pageCounts[index] = composed.pages.count
            await onProgress(knownPageCounts())
        }
    }

    // MARK: - Вёрстка

    /// Сборка главы вне актора: разбор, картинки, строка, страницы (с диска или заново).
    private nonisolated static func compose(
        index: Int,
        document: any BookDocument,
        settings: ReaderSettings,
        columnSize: CGSize,
        cacheKey: PaginationCache.Key?,
        diskCache: PaginationCache?,
        loadImages: Bool = true
    ) async throws -> Chapter {
        let signposter = Trace.signposter
        let whole = signposter.beginInterval("Вёрстка главы", id: signposter.makeSignpostID(), "глава \(index)")
        var outcome = "отменена"
        defer { signposter.endInterval("Вёрстка главы", whole, "\(outcome, privacy: .public)") }

        var step = signposter.beginInterval("Разбор", id: signposter.makeSignpostID(), "глава \(index)")
        let node = try await document.content(of: document.spine[index])
        signposter.endInterval("Разбор", step)
        try Task.checkCancellation()
        step = signposter.beginInterval("Картинки", id: signposter.makeSignpostID())
        let (images, sizes) = loadImages
            ? await Self.loadImages(in: node, document: document, columnSize: columnSize)
            : ([:], [:])
        signposter.endInterval("Картинки", step, "\(images.count)")
        step = signposter.beginInterval("Сборка строки", id: signposter.makeSignpostID())
        let typeset = AttributedBuilder(settings: settings).build(AttributedBuilder.Input(
            node: node,
            spineIndex: index,
            columnWidth: columnSize.width,
            columnHeight: columnSize.height,
            imageSizes: sizes,
            bookLanguage: document.metadata.language
        ))
        signposter.endInterval("Сборка строки", step, "\(typeset.length) символов")
        try Task.checkCancellation()

        if let cacheKey, let diskCache,
           let pages = diskCache.pages(for: cacheKey, spineIndex: index, chapterLength: typeset.length) {
            outcome = "\(pages.count) стр. из кэша"
            return Chapter(typeset: typeset, pages: pages, images: images, pagesFromCache: true)
        }
        step = signposter.beginInterval("Пагинация", id: signposter.makeSignpostID())
        let pages = Paginator().paginate(typeset, columnSize: columnSize)
        signposter.endInterval("Пагинация", step, "\(pages.count) стр.")
        if let cacheKey, let diskCache, !pages.isEmpty {
            diskCache.store(pages, for: cacheKey, spineIndex: index, chapterLength: typeset.length)
        }
        outcome = "\(pages.count) стр."
        return Chapter(typeset: typeset, pages: pages, images: images, pagesFromCache: false)
    }

    private func touch(_ index: Int) {
        order.removeAll { $0 == index }
        order.append(index)
    }

    private func evictIfNeeded() {
        while order.count > cacheLimit, let oldest = order.first {
            order.removeFirst()
            cache.removeValue(forKey: oldest)
        }
    }

    private nonisolated static func loadImages(
        in node: DocumentNode, document: any BookDocument, columnSize: CGSize
    ) async -> ([String: CGImage], [String: CGSize]) {
        var references: [ResourceRef] = []
        collectImages(node, into: &references)
        guard !references.isEmpty else { return ([:], [:]) }

        var images: [String: CGImage] = [:]
        var sizes: [String: CGSize] = [:]
        let maxPixel = max(columnSize.width, columnSize.height) * 2

        for reference in Set(references.map(\.identifier)).prefix(40) {
            guard let data = try? await document.resource(ResourceRef(reference)),
                  let source = CGImageSourceCreateWithData(data as CFData, nil)
            else { continue }
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            ]
            guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { continue }
            images[reference] = image
            sizes[reference] = CGSize(width: image.width, height: image.height)
        }
        return (images, sizes)
    }

    private nonisolated static func collectImages(_ node: DocumentNode, into result: inout [ResourceRef]) {
        switch node {
        case .image(let reference, _, _):
            result.append(reference)
        case .block(_, _, let children), .inline(_, let children):
            for child in children { collectImages(child, into: &result) }
        case .text, .rule:
            break
        }
    }
}
