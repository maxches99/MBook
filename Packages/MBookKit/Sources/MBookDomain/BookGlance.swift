import Foundation

/// Сведения о книге без её открытия — для миниатюр и предпросмотра в «Файлах» и
/// Finder (ADR-070). У расширений Quick Look жёсткий предел памяти: читается только
/// нужное — заголовки, описание и файл обложки; книга не верстается и целиком не
/// распаковывается. Собирает `BookGlancer` (MBookFormats).
public struct BookGlance: Sendable, Equatable {
    public var format: BookFormat
    public var metadata: BookMetadata
    /// Число глав (по оглавлению, иначе по файлам или секциям); nil — дёшево не узнать.
    public var chapterCount: Int?
    /// Число страниц — у книг-картинок (комиксы, DjVu).
    public var pageCount: Int?
    /// Обложка как она лежит в книге (JPEG, PNG…), без раскодирования.
    public var coverData: Data?

    public init(format: BookFormat, metadata: BookMetadata, chapterCount: Int? = nil, pageCount: Int? = nil,
                coverData: Data? = nil) {
        self.format = format
        self.metadata = metadata
        self.chapterCount = chapterCount
        self.pageCount = pageCount
        self.coverData = coverData
    }
}
