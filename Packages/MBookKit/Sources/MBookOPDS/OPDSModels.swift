import Foundation
import MBookDomain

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
    /// Порядок и отбор выдачи (`rel="http://opds-spec.org/facet"`, `facets` в 2.0):
    /// «по популярности», «только русские», «за неделю».
    public var facets: [OPDSFacetGroup]
    /// Ярлыки каталога на уровне фида: новинки, популярное, рекомендуемое, полка.
    public var shortcuts: [OPDSLink]

    public init(
        title: String, url: URL, entries: [OPDSEntry] = [],
        nextURL: URL? = nil, search: OPDSSearch? = nil, iconURL: URL? = nil,
        facets: [OPDSFacetGroup] = [], shortcuts: [OPDSLink] = []
    ) {
        self.title = title
        self.url = url
        self.entries = entries
        self.nextURL = nextURL
        self.search = search
        self.iconURL = iconURL
        self.facets = facets
        self.shortcuts = shortcuts
    }

    /// Ярлыки фида, которые каталог отдаёт ссылками с такими rel (OPDS 1.2 §7.2, 2.0).
    static let shortcutRelations: [String: String] = [
        "http://opds-spec.org/sort/new": String(localized: "Новинки"),
        "http://opds-spec.org/sort/popular": String(localized: "Популярное"),
        "http://opds-spec.org/featured": String(localized: "Избранное каталога"),
        "http://opds-spec.org/recommended": String(localized: "Рекомендуемое"),
        "http://opds-spec.org/shelf": String(localized: "Моя полка"),
        "http://opds-spec.org/subscriptions": String(localized: "Подписки"),
    ]

    /// Ярлык из ссылки фида: подпись — из `title`, а без неё — по rel. Порядок —
    /// как в каталоге, повтор адреса не добавляется.
    mutating func addShortcut(rel: String, title: String?, url: URL?) {
        guard let url, let fallback = Self.shortcutRelations[rel],
              !shortcuts.contains(where: { $0.url == url }), url != self.url else { return }
        shortcuts.append(OPDSLink(title: title?.trimmed.nonEmpty ?? fallback, url: url, rel: rel))
    }

    /// Грань в свою группу: группы — в порядке первого появления.
    mutating func addFacet(_ facet: OPDSFacet, group: String?) {
        let title = group?.trimmed.nonEmpty ?? String(localized: "Выдача")
        if let index = facets.firstIndex(where: { $0.title == title }) {
            facets[index].facets.append(facet)
        } else {
            facets.append(OPDSFacetGroup(title: title, facets: [facet]))
        }
    }
}

/// Ссылка с подписью: ярлык фида, «Все книги автора», «Все книги серии».
public struct OPDSLink: Sendable, Hashable {
    public var title: String
    public var url: URL
    public var rel: String

    public init(title: String, url: URL, rel: String = "") {
        self.title = title
        self.url = url
        self.rel = rel
    }

    public enum Kind: Sendable { case author, series, other }

    /// Что за ссылка — для значка. Каталоги говорят это подписью («Все книги
    /// автора…») или адресом (`/author/12`, `/sequencebooks/7`).
    public var kind: Kind {
        if rel == "author" { return .author }
        if rel == "series" { return .series }
        // Адрес надёжнее подписи: в названии серии может встретиться «автор».
        let path = url.path.lowercased()
        if path.contains("/author") { return .author }
        if path.contains("/sequence") || path.contains("/series") { return .series }
        let text = title.lowercased()
        if text.contains("автор") || text.contains("author") { return .author }
        if text.contains("сери") || text.contains("series") || text.contains("цикл") { return .series }
        return .other
    }
}

/// Группа граней: «Порядок», «Язык», «Доступность». Выбрана — одна из них.
public struct OPDSFacetGroup: Sendable, Hashable, Identifiable {
    public var title: String
    public var facets: [OPDSFacet]
    public var id: String { title }

    public init(title: String, facets: [OPDSFacet]) {
        self.title = title
        self.facets = facets
    }

    public var active: OPDSFacet? { facets.first(where: \.isActive) }
}

