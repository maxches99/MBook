import CoreGraphics
import Foundation
import MBookDjVu
import MBookDomain

/// DjVu — сканы книг: как у PDF, страница — готовая картинка, глава = страница,
/// место чтения — номер страницы. Декодер свой (модуль `MBookDjVu`): при
/// открытии разбираются только заголовки, страницы рисуются по требованию.
public final class DjVuBookDocument: BookDocument, @unchecked Sendable {
    public let metadata: BookMetadata
    public let spine: [SpineItem]
    public let toc: [TOCEntry]
    public let footnotes: [String: DocumentNode] = [:]
    public let layout: BookLayout
    public let coverData: Data?
    public let djvu: DjVuDocument

    public init(data: Data, name: String?) throws {
        do {
            djvu = try DjVuDocument(data: data)
        } catch let error as DjVuError {
            throw BookError.corrupted(error.localizedDescription)
        }
        metadata = BookMetadata(
            title: name.map { ($0 as NSString).deletingPathExtension } ?? String(localized: "Без названия")
        )
        spine = (0..<djvu.pageCount).map { SpineItem(id: "page-\($0)", index: $0, characterCount: 1) }
        func convert(_ items: [DjVuOutlineItem], level: Int) -> [TOCEntry] {
            items.map { TOCEntry(title: $0.title, spineIndex: $0.pageIndex, level: level, children: convert($0.children, level: level + 1)) }
        }
        toc = convert(djvu.outline, level: 0)
        let first = djvu.info(ofPage: 0)
        // Размер страницы в пунктах — по dpi из INFO.
        let size = first.displaySize
        let points = CGSize(width: size.width * 72 / CGFloat(first.dpi), height: size.height * 72 / CGFloat(first.dpi))
        layout = .fixed(pageSize: points, spread: false)
        coverData = djvu.coverJPEG()
    }

    /// Текст страницы из скрытого слоя, если он есть: поиск по книге и цитаты
    /// берут его отсюда. Картинку страницы рисует просмотрщик.
    public func content(of item: SpineItem) async throws -> DocumentNode {
        guard djvu.pageCount > item.index, let text = djvu.text(ofPage: item.index)?.text,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .block(.section(id: nil), attrs: NodeAttributes(), children: [])
        }
        let paragraphs = text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .map { DocumentNode.block(.paragraph, attrs: NodeAttributes(), children: [.text($0)]) }
        return .block(.section(id: nil), attrs: NodeAttributes(), children: paragraphs)
    }

    public func resource(_ ref: ResourceRef) async throws -> Data {
        throw BookError.resourceMissing(ref.identifier)
    }
}
