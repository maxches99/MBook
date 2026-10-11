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
    private var inFlight: [Int: (task: Task<Chapter, Error>, revision: Int)] = [:]
    private var pageCounts: [Int: Int] = [:]
    /// Перевод под абзацем (ADR-050): как вставлять и что уже переведено по главам.
    private var interlinear: InterlinearLayout?
    private var translations: [Int: (units: [String: String], hidden: Set<String>)] = [:]
    /// Подсказки над словами (ADR-065): включён ли режим. Подсказки — не часть вёрстки,
    /// вёрстке важно одно: оставлять ли под них место между строками.
    private var wordWise = false
    /// Растёт у главы, когда пришёл её перевод: сверстанное раньше — устарело.
    private var revisions: [Int: Int] = [:]
    /// Подписка на нехватку памяти: соседние главы можно сверстать заново, а вот держать их нельзя.
    private var pressure: MemoryPressure.Token?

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

    /// Подписка ставится при первой сверстанной главе: из синхронного `init` актора до себя не дотянуться.
    private func observePressure() {
        guard pressure == nil else { return }
        pressure = MemoryPressure.shared.observe { [weak self] _ in
            guard let self else { return }
            Task { await self.trimCache() }
        }
    }

    /// Оставить только последнюю запрошенную главу — ту, что на экране. Остальные (соседи,
    /// прогретые заранее) вернутся по первому запросу: с диска, из кэша пагинации, за десятки мс.
    func trimCache() {
        guard let keep = order.last else { return }
        cache = cache.filter { $0.key == keep }
        order = [keep]
    }

    var cachedChapters: [Int] { order }

    /// Новые настройки. Пересборка — только если изменилось то, что влияет на разбивку.
    @discardableResult
    public func update(settings: ReaderSettings, columnSize: CGSize) -> Bool {
        let relayout = settings.layout != self.settings.layout || columnSize != self.columnSize
        self.settings = settings
        guard relayout else { return false }
        self.columnSize = columnSize
        resetLayout()
        return true
    }

    /// Режим перевода включили, выключили или сменили язык, место вставки, вид:
    /// макет другой, сверстанное выбрасывается. Переводы глав остаются, если
    /// сменился только вид, — ключи те же.
    @discardableResult
    public func update(interlinear: InterlinearLayout?) -> Bool {
        guard interlinear != self.interlinear else { return false }
        if interlinear?.targetLanguage != self.interlinear?.targetLanguage
            || interlinear?.granularity != self.interlinear?.granularity {
            translations.removeAll()
        }
        self.interlinear = interlinear
        resetLayout()
        return true
    }

    /// Режим подсказок включили или выключили: межстрочный интервал другой, значит и
    /// страницы другие — сверстанное выбрасывается, кэш на диске берётся из другого
    /// макета (сигнатура получает `|ww`). Смена самих подсказок сюда не приходит.
    @discardableResult
    public func update(wordWise: Bool) -> Bool {
        guard wordWise != self.wordWise else { return false }
        self.wordWise = wordWise
        resetLayout()
        return true
    }

    /// Пришёл перевод главы (или читатель скрыл/показал абзац): глава
    /// перевёрстывается при следующем запросе. Место чтения держится за
    /// смещение в оригинале, которое от вставок не зависит.
    public func setTranslations(_ units: [String: String], hidden: Set<String>, forChapter index: Int) {
        translations[index] = (units, hidden)
        revisions[index, default: 0] += 1
        cache.removeValue(forKey: index)
        order.removeAll { $0 == index }
        pageCounts[index] = nil
    }

    private func resetLayout() {
        generation += 1
        cache.removeAll()
        order.removeAll()
        for running in inFlight.values { running.task.cancel() }
        inFlight.removeAll()
        pageCounts.removeAll()
    }

    public var currentColumnSize: CGSize { columnSize }

    private var cacheKey: PaginationCache.Key? {
        guard let bookKey else { return nil }
        var signature = settings.layoutSignature(columnSize: columnSize)
        if let interlinear { signature += "|" + interlinear.signature }
        if wordWise { signature += "|ww\(WordWiseLayout.signatureVersion)" }
        return PaginationCache.Key(book: bookKey, signature: signature)
    }

    private func insert(for index: Int) -> InterlinearInsert? {
        interlinear.map { layout in
            InterlinearInsert(
                layout: layout,
                translations: translations[index]?.units ?? [:],
                hidden: translations[index]?.hidden ?? []
            )
        }
    }

    /// Куски главы для перевода — те же, по которым вёрстка будет искать перевод.
    public func translationUnits(at index: Int, granularity: TranslationGranularity) async throws -> [String] {
        guard document.spine.indices.contains(index) else { return [] }
        return try await Self.units(
            index: index, document: document, settings: settings, columnSize: columnSize, granularity: granularity
        )
    }

    private nonisolated static func units(
        index: Int, document: any BookDocument, settings: ReaderSettings, columnSize: CGSize,
        granularity: TranslationGranularity
    ) async throws -> [String] {
        let node = try await document.content(of: document.spine[index])
        return AttributedBuilder(settings: settings).translationUnits(AttributedBuilder.Input(
            node: node,
            spineIndex: index,
            columnWidth: columnSize.width,
            columnHeight: columnSize.height,
            bookLanguage: document.metadata.language
        ), granularity: granularity)
    }

    // MARK: - Главы

    public func chapter(at index: Int) async throws -> Chapter {
        observePressure()
        if let cached = cache[index] {
            touch(index)
            return cached
        }
        guard document.spine.indices.contains(index) else {
            throw BookError.corrupted("нет главы \(index)")
        }
        let revision = revisions[index, default: 0]
        // Одну главу могут попросить одновременно страница и предзагрузка.
        if let running = inFlight[index], running.revision == revision {
            let chapter = try await running.task.value
            // Пока ждали, пришёл перевод: верстаем заново.
            return revisions[index, default: 0] == revision ? chapter : try await self.chapter(at: index)
        }

        let task = Task { [document, settings, columnSize, cacheKey, diskCache, insert = insert(for: index), wordWise] in
            try await Self.compose(
                index: index, document: document, settings: settings,
                columnSize: columnSize, cacheKey: cacheKey, diskCache: diskCache, interlinear: insert,
                wordWise: wordWise
            )
        }
        let started = generation
        inFlight[index] = (task, revision)
        defer {
            if generation == started, inFlight[index]?.revision == revision { inFlight[index] = nil }
        }

        let chapter = try await task.value
        guard generation == started else {
            // Пока верстали, макет сменился: эта глава уже никому не нужна.
            throw CancellationError()
        }
        guard revisions[index, default: 0] == revision else {
            // Пока верстали, пришёл перевод главы — сверстанное без него не нужно.
            return try await self.chapter(at: index)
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
            let snapshot = (settings, columnSize, cacheKey, insert(for: index))
            let wordWise = wordWise
            let composed = try? await Self.compose(
                index: index, document: document, settings: snapshot.0,
                columnSize: snapshot.1, cacheKey: snapshot.2, diskCache: diskCache,
                interlinear: snapshot.3, wordWise: wordWise, loadImages: true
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
        interlinear: InterlinearInsert? = nil,
        wordWise: Bool = false,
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
            bookLanguage: document.metadata.language,
            interlinear: interlinear,
            wordWise: wordWise
        ))
        signposter.endInterval("Сборка строки", step, "\(typeset.length) символов")
        try Task.checkCancellation()
        if settings.footnotePlacement == .bottom {
            step = signposter.beginInterval("Сноски", id: signposter.makeSignpostID())
            typeset.footnoteArea = await Self.footnoteArea(
                for: typeset, document: document, settings: settings, columnSize: columnSize
            )
            signposter.endInterval("Сноски", step, "\(typeset.footnoteArea?.bodies.count ?? 0)")
            try Task.checkCancellation()
        }

        if let cacheKey, let diskCache,
           let cached = diskCache.pages(for: cacheKey, spineIndex: index, chapterLength: typeset.length,
                                        fingerprint: typeset.interlinearFingerprint) {
            // Кэш хранит только место под сноски; сами куски выводятся заново.
            let pages = FootnoteFlow.restore(cached, chapter: typeset, columnHeight: columnSize.height)
            outcome = "\(pages.count) стр. из кэша"
            return Chapter(typeset: typeset, pages: pages, images: images, pagesFromCache: true)
        }
        step = signposter.beginInterval("Пагинация", id: signposter.makeSignpostID())
        let pages = Paginator().paginate(typeset, columnSize: columnSize)
        signposter.endInterval("Пагинация", step, "\(pages.count) стр.")
        if let cacheKey, let diskCache, !pages.isEmpty {
            diskCache.store(pages, for: cacheKey, spineIndex: index, chapterLength: typeset.length,
                            fingerprint: typeset.interlinearFingerprint)
        }
        outcome = "\(pages.count) стр."
        return Chapter(typeset: typeset, pages: pages, images: images, pagesFromCache: false)
    }

    /// Тела сносок главы для низа страницы (ADR-084): все сноски главы одним
    /// запросом — у EPUB файл сносок разбирается один раз, а не на каждую.
    private nonisolated static func footnoteArea(
        for typeset: TypesetChapter, document: any BookDocument, settings: ReaderSettings, columnSize: CGSize
    ) async -> FootnoteArea? {
        var labels: [String: String] = [:]
        var order: [String] = []
        for marker in FootnoteArea.markers(in: typeset) where labels[marker.id] == nil {
            labels[marker.id] = marker.label
            order.append(marker.id)
        }
        guard !order.isEmpty else { return nil }
        let nodes = await document.footnotes(order)
        guard !nodes.isEmpty else { return nil }
        return FootnoteArea.make(
            nodes: nodes, labels: labels, settings: settings,
            columnWidth: columnSize.width, language: document.metadata.language
        )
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
        case .text, .rule, .math:
            break
        }
    }
}
