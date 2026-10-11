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
    /// Когда место чтения сдвинули. Не то же, что `openedAt`: открыть книгу и
    /// закрыть, не листая, — не повод считать своё место свежее, чем на Mac.
    public var progressUpdatedAt: Date?
    /// Место чтения пришло с другого устройства — его имя, пока здесь не почитали.
    public var syncedFrom: String?
    /// Отмечена прочитанной на экране «Конец книги»: когда, оценка 1–5, пара слов.
    public var finishedAt: Date?
    public var rating: Int?
    public var review: String?
    /// Когда меняли оценку, отзыв или отметку «прочитано» — для синхронизации.
    public var reviewUpdatedAt: Date?
    /// Откуда книгу скачали по ссылке — по нему проверяются обновления
    /// (незаконченный фанфик, самиздат, который дописывают).
    public var sourceURL: URL?
    /// Когда источник проверяли в последний раз и что там нашлось.
    public var sourceCheckedAt: Date?
    /// Сколько глав было опубликовано на странице источника, когда книгу
    /// скачали (AO3: счётчик `5/?`). Обновление ищется по нему, не скачивая файл.
    public var sourceChapters: Int?
    /// Статья с сайта, сохранённая «прочитать позже»: источник — страница, но
    /// обновлений у неё не ищем.
    public var isArticle: Bool?
    /// Лента RSS/Atom, из которой пришла статья или выпуск (ADR-067): по ней чистится
    /// устаревшее и считаются непрочитанные. nil — не из ленты.
    public var feedID: UUID?
    /// Та же книга на другом языке — для параллельного чтения.
    public var pairedBookID: UUID?
    /// Имя файла, с которым книгу добавили: KOReader может опознавать книги по
    /// нему (kosync, способ «Filename»). У книг, добавленных раньше, его нет.
    public var originalFileName: String?
    /// Листать справа налево (манга). Проставляется при импорте из файла, меняется
    /// вручную; nil — у записей старых версий: как скажет файл.
    public var rightToLeft: Bool?
    /// Аудиоверсия этой книги — для «Слушать с этого места» и обратно.
    /// Ставится у текстовой книги; у аудиокниги текст ищется по обратной ссылке.
    public var audiobookID: UUID?
    /// Аудиокнига: чтец и длительность, секунды.
    public var narrator: String?
    public var audioDuration: Double?
    /// EPUB 3 со встроенной озвучкой (Media Overlays, ADR-078): значок на полке.
    public var hasMediaOverlay: Bool?
    /// ISBN из метаданных файла (EPUB `dc:identifier`, FB2 `publish-info/isbn`):
    /// по нему книга узнаётся в «Хочу прочитать» и в импорте истории чтения.
    public var isbn: String?
    /// Идентификатор книги из файла (`unique-identifier` EPUB, `document-info/id` FB2) —
    /// по нему «Дубликаты и старые версии» узнают ту же книгу под другим названием (ADR-077).
    /// У книг, добавленных раньше, его нет, пока их не сравнили.
    public var bookIdentifier: String?
    /// Нарезка на главы, в которой сохранены места (`BookDocument.spineVersion`);
    /// nil — исходная. Другая у открытой книги — места переносятся (ADR-061).
    public var spineVersion: Int?
    /// Год первой публикации и жанры с тегами — из FantLab или Open Library
    /// («Найти сведения», ADR-059) или вписанные вручную.
    public var year: Int?
    public var tags: [String]?
    /// Файл книги выгружен в облако (папку синхронизации в iCloud Drive), на
    /// устройстве — только запись, обложка и заметки. Вернётся при открытии.
    public var offloadedAt: Date?
    /// Откуда скачана, если по записи этого не видно: каталог OPDS или источник по
    /// правилам (ADR-082). nil — по `sourceURL` и отметкам статьи, см. `source`.
    public var origin: BookSource?
    /// Ревизия разметки глав, в которой сохранены места (ADR-085); nil — главы как в файле.
    public var chaptersRevision: UUID?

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

    /// Дочитана: отмечена вручную или прочитана почти до конца (там обычно
    /// благодарности и реклама).
    /// Проверять ли источник на новую версию: книги по ссылке — да, статьи — нет.
    public var checksSource: Bool { sourceURL != nil && isArticle != true }
    public var isOffloaded: Bool { offloadedAt != nil }
    /// Ключ кэшей, которые держатся за главы (пагинация, переводы, пересказы):
    /// хеш файла, а при своей разметке глав — ещё и её ревизия (ADR-085).
    public var layoutKey: String { chaptersRevision.map { "\(contentHash)-\($0.uuidString.prefix(8))" } ?? contentHash }
    public var isComic: Bool { [.cbz, .cbr, .cb7, .cbt].contains(format) }

    public var isFinished: Bool { finishedAt != nil || progression >= Shelf.finishedThreshold }

    public var authorLine: String {
        authors.isEmpty ? String(localized: "Автор неизвестен") : authors.joined(separator: ", ")
    }

    /// Для сортировки: без кавычек и артиклей, в нижнем регистре.
    public var sortTitle: String {
        title.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "«»\"'“” "))
    }
}
