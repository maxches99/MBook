import CoreGraphics
import Foundation
import ImageIO
import MBookDomain
import PDFKit
import UniformTypeIdentifiers

/// PDF «вашей вёрсткой» (ADR-109): обычная книга из глав, которую верстает движок
/// читалки — шрифт, кегль, темы, поиск, цитаты и чтение вслух как у EPUB. Начало каждой
/// страницы PDF — невидимый якорь `pdf-page-N`: по нему место переводится между
/// режимами. Картинки, формулы и таблицы — областью страницы, отрисованной по запросу.
public final class PDFReflowDocument: BookDocument, @unchecked Sendable {
    public let book: ReflowBook
    public let metadata: BookMetadata
    public let spine: [SpineItem]
    public let toc: [TOCEntry]
    public let footnotes: [String: DocumentNode]
    private let data: Data
    private let lock = NSLock()
    private var pdf: PDFDocument?

    public init(book: ReflowBook, data: Data, metadata: BookMetadata) {
        self.book = book
        self.data = data
        self.metadata = metadata
        spine = book.chapters.enumerated().map { index, chapter in
            SpineItem(id: "reflow-\(index)", index: index, characterCount: max(chapter.blocks.reduce(0) { $0 + $1.text.count }, 1))
        }
        toc = book.chapters.enumerated().compactMap { index, chapter in
            chapter.listed ? TOCEntry(id: "reflow-toc-\(index)", title: chapter.title, spineIndex: index) : nil
        }
        footnotes = book.notes.mapValues { spans in
            .block(.section(id: nil), attrs: NodeAttributes(), children: [.block(.paragraph, attrs: NodeAttributes(), children: Self.inlines(spans))])
        }
    }

    public func content(of item: SpineItem) async throws -> DocumentNode {
        guard book.chapters.indices.contains(item.index) else { throw BookError.resourceMissing(item.id) }
        let chapter = book.chapters[item.index]
        return .block(.section(id: nil), attrs: NodeAttributes(), children: chapter.blocks.map(Self.node))
    }

    static func node(_ block: ReflowBook.Block) -> DocumentNode {
        switch block {
        case let .paragraph(spans):
            return .block(.paragraph, attrs: NodeAttributes(), children: inlines(spans))
        case let .heading(level, spans):
            return .block(.heading(level: level), attrs: NodeAttributes(), children: inlines(spans))
        case let .image(page, x, y, width, height, anchors):
            let ref = ResourceRef("pdf-region/\(page)/\(x)/\(y)/\(width)/\(height)")
            let image = DocumentNode.image(ref, alt: nil, intrinsicSize: CGSize(width: width, height: height))
            let marks = anchors.map { DocumentNode.inline(.anchor(id: $0), children: []) }
            return .block(.figure, attrs: NodeAttributes(), children: marks.isEmpty ? [image]
                : [.block(.paragraph, attrs: NodeAttributes(), children: marks), image])
        }
    }

    static func inlines(_ spans: [ReflowBook.Span]) -> [DocumentNode] {
        spans.compactMap { span in
            if let anchor = span.anchor { return .inline(.anchor(id: anchor), children: []) }
            if let note = span.note { return .inline(.footnote(id: note), children: [.text(span.text)]) }
            guard !span.text.isEmpty else { return nil }
            var node = DocumentNode.text(span.text)
            if span.italic { node = .inline(.emphasis, children: [node]) }
            if span.bold { node = .inline(.strong, children: [node]) }
            return node
        }
    }

    /// Область страницы картинкой: вдвое крупнее пунктов, PNG — без потерь на формулах.
    public func resource(_ ref: ResourceRef) async throws -> Data {
        let parts = ref.identifier.split(separator: "/")
        guard parts.count == 6, parts[0] == "pdf-region", let page = Int(parts[1]),
              let x = Double(parts[2]), let y = Double(parts[3]), let width = Double(parts[4]), let height = Double(parts[5]) else {
            throw BookError.resourceMissing(ref.identifier)
        }
        let rendered: Data? = lock.withLock {
            if pdf == nil { pdf = PDFDocument(data: data) }
            guard let pdfPage = pdf?.page(at: page) else { return nil }
            return Self.render(pdfPage, region: CGRect(x: x, y: y, width: width, height: height))
        }
        guard let rendered else { throw BookError.resourceMissing(ref.identifier) }
        return rendered
    }

    static func render(_ page: PDFPage, region: CGRect, scale: CGFloat = 2) -> Data? {
        let box = page.bounds(for: .cropBox)
        let size = CGSize(width: (region.width * scale).rounded(), height: (region.height * scale).rounded())
        guard size.width >= 1, size.height >= 1, size.width * size.height < 40_000_000,
              let context = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(origin: .zero, size: size))
        context.scaleBy(x: scale, y: scale)
        // Область — от левого верхнего угла страницы; PDF рисуется от левого нижнего.
        context.translateBy(x: -region.minX, y: -(box.height - region.maxY))
        page.draw(with: .cropBox, to: context)
        guard let image = context.makeImage() else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? output as Data : nil
    }

    // MARK: - Сборка

    /// Собрать книгу из PDF: страницы со своим текстом — через PDFKit, без него — `scanPage`
    /// (распознанный текст, ADR-062); нет и его — страница ляжет картинкой.
    public static func build(data: Data, scanPage: (Int, CGSize) -> ReflowPage?,
                             progress: ((Double) -> Void)? = nil) throws -> ReflowBook {
        guard let document = PDFDocument(data: data) else { throw BookError.corrupted(String(localized: "PDF не открывается")) }
        var pages: [ReflowPage] = []
        let count = document.pageCount
        for index in 0..<count {
            try Task.checkCancellation()
            autoreleasepool {
                guard let page = document.page(at: index) else { return }
                if let native = PDFTextExtractor.page(page, index: index) {
                    pages.append(native)
                } else {
                    let size = page.bounds(for: .cropBox).size
                    pages.append(scanPage(index, size) ?? ReflowPage(index: index, size: size, lines: []))
                }
            }
            progress?(Double(index + 1) / Double(max(count, 1)))
        }
        return ReflowAssembler.assemble(pages, outline: PDFTextExtractor.outline(document))
    }

    /// Сколько страниц со своим текстом из пробы (до 8, поровну по книге) — у скана 0.
    public static func nativeTextShare(data: Data) -> Double {
        guard let document = PDFDocument(data: data), document.pageCount > 0 else { return 0 }
        let count = document.pageCount
        let probes = Set((0..<min(8, count)).map { $0 * count / min(8, count) })
        let withText = probes.filter { PDFTextExtractor.hasText(document.page(at: $0)?.string) }.count
        return Double(withText) / Double(probes.count)
    }
}
