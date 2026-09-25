import CoreGraphics
import Foundation
import ImageIO
import MBookDomain
import PDFKit
import UniformTypeIdentifiers

/// PDF не верстается: страницы показывает PDFKit, как книги-макеты. Здесь —
/// то, что нужно библиотеке: название, автор, обложка-первая страница, число
/// страниц (глава = страница: место чтения — номер страницы).
public final class PDFBookDocument: BookDocument, @unchecked Sendable {
    public let metadata: BookMetadata
    public let spine: [SpineItem]
    public let toc: [TOCEntry]
    public let footnotes: [String: DocumentNode] = [:]
    public let layout: BookLayout
    public let coverData: Data?
    public let data: Data

    public init(data: Data, name: String?) throws {
        guard let document = PDFDocument(data: data) else { throw BookError.corrupted(String(localized: "PDF не открывается")) }
        if document.isEncrypted, document.isLocked { throw BookError.drmProtected }
        self.data = data
        let attributes = document.documentAttributes ?? [:]
        let title = (attributes[PDFDocumentAttribute.titleAttribute] as? String)?.trimmingCharacters(in: .whitespaces)
        let author = (attributes[PDFDocumentAttribute.authorAttribute] as? String)?.trimmingCharacters(in: .whitespaces)
        metadata = BookMetadata(
            title: title?.isEmpty == false ? title! : (name.map { ($0 as NSString).deletingPathExtension } ?? String(localized: "Без названия")),
            authors: author?.isEmpty == false ? [author!] : []
        )
        let pages = max(document.pageCount, 1)
        spine = (0..<pages).map { SpineItem(id: "page-\($0)", index: $0, characterCount: 1) }
        func outline(_ node: PDFOutline?, level: Int) -> [TOCEntry] {
            guard let node else { return [] }
            return (0..<node.numberOfChildren).compactMap { index in
                guard let child = node.child(at: index) else { return nil }
                let page = child.destination?.page.map { document.index(for: $0) } ?? 0
                return TOCEntry(title: child.label ?? String(localized: "Страница \(page + 1)"), spineIndex: page, level: level,
                                children: outline(child, level: level + 1))
            }
        }
        toc = outline(document.outlineRoot, level: 0)
        let first = document.page(at: 0)
        layout = .fixed(pageSize: first?.bounds(for: .mediaBox).size, spread: false)
        coverData = first.flatMap(Self.render)
    }

    public func content(of item: SpineItem) async throws -> DocumentNode {
        .block(.section(id: nil), attrs: NodeAttributes(), children: [])
    }

    public func resource(_ ref: ResourceRef) async throws -> Data {
        throw BookError.resourceMissing(ref.identifier)
    }

    /// Первая страница картинкой — обложка полки.
    static func render(_ page: PDFPage) -> Data? {
        let bounds = page.bounds(for: .mediaBox)
        let scale = 600 / max(bounds.width, bounds.height)
        let size = CGSize(width: bounds.width * scale, height: bounds.height * scale)
        guard size.width > 1, let context = CGContext(
            data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(origin: .zero, size: size))
        context.scaleBy(x: scale, y: scale)
        page.draw(with: .mediaBox, to: context)
        guard let image = context.makeImage() else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? output as Data : nil
    }
}
