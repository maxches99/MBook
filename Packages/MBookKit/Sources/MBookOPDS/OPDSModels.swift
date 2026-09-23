import Foundation

/// Фид каталога — навигационный (разделы) или с книгами. OPDS 1.2 и 2.0
/// сводятся к одной модели, как EPUB и FB2 сводятся к одному дереву.
public struct OPDSFeed: Sendable, Hashable {
    public var title: String
    public var url: URL
    public var entries: [OPDSEntry]
    /// Следующая страница выдачи (`rel="next"`).
    public var nextURL: URL?
    /// Поиск: шаблон с `{searchTerms}` или ссылка на описание OpenSearch.
    public var search: OPDSSearch?
    public var iconURL: URL?

    public init(
        title: String, url: URL, entries: [OPDSEntry] = [],
        nextURL: URL? = nil, search: OPDSSearch? = nil, iconURL: URL? = nil
    ) {
        self.title = title
        self.url = url
        self.entries = entries
        self.nextURL = nextURL
        self.search = search
        self.iconURL = iconURL
    }
}

public enum OPDSSearch: Sendable, Hashable {
    /// Готовый шаблон: `https://…/search?q={searchTerms}`.
    case template(String)
    /// Ссылка на описание OpenSearch: шаблон ещё надо достать.
    case description(URL)
}

public struct OPDSEntry: Sendable, Hashable, Identifiable {
    public var id: String
    public var title: String
    public var authors: [String]
    public var summary: String?
    /// Раздел каталога: переход открывает следующий фид.
    public var navigationURL: URL?
    public var acquisitions: [OPDSAcquisition]
    public var thumbnailURL: URL?
    public var imageURL: URL?
    public var language: String?

    public init(
        id: String, title: String, authors: [String] = [], summary: String? = nil,
        navigationURL: URL? = nil, acquisitions: [OPDSAcquisition] = [],
        thumbnailURL: URL? = nil, imageURL: URL? = nil, language: String? = nil
    ) {
        self.id = id
        self.title = title
        self.authors = authors
        self.summary = summary
        self.navigationURL = navigationURL
        self.acquisitions = acquisitions
        self.thumbnailURL = thumbnailURL
        self.imageURL = imageURL
        self.language = language
    }

    public var isBook: Bool { !acquisitions.isEmpty }

    /// Лучший формат из предложенных: EPUB, потом FB2 (в том числе в ZIP).
    /// PDF, MOBI и прочее читалка не открывает — такие ссылки не показываем.
    public var preferredAcquisition: OPDSAcquisition? {
        acquisitions
            .filter { $0.format != nil && $0.isOpenAccess }
            .min { ($0.format?.rank ?? 99) < ($1.format?.rank ?? 99) }
    }
}

public struct OPDSAcquisition: Sendable, Hashable {
    public var url: URL
    public var type: String
    public var rel: String

    public init(url: URL, type: String, rel: String) {
        self.url = url
        self.type = type
        self.rel = rel
    }

    public enum Format: Sendable, Hashable {
        case epub, fb2, fb2zip

        var rank: Int {
            switch self {
            case .epub: 0
            case .fb2zip: 1
            case .fb2: 2
            }
        }

        public var title: String {
            switch self {
            case .epub: "EPUB"
            case .fb2: "FB2"
            case .fb2zip: "FB2.ZIP"
            }
        }
    }

    /// Формат по MIME-типу, а если он неточный — по расширению в ссылке.
    public var format: Format? {
        let type = type.lowercased()
        let path = url.path.lowercased()
        if type.contains("epub") || path.hasSuffix(".epub") || path.contains(".epub") { return .epub }
        if type.contains("fb2") && type.contains("zip") || path.hasSuffix(".fb2.zip") { return .fb2zip }
        if type.contains("fb2") || type.contains("fictionbook") || path.hasSuffix(".fb2") { return .fb2 }
        return nil
    }

    /// Покупка, выдача в библиотеке, подписка — не скачать без оплаты или входа
    /// в чужую систему. Остаются открытые ссылки.
    public var isOpenAccess: Bool {
        let rel = rel.lowercased()
        return !rel.contains("/buy") && !rel.contains("/borrow") && !rel.contains("/subscribe")
            && !rel.contains("/sample") && !rel.contains("/preview")
    }
}
