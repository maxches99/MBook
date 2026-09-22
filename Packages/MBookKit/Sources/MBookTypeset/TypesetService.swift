import CoreGraphics
import Foundation
import ImageIO
import MBookDomain

/// Вёрстка книги: держит сверстанные главы, страницы и картинки.
/// Актор, потому что дёргается и из UI, и из фоновых задач предзагрузки.
public actor TypesetService {
    public struct Chapter: Sendable {
        public let typeset: TypesetChapter
        public let pages: [PageBox]
        public let images: [String: CGImage]
    }

    private let document: any BookDocument
    private var settings: ReaderSettings
    private var columnSize: CGSize
    private var cache: [Int: Chapter] = [:]
    private var order: [Int] = []
    private let cacheLimit = 4

    public init(document: any BookDocument, settings: ReaderSettings, columnSize: CGSize) {
        self.document = document
        self.settings = settings
        self.columnSize = columnSize
    }

    public func update(settings: ReaderSettings, columnSize: CGSize) {
        guard settings != self.settings || columnSize != self.columnSize else { return }
        self.settings = settings
        self.columnSize = columnSize
        cache.removeAll()
        order.removeAll()
    }

    public var currentColumnSize: CGSize { columnSize }

    public func chapter(at index: Int) async throws -> Chapter {
        if let cached = cache[index] {
            touch(index)
            return cached
        }
        guard document.spine.indices.contains(index) else {
            throw BookError.corrupted("нет главы \(index)")
        }

        let node = try await document.content(of: document.spine[index])
        let (images, sizes) = await loadImages(in: node)
        let builder = AttributedBuilder(settings: settings)
        let typeset = builder.build(AttributedBuilder.Input(
            node: node,
            spineIndex: index,
            columnWidth: columnSize.width,
            columnHeight: columnSize.height,
            imageSizes: sizes,
            bookLanguage: document.metadata.language
        ))
        let pages = Paginator().paginate(typeset, columnSize: columnSize)
        let chapter = Chapter(typeset: typeset, pages: pages, images: images)

        cache[index] = chapter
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

    private func loadImages(in node: DocumentNode) async -> ([String: CGImage], [String: CGSize]) {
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

    private nonisolated func collectImages(_ node: DocumentNode, into result: inout [ResourceRef]) {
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
