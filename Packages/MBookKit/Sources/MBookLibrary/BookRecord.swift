import Foundation
import MBookDomain

/// Запись библиотеки. В MVP хранится в JSON: схема из ARCHITECTURE §6 и GRDB
/// приезжают вместе с полкой на несколько тысяч книг (M4).
public struct BookRecord: Sendable, Codable, Identifiable, Hashable {
    public var id: UUID
    public var title: String
    public var authors: [String]
    public var series: String?
    public var seriesIndex: Double?
    public var language: String?
    public var format: BookFormat
    public var fileName: String
    public var fileSize: Int
    public var contentHash: String
    public var hasCover: Bool
    public var annotation: String?
    public var addedAt: Date
    public var openedAt: Date?
    public var locator: ReadingLocator?
    public var progression: Double

    public init(
        id: UUID = UUID(),
        title: String,
        authors: [String],
        series: String? = nil,
        seriesIndex: Double? = nil,
        language: String? = nil,
        format: BookFormat,
        fileName: String,
        fileSize: Int,
        contentHash: String,
        hasCover: Bool,
        annotation: String? = nil,
        addedAt: Date = Date(),
        openedAt: Date? = nil,
        locator: ReadingLocator? = nil,
        progression: Double = 0
    ) {
        self.id = id
        self.title = title
        self.authors = authors
        self.series = series
        self.seriesIndex = seriesIndex
        self.language = language
        self.format = format
        self.fileName = fileName
        self.fileSize = fileSize
        self.contentHash = contentHash
        self.hasCover = hasCover
        self.annotation = annotation
        self.addedAt = addedAt
        self.openedAt = openedAt
        self.locator = locator
        self.progression = progression
    }

    public var authorLine: String {
        authors.isEmpty ? "Автор неизвестен" : authors.joined(separator: ", ")
    }

    /// Для сортировки: без кавычек и артиклей, в нижнем регистре.
    public var sortTitle: String {
        title.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "«»\"'“” "))
    }
}