public struct OPDSFacet: Sendable, Hashable {
    public var title: String
    public var url: URL
    public var isActive: Bool
    /// Сколько книг будет в выдаче (`thr:count`, `numberOfItems`), если каталог сказал.
    public var count: Int?

    public init(title: String, url: URL, isActive: Bool = false, count: Int? = nil) {
        self.title = title
        self.url = url
        self.isActive = isActive
        self.count = count
    }
}

/// Группа выдачи (OPDS 2 `groups`, `rel="collection"` у записей в Atom): заголовок
/// подборки на главной и ссылка «Все» на её полный фид.
public struct OPDSGroup: Sendable, Hashable {
    public var title: String
    public var moreURL: URL?

    public init(title: String, moreURL: URL? = nil) {
        self.title = title
        self.moreURL = moreURL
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
    /// Постраничная раздача комикса (OPDS-PSE): читать, не скачивая файл.
    public var pageStream: OPDSPageStream?
    /// Переходы из карточки книги: все книги автора, серии, похожие.
    public var related: [OPDSLink]
    /// Подборка, в которую запись входит на этой странице.
    public var group: OPDSGroup?

    public init(
        id: String, title: String, authors: [String] = [], summary: String? = nil,
        navigationURL: URL? = nil, acquisitions: [OPDSAcquisition] = [],
        thumbnailURL: URL? = nil, imageURL: URL? = nil, language: String? = nil,
        pageStream: OPDSPageStream? = nil, related: [OPDSLink] = [], group: OPDSGroup? = nil
    ) {
        self.related = related
        self.group = group
        self.id = id
        self.title = title
        self.authors = authors
        self.summary = summary
        self.navigationURL = navigationURL
        self.acquisitions = acquisitions
        self.thumbnailURL = thumbnailURL
        self.imageURL = imageURL
        self.language = language
        self.pageStream = pageStream
    }

    public var isBook: Bool { !acquisitions.isEmpty || pageStream != nil }

    /// Лучший формат из предложенных: EPUB, потом FB2 (в том числе в ZIP), потом CBZ.
    /// PDF, MOBI и прочее из каталога не качаем — такие ссылки не показываем.
    public var preferredAcquisition: OPDSAcquisition? {
        let isComic = pageStream != nil
        return acquisitions
            .filter { $0.format(isComic: isComic) != nil && $0.isOpenAccess }
            .min { ($0.format(isComic: isComic)?.rank ?? 99) < ($1.format(isComic: isComic)?.rank ?? 99) }
    }

    /// Формат лучшей ссылки — с учётом того, что у комикса «просто ZIP» — это CBZ.
    public var preferredFormat: OPDSAcquisition.Format? {
        preferredAcquisition?.format(isComic: pageStream != nil)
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
        case epub, fb2, fb2zip, cbz

        var rank: Int {
            switch self {
            case .epub: 0
            case .fb2zip: 1
            case .fb2: 2
            case .cbz: 3
            }
        }

        public var title: String {
            switch self {
            case .epub: "EPUB"
            case .fb2: "FB2"
            case .fb2zip: "FB2.ZIP"
            case .cbz: "CBZ"
            }
        }
    }

    /// Формат по MIME-типу, а если он неточный — по расширению в ссылке.
    public var format: Format? { format(isComic: false) }

    /// Komga и Kavita отдают CBZ как `application/zip` по адресу без расширения:
    /// у записи с постраничной раздачей такой ZIP — комикс.
    public func format(isComic: Bool) -> Format? {
        let type = type.lowercased()
        let path = url.path.lowercased()
        if type.contains("epub") || path.hasSuffix(".epub") || path.contains(".epub") { return .epub }
        if type.contains("fb2") && type.contains("zip") || path.hasSuffix(".fb2.zip") { return .fb2zip }
        if type.contains("fb2") || type.contains("fictionbook") || path.hasSuffix(".fb2") { return .fb2 }
        if type.contains("cbz") || type.contains("comicbook+zip") || path.hasSuffix(".cbz") { return .cbz }
        if isComic, type.contains("zip") || path.hasSuffix(".zip") { return .cbz }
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
