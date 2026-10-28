import Foundation
import MBookFormats

/// Собранное по тексту оглавление PDF и DjVu (ADR-113) — файлом рядом с книгой, как атлас
/// и слои заметок: оно правится руками, поэтому это данные читателя, а не кэш, и
/// попадает в резервную копию (ADR-095) вместе с папкой книги.
extension LibraryStore {
    func autoTOCURL(_ bookID: UUID) -> URL {
        bookDirectory(bookID).appendingPathComponent(AutoTOC.fileName)
    }

    public func autoTOC(for bookID: UUID) -> AutoTOC? {
        AutoTOC.decode(try? Data(contentsOf: autoTOCURL(bookID)))
    }

    /// nil — оглавления нет, файл удаляется.
    public func saveAutoTOC(_ toc: AutoTOC?, for bookID: UUID) {
        let url = autoTOCURL(bookID)
        guard let toc, let data = try? toc.encoded() else {
            try? FileManager.default.removeItem(at: url)
            return
        }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }
}
