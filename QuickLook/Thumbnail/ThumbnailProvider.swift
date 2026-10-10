import CoreGraphics
import MBookDomain
import MBookFormats
import QuickLookThumbnailing

/// Обложки книг вместо значков в «Файлах» и Finder (ADR-070). Один код на iOS и macOS.
/// Памяти у расширения в обрез: `BookGlancer` читает только сведения и файл обложки,
/// а обложка раскодируется сразу в запрошенный размер.
final class ThumbnailProvider: QLThumbnailProvider {
    override func provideThumbnail(for request: QLFileThumbnailRequest,
                                   _ handler: @escaping (QLThumbnailReply?, (any Error)?) -> Void) {
        let side = Int((max(request.maximumSize.width, request.maximumSize.height) * request.scale).rounded(.up))
        let image: CGImage
        do {
            image = try Self.thumbnail(for: request.fileURL, side: side)
        } catch {
            // Ошибка — система покажет обычный значок файла.
            handler(nil, error)
            return
        }
        let size = Self.fit(CGSize(width: image.width, height: image.height), in: request.maximumSize)
        handler(QLThumbnailReply(contextSize: size) { context in
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(origin: .zero, size: size))
            return true
        }, nil)
    }

    /// Обложка книги; нет её — обложка из названия, как на полке. У документов Word и
    /// LibreOffice без встроенной миниатюры — значок: «обложка» из названия там не к месту.
    static func thumbnail(for url: URL, side: Int) throws -> CGImage {
        let glance = try BookGlancer.glance(url: url, coverSide: side)
        if let cover = glance.coverData.flatMap({ GlanceCover.image($0, maxPixelSize: side) }) { return cover }
        guard ![.docx, .odt].contains(glance.format),
              let generated = GlanceCover.titleCover(title: glance.metadata.title,
                                                     author: glance.metadata.authors.joined(separator: ", "),
                                                     maxPixelSize: side)
        else { throw CocoaError(.fileReadCorruptFile) }
        return generated
    }

    /// Картинка целиком в `bounds`, с её пропорциями.
    static func fit(_ size: CGSize, in bounds: CGSize) -> CGSize {
        guard size.width > 0, size.height > 0 else { return bounds }
        let scale = min(bounds.width / size.width, bounds.height / size.height)
        return CGSize(width: (size.width * scale).rounded(), height: (size.height * scale).rounded())
    }
}
