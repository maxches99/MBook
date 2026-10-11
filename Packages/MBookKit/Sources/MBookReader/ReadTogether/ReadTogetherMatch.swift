import Foundation
import MBookDomain
import MBookLibrary

/// Есть ли у участника книга сессии (ADR-100). id книг у всех свои, поэтому сначала —
/// SHA-256 файла, как у Handoff и синхронизации; не нашлось — та же книга по названию и
/// автору (`BookMatching`, как у «Хочу прочитать»): другая редакция или формат. Место
/// тогда переносится по доле книги, а не по смещению.
public enum ReadTogetherMatch: Hashable, Sendable {
    case same(BookRecord)
    case similar(BookRecord)
    case missing

    public var record: BookRecord? {
        switch self {
        case .same(let record), .similar(let record): record
        case .missing: nil
        }
    }

    public var availability: ReadTogetherAvailability {
        switch self {
        case .same: .same
        case .similar: .similar
        case .missing: .missing
        }
    }

    public static func find(_ book: ReadTogetherBook, in records: [BookRecord]) -> ReadTogetherMatch {
        let readable = records.filter { ReadTogetherFilePolicy.isReadTogether($0.format) && $0.isArticle != true }
        if let same = readable.first(where: { $0.contentHash == book.contentHash }) { return .same(same) }
        let key = BookMatching.Key(title: book.title, authors: book.authors)
        let candidates = readable.filter { BookMatching.matches(key, BookMatching.key($0)) }
        // Из нескольких редакций — того же формата и ближайшего размера: у неё
        // главы скорее совпадут с главами ведущего.
        let best = candidates.min { lhs, rhs in
            let l = (lhs.format.rawValue == book.format ? 0 : 1, abs(lhs.fileSize - book.fileSize))
            let r = (rhs.format.rawValue == book.format ? 0 : 1, abs(rhs.fileSize - book.fileSize))
            return l < r
        }
        return best.map(ReadTogetherMatch.similar) ?? .missing
    }
}

/// Можно ли отправить файл книги участнику, у которого её нет.
public enum ReadTogetherFilePolicy {
    /// Сколько отдаём через SharePlay. Обмен вложениями сессии рассчитан на небольшие
    /// файлы, а книга в EPUB или FB2 — обычно единицы мегабайт; больше — через
    /// «Поделиться книгой с заметками» (`.mbookshare`), AirDrop или Почту.
    public static let sizeLimit = 30 * 1024 * 1024

    public enum Verdict: Hashable, Sendable {
        case allowed
        case tooLarge
        /// Формат, который читается вместе только с файлом у каждого: сканы, комиксы,
        /// аудиокниги — их сессия не листает.
        case unsupported
    }

    /// Книги, которые листаются вместе: вёрстка по тексту, место — `ReadingLocator`.
    public static func isReadTogether(_ format: BookFormat) -> Bool {
        switch format {
        case .epub, .fb2, .txt, .html, .md, .rtf, .docx, .odt, .doc, .mobi: true
        case .cbz, .cbr, .cb7, .cbt, .pdf, .djvu, .audio: false
        }
    }

    /// Файл открыт в читалке — значит, без DRM (защищённую книгу читалка не открывает,
    /// ADR-005): отдать его можно, если формат открытый и размер разумный.
    public static func verdict(for record: BookRecord) -> Verdict {
        guard isReadTogether(record.format) else { return .unsupported }
        return record.fileSize <= sizeLimit ? .allowed : .tooLarge
    }
}

/// Книга сессии из записи полки.
extension ReadTogetherBook {
    public init(record: BookRecord) {
        self.init(contentHash: record.contentHash, title: record.title, authors: record.authors,
                  format: record.format.rawValue, fileSize: record.fileSize)
    }
}
