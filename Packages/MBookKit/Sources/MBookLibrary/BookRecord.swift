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
    /// Комиксы и манга (ADR-092): издатель, кто что делал (сценарий, рисунок, тушь…),
    /// возрастной рейтинг как у источника или ComicInfo («Teen», «Mature 17+»).
    public var publisher: String?
    public var credits: [BookCredit]?
    public var ageRating: String?
    /// Файл книги выгружен в облако (папку синхронизации в iCloud Drive), на
    /// устройстве — только запись, обложка и заметки. Вернётся при открытии.
    public var offloadedAt: Date?
    /// Откуда скачана, если по записи этого не видно: каталог OPDS или источник по
    /// правилам (ADR-082). nil — по `sourceURL` и отметкам статьи, см. `source`.
    public var origin: BookSource?
    /// Глава серии с источника по правилам (ADR-115): по ней экран серии на полке знает,
    /// откуда дозагрузить недостающее, а карточка серии источника — что уже на полке.
    public var seriesOrigin: SeriesOrigin?
    /// «Дочитать к дате» (ADR-088) и когда его ставили, меняли или снимали — для синхронизации.
    public var deadline: ReadingDeadline?
    public var deadlineUpdatedAt: Date?
    /// Ревизия разметки глав, в которой сохранены места (ADR-085); nil — главы как в файле.
    public var chaptersRevision: UUID?
    /// Производный слой текста, в котором сохранены места (ADR-109): PDF «вашей вёрсткой»
    /// и/или «Исправить текст» — отпечаток тумблеров; nil — текст как в файле.
    public var textLayer: String?
    /// Бумажное издание (ADR-097): отметки «это место — страница N»; синхронизируется объединением.
    public var paperEdition: PaperEdition?
    /// Прочтения книги (ADR-099): начала и концы, по которым сессии, цитаты и закладки
    /// раскладываются на «тогда» и «сейчас». nil — книгу ни разу не перечитывали явно:
    /// прочтения выводятся из дат на лету (`ReadingPasses.resolve`). Когда меняли — для синхронизации.
    public var readingPasses: [ReadingPass]?
    public var readingPassesUpdatedAt: Date?
    /// Научные сведения (ADR-118): тип, DOI, arXiv, журнал, том, выпуск, страницы. Год и
    /// издательство — в `year` и `publisher`. Когда их правили — для синхронизации.
    public var scholarly: ScholarlyMetadata?
    public var scholarlyUpdatedAt: Date?
    /// «Что почитать» (ADR-121): «Не сейчас» — до даты, «Не интересно» — насовсем; когда
    /// ставили или снимали — для синхронизации.
    public var readNextMark: ReadNextMark?
    public var readNextMarkUpdatedAt: Date?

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
    /// И слой текста (ADR-109): исправленный текст — другие страницы и смещения.
    public var layoutKey: String {
        let base = chaptersRevision.map { "\(contentHash)-\($0.uuidString.prefix(8))" } ?? contentHash
        return textLayer.map { "\(base)-\($0)" } ?? base
    }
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

/// Участник работы над комиксом: роль и имя. Роль — строкой (`CreditRole.rawValue`),
/// чтобы запись с ролью из будущей версии читалась и старой.
public struct BookCredit: Sendable, Codable, Hashable {
    public var role: String
    public var name: String

    public init(role: CreditRole, name: String) {
        self.role = role.rawValue
        self.name = name
    }

    public var kind: CreditRole? { CreditRole(rawValue: role) }
}

/// Роли в комиксе — те же, что в ComicInfo.xml (`Writer`, `Penciller`…), плюс
/// «рисунок» целиком у манги, где художник и карандаш, и тушь.
public enum CreditRole: String, Sendable, CaseIterable, Codable {
    case writer, artist, penciller, inker, colorist, letterer, coverArtist, editor, translator

    public var title: String {
        switch self {
        case .writer: String(localized: "Сценарий")
        case .artist: String(localized: "Рисунок")
        case .penciller: String(localized: "Карандаш")
        case .inker: String(localized: "Тушь")
        case .colorist: String(localized: "Цвет")
        case .letterer: String(localized: "Леттеринг")
        case .coverArtist: String(localized: "Обложка")
        case .editor: String(localized: "Редактор")
        case .translator: String(localized: "Перевод")
        }
    }

    /// Элемент ComicInfo.xml, куда пишется роль; у «рисунка» и перевода своих нет.
    public var comicInfoElement: String? {
        switch self {
        case .writer: "Writer"
        case .artist, .penciller: "Penciller"
        case .inker: "Inker"
        case .colorist: "Colorist"
        case .letterer: "Letterer"
        case .coverArtist: "CoverArtist"
        case .editor: "Editor"
        case .translator: "Translator"
        }
    }

    /// Роль по подписи источника: Metron «Writer», ComicVine «penciler», AniList
    /// «Story & Art», MangaUpdates «Author». Несколько ролей в одной подписи — все.
    public static func parse(_ label: String) -> [CreditRole] {
        var text = label.lowercased()
        // «Story & Art (vols 1-41)» — роль на части томов, годится; «Translator (French)»,
        // «Lettering (English)» — участники чужого издания, не нужны.
        while let open = text.firstIndex(of: "("), let close = text[open...].firstIndex(of: ")") {
            let inner = text[text.index(after: open)..<close].trimmingCharacters(in: .whitespaces)
            guard inner.hasPrefix("vol") || inner.hasPrefix("ch") else { return [] }
            text.removeSubrange(open...close)
        }
        text = text.trimmingCharacters(in: .whitespaces)
        if text.contains("story & art") || text.contains("story and art") { return [.writer, .artist] }
        var result: [CreditRole] = []
        func add(_ role: CreditRole) { if !result.contains(role) { result.append(role) } }
        for part in text.components(separatedBy: CharacterSet(charactersIn: ",/&")).map({ $0.trimmingCharacters(in: .whitespaces) }) {
            switch part {
            case "writer", "script", "scripter", "story", "plot", "plotter", "author", "original story", "original creator", "adapter":
                add(.writer)
            case "artist", "art", "illustrator", "breakdowns", "layouts":
                add(.artist)
            case "penciller", "penciler", "pencils", "pencil":
                add(.penciller)
            case "inker", "inks", "finishes", "embellisher":
                add(.inker)
            case "colorist", "colors", "colourist", "color separations", "colors (digital)":
                add(.colorist)
            case "letterer", "letters", "lettering":
                add(.letterer)
            case "cover", "cover artist", "cover art", "cover penciller", "cover inker", "cover colorist":
                add(.coverArtist)
            case "editor", "editor in chief", "editor-in-chief", "consulting editor", "senior editor":
                add(.editor)
            case "translator", "translation":
                add(.translator)
            default:
                break
            }
        }
        return result
    }
}
