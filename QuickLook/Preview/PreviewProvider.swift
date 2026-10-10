import CoreGraphics
import MBookDomain
import MBookFormats
import UniformTypeIdentifiers
#if os(macOS)
import QuickLookUI
#else
import QuickLook
#endif

/// Предпросмотр книги по пробелу в Finder и долгим нажатием в «Файлах» (ADR-070):
/// обложка, название, авторы, серия, формат, язык, число глав и аннотация. Предпросмотр
/// «по данным» — HTML, который рисует сама система; обложка — вложением `cid:cover.jpg`.
final class PreviewProvider: QLPreviewProvider, QLPreviewingController {
    /// Обложка в предпросмотре — не больше этого по длинной стороне, в пикселях.
    static let coverSide = 800

    func providePreview(for request: QLFilePreviewRequest) async throws -> QLPreviewReply {
        let glance = try BookGlancer.glance(url: request.fileURL, coverSide: Self.coverSide)
        let cover = glance.coverData
            .flatMap { GlanceCover.image($0, maxPixelSize: Self.coverSide) }
            .flatMap { GlanceCover.jpeg($0) }
        let coverName = "cover.jpg"
        let html = GlancePage.html(glance, coverName: cover == nil ? nil : coverName)
        let reply = QLPreviewReply(dataOfContentType: .html, contentSize: CGSize(width: 720, height: 900)) { reply in
            reply.stringEncoding = .utf8
            if let cover {
                reply.attachments = [coverName: QLPreviewReplyAttachment(data: cover, contentType: .jpeg)]
            }
            return Data(html.utf8)
        }
        reply.title = glance.metadata.title
        return reply
    }
}
