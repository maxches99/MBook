import Foundation
import MBookXML

/// Источник комиксов, описанный правилами, а не кодом: где на страницах сайта
/// список серий, главы и картинки страниц. Правила — JSON, пользователь добавляет
/// их сам; в приложение они не зашиты. Разбор — чистые функции `RuleSourceParser`,
/// сеть — `RuleSourceClient`.
public struct RuleSource: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var title: String
    /// Главная сайта: от неё разрешаются относительные адреса шаблонов.
    public var baseURL: URL
    /// Кодировка страниц и запроса поиска (`windows-1251`, `koi8-r`…), если сайт
    /// не сообщает её сам или сообщает неправду.
    public var encoding: String?
    public var userAgent: String?
    /// Дополнительные заголовки ко всем запросам.
    public var headers: [String: String]?
    /// Cookies к адресам сайта: согласие на возраст, язык, выбор зеркала.
    public var cookies: [String: String]?
    /// Пауза между запросами к сайту, секунды.
    public var requestDelay: Double?
    /// Referer к картинкам страниц: без него многие хранилища картинок отвечают
    /// 403. По умолчанию — адрес главы.
    public var imageReferer: String?
    /// Сайт закрыт проверкой «не робот» (страница со скриптом вместо содержимого):
    /// любой ответ-ошибку со страницей считать проверкой и предлагать пройти её
    /// во встроенном браузере. Известные проверки узнаются и без этого флага.
    public var browserCheck: Bool?
    /// Версия правил у автора набора: растёт с каждой правкой. По ней и по `updated`
    /// подписка на набор правил понимает, что правила обновились (ADR-075).
    public var version: Int?
    /// Дата правки правил у автора, `2026-10-10` (ISO 8601, можно со временем).
    public var updated: String?

    /// Свежее / популярное — список серий без запроса.
    public var latest: ListRules?
    public var search: ListRules?
    /// Разделы каталога сайта: жанры, типы, издательства (ADR-126).
    public var sections: [SectionRules]?
    /// Подразделы разделов: жанры, статус, тип — значения подставляются в `{filter}`
    /// адреса раздела (ADR-128).
    public var filters: FilterRules?
    public var series: SeriesRules
    public var chapter: ChapterRules

    public init(
        id: String, title: String, baseURL: URL, encoding: String? = nil, userAgent: String? = nil,
        headers: [String: String]? = nil, cookies: [String: String]? = nil, requestDelay: Double? = nil,
        imageReferer: String? = nil, browserCheck: Bool? = nil, version: Int? = nil, updated: String? = nil,
        latest: ListRules? = nil, search: ListRules? = nil, sections: [SectionRules]? = nil,
        filters: FilterRules? = nil, series: SeriesRules, chapter: ChapterRules
    ) {
        self.sections = sections
        self.filters = filters
        self.id = id
        self.title = title
        self.baseURL = baseURL
        self.encoding = encoding
        self.userAgent = userAgent
        self.headers = headers
        self.cookies = cookies
        self.requestDelay = requestDelay
        self.imageReferer = imageReferer
        self.browserCheck = browserCheck
        self.version = version
        self.updated = updated
        self.latest = latest
        self.search = search
        self.series = series
        self.chapter = chapter
    }

    /// Правила из JSON с понятной ошибкой: какой ключ не так.
    public static func decode(_ data: Data) throws -> RuleSource {
        try JSONDecoder().decode(RuleSource.self, from: data)
    }

    /// Все селекторы правил разбираются: опечатка видна при добавлении, а не
    /// пустым списком на первой странице.
    public func validate() throws {
        var extracts: [Extract] = []
        var items: [String] = []
        for list in [latest, search].compactMap({ $0 }) {
            items.append(list.item)
            extracts += [list.title, list.link, list.cover, list.next].compactMap { $0 }
        }
        extracts += [series.title, series.cover, series.description, series.authors, series.chaptersPage].compactMap { $0 }
        if let chapters = series.chapters {
            if let json = chapters.json {
                _ = try JSONPath(chapters.item)
                extracts.append(json)
            } else {
                items.append(chapters.item)
            }
            extracts += [chapters.title, chapters.link, chapters.next].compactMap { $0 }
        }
        extracts += [chapter.pages, chapter.next].compactMap { $0 }
        for section in sections ?? [] {
            guard listRules(for: section) != nil else {
                throw RuleSourceError.sectionWithoutList(section.title)
            }
        }
        if let filters {
            if let json = filters.json { extracts.append(json) }
            for group in filters.groups {
                if let item = group.item {
                    if filters.json != nil { _ = try JSONPath(item) } else { items.append(item) }
                }
                extracts += [group.name, group.value].compactMap { $0 }
            }
        }
        for selector in items { _ = try CSSSelector(selector) }
        for extract in extracts { try extract.validate() }
    }

    /// Правила списка раздела: его адрес, а блоки и поля — как в выдаче поиска
    /// (`layout: "search"`, по умолчанию, если поиск есть) или в ленте (`"latest"`).
    public func listRules(for section: SectionRules) -> ListRules? {
        let base: ListRules? = switch section.layout?.lowercased() {
        case "latest": latest
        case "search": search
        default: search ?? latest
        }
        guard var rules = base else { return nil }
        // Подразделы, которые не выбраны, — пустое место.
        rules.url = section.url.replacingOccurrences(of: "{filter}", with: "")
        rules.method = nil
        rules.body = nil
        return rules
    }

    /// Кодировка страниц по имени IANA.
    public var stringEncoding: String.Encoding? {
        encoding.flatMap(Self.encoding(named:))
    }

    static func encoding(named name: String) -> String.Encoding? {
        let cf = CFStringConvertIANACharSetNameToEncoding(name.trimmingCharacters(in: .whitespaces) as CFString)
        guard cf != kCFStringEncodingInvalidId else { return nil }
        return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cf))
    }
}

/// Раздел каталога сайта: «Манга», «Marvel», «Весь каталог». Страницы раздела
/// размечены как выдача поиска или лента — берутся их правила.
public struct SectionRules: Codable, Sendable, Hashable, Identifiable {
    public var title: String
    /// Адрес с подстановкой `{page}` (с единицы, `firstPage` — из правил списка).
    public var url: String
    /// Заголовок группы в меню разделов: «Издательства», «Типы».
    public var group: String?
    /// Чья разметка у страниц раздела: `search` (по умолчанию) или `latest`.
    public var layout: String?

    /// Группы фильтров, уже выбранные в этом разделе, — их второй раз не предлагаем.
    /// В правилах не пишется: появляется, когда раздел сужают подразделом.
    public var appliedFilters: [String]?

    public var id: String { url }

    public init(title: String, url: String, group: String? = nil, layout: String? = nil) {
        self.title = title
        self.url = url
        self.group = group
        self.layout = layout
    }

    /// В адресе есть место для подраздела.
    public var acceptsFilter: Bool { url.contains("{filter}") }

    /// Раздел, суженный значением фильтра: «Marvel · боевик». Место `{filter}`
    /// остаётся после значения — можно сузить ещё другой группой.
    public func filtered(by value: FilterValue, group: String) -> SectionRules {
        var section = self
        section.url = url.replacingOccurrences(of: "{filter}", with: value.value + "{filter}")
        section.title = "\(title) · \(value.title)"
        section.appliedFilters = (appliedFilters ?? []) + [group]
        return section
    }
}

/// Подразделы (ADR-128): группы значений — жанры, статусы, типы выпуска. Значение
/// подставляется в `{filter}` адреса раздела: `/catalog/{filter}page/{page}/` и
/// `g=17/` → `/catalog/g=17/page/2/`.
public struct FilterRules: Codable, Sendable, Hashable {
    /// Страница со списками значений; без неё — первая страница раздела.
    public var url: String?
    /// Списки лежат в JSON на странице: что взять (обычно `regex` по скрипту). Тогда
    /// `item` групп — JSON-путь, а `name` и `value` берутся из JSON значения.
    public var json: Extract?
    public var groups: [FilterGroupRules]

    public init(url: String? = nil, json: Extract? = nil, groups: [FilterGroupRules]) {
        self.url = url
        self.json = json
        self.groups = groups
    }
}

public struct FilterGroupRules: Codable, Sendable, Hashable {
    /// «Жанр», «Статус».
    public var title: String
    /// CSS-селектор значения, а с `json` — JSON-путь: `filter_items.g.values[*]`.
    public var item: String?
    /// Подпись значения.
    public var name: Extract?
    /// Что подставить в `{filter}`: `{"template": "g={id}/"}`.
    public var value: Extract?
    /// Значения, записанные прямо в правилах, — вместо или вместе с найденными.
    public var values: [FilterValue]?

    public init(title: String, item: String? = nil, name: Extract? = nil, value: Extract? = nil, values: [FilterValue]? = nil) {
        self.title = title
        self.item = item
        self.name = name
        self.value = value
        self.values = values
    }
}

public struct FilterValue: Codable, Sendable, Hashable, Identifiable {
    public var title: String
    public var value: String
    public var id: String { value }

    public init(title: String, value: String) {
        self.title = title
        self.value = value
    }
}

/// Группа подразделов, собранная со страницы.
public struct RuleSourceFilterGroup: Sendable, Hashable, Identifiable {
    public var title: String
    public var values: [FilterValue]
    public var id: String { title }

    public init(title: String, values: [FilterValue]) {
        self.title = title
        self.values = values
    }
}

public enum RuleSourceError: Error, LocalizedError, Sendable {
    case sectionWithoutList(String)

    public var errorDescription: String? {
        switch self {
        case .sectionWithoutList(let title):
            String(localized: "Раздел «\(title)»: в правилах нет ни поиска (search), ни ленты (latest), по разметке которых читать его страницы.")
        }
    }
}

/// Список серий на странице: блок каждой серии и что из него брать.
public struct ListRules: Codable, Sendable, Hashable {
    /// Адрес с подстановками `{page}` (с единицы) и `{query}`.
    public var url: String
    /// `GET` (по умолчанию) или `POST` — поиск многих движков работает формой.
    public var method: String?
    /// Тело POST-запроса формой, с теми же подстановками.
    public var body: String?
    /// Номер первой страницы, если сайт считает с нуля.
    public var firstPage: Int?
    /// CSS-селектор блока одной серии.
    public var item: String
    public var title: Extract
    public var link: Extract
    public var cover: Extract?
    /// Ссылка «дальше»; без неё следующая страница — по `{page}`, пока приходит новое.
    public var next: Extract?

    public init(
        url: String, method: String? = nil, body: String? = nil, firstPage: Int? = nil, item: String,
        title: Extract, link: Extract, cover: Extract? = nil, next: Extract? = nil
    ) {
        self.url = url
        self.method = method
        self.body = body
        self.firstPage = firstPage
        self.item = item
        self.title = title
        self.link = link
        self.cover = cover
        self.next = next
    }
}

public struct SeriesRules: Codable, Sendable, Hashable {
    public var title: Extract?
    public var cover: Extract?
    public var description: Extract?
    public var authors: Extract?
    /// Главы на отдельной странице: ссылка на неё со страницы серии.
    public var chaptersPage: Extract?
    /// Список глав; без него серия — одна глава по адресу самой серии.
    public var chapters: ChapterListRules?

    public init(
        title: Extract? = nil, cover: Extract? = nil, description: Extract? = nil, authors: Extract? = nil,
        chaptersPage: Extract? = nil, chapters: ChapterListRules? = nil
    ) {
        self.title = title
        self.cover = cover
        self.description = description
        self.authors = authors
        self.chaptersPage = chaptersPage
        self.chapters = chapters
    }
}

public struct ChapterListRules: Codable, Sendable, Hashable {
    /// CSS-селектор главы, а с `json` — JSON-путь к главам: `chapters[*]`.
    public var item: String
    /// Главы не в разметке, а в JSON на странице (список рисует скрипт): что
    /// взять со страницы — обычно `regex` по `window.__DATA__`. Тогда `title` и
    /// `link` берутся из JSON главы: `{"json": "title"}`, `{"template": "/read/{id}"}`,
    /// а поля самого JSON — через `$root`: `{$root.news_id}`.
    public var json: Extract?
    public var title: Extract?
    public var link: Extract
    /// Сайт перечисляет главы от новых к старым — развернуть.
    public var reverse: Bool?
    /// Список глав на нескольких страницах.
    public var next: Extract?

    public init(
        item: String, json: Extract? = nil, title: Extract? = nil, link: Extract, reverse: Bool? = nil, next: Extract? = nil
    ) {
        self.item = item
        self.json = json
        self.title = title
        self.link = link
        self.reverse = reverse
        self.next = next
    }
}

public struct ChapterRules: Codable, Sendable, Hashable {
    /// Адреса картинок страниц главы — все значения по порядку.
    public var pages: Extract
    /// Сайты «страница на странице»: одна картинка на HTML-страницу и ссылка на
    /// следующую. Движок идёт по ним, пока картинки новые.
    public var next: Extract?
    /// Предел страниц главы при переходах по `next`.
    public var maxPages: Int?

    public init(pages: Extract, next: Extract? = nil, maxPages: Int? = nil) {
        self.pages = pages
        self.next = next
        self.maxPages = maxPages
    }
}

/// Что взять со страницы или из блока. Шаги по порядку:
/// 1. `css` — найти элементы (без него — сам блок, а на уровне страницы — весь
///    исходный HTML вместе со скриптами);
/// 2. `attr` — текст (`text`, по умолчанию), разметка (`html`) или атрибут; через
///    `|` — запасные: `data-src|src`;
/// 3. `regex` — все совпадения, первая группа (или всё совпадение); по тексту
///    значения — чтобы искать в разметке блока, нужен `attr: "html"`;
/// 4. `json` — путь в JSON: `images`, `data.pages[*].url`, `list.*`;
/// 5. `template` — значение-JSON по шаблону: `/reader/{$root.news_id}/{id}`,
///    в скобках — JSON-пути;
/// 6. `replace` — замены по регулярным выражениям, `prefix` — приставка к значению.
///
/// Короткая запись строкой: `"div.poster img@src"`.
public struct Extract: Codable, Sendable, Hashable {
    public var css: String?
    public var attr: String?
    public var regex: String?
    public var json: String?
    public var template: String?
    public var replace: [Replacement]?
    public var prefix: String?

    public struct Replacement: Codable, Sendable, Hashable {
        public var pattern: String
        public var with: String

        public init(pattern: String, with: String) {
            self.pattern = pattern
            self.with = with
        }
    }

    public init(
        css: String? = nil, attr: String? = nil, regex: String? = nil, json: String? = nil, template: String? = nil,
        replace: [Replacement]? = nil, prefix: String? = nil
    ) {
        self.css = css
        self.attr = attr
        self.regex = regex
        self.json = json
        self.template = template
        self.replace = replace
        self.prefix = prefix
    }

    /// `"селектор@атрибут"`, `"селектор"` или `"@атрибут"` у самого блока.
    public init(shorthand: String) {
        if let at = shorthand.lastIndex(of: "@"), !shorthand[shorthand.index(after: at)...].contains("]") {
            let selector = shorthand[..<at].trimmingCharacters(in: .whitespaces)
            css = selector.isEmpty ? nil : selector
            attr = String(shorthand[shorthand.index(after: at)...]).trimmingCharacters(in: .whitespaces)
        } else {
            css = shorthand.trimmingCharacters(in: .whitespaces)
        }
    }

    enum CodingKeys: String, CodingKey { case css, attr, regex, json, template, replace, prefix }

    public init(from decoder: any Decoder) throws {
        if let single = try? decoder.singleValueContainer(), let text = try? single.decode(String.self) {
            self.init(shorthand: text)
            return
        }
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            css: try container.decodeIfPresent(String.self, forKey: .css),
            attr: try container.decodeIfPresent(String.self, forKey: .attr),
            regex: try container.decodeIfPresent(String.self, forKey: .regex),
            json: try container.decodeIfPresent(String.self, forKey: .json),
            template: try container.decodeIfPresent(String.self, forKey: .template),
            replace: try container.decodeIfPresent([Replacement].self, forKey: .replace),
            prefix: try container.decodeIfPresent(String.self, forKey: .prefix)
        )
    }

    public func validate() throws {
        if let css { _ = try CSSSelector(css) }
        if let regex { _ = try NSRegularExpression(pattern: regex) }
        for replacement in replace ?? [] { _ = try NSRegularExpression(pattern: replacement.pattern) }
        if let json { _ = try JSONPath(json) }
        for path in Self.placeholders(in: template ?? "") { _ = try JSONPath(path) }
    }

    /// JSON-пути в `{…}` шаблона.
    static func placeholders(in template: String) -> [String] {
        guard let expression = try? NSRegularExpression(pattern: #"\{([^{}]+)\}"#) else { return [] }
        return expression.matches(in: template, range: NSRange(template.startIndex..., in: template)).compactMap {
            Range($0.range(at: 1), in: template).map { String(template[$0]) }
        }
    }

    /// Шаблон по JSON значения; нет хоть одного поля — значения нет.
    static func fill(_ template: String, from json: String) -> String? {
        var result = template
        for path in placeholders(in: template) {
            guard let value = (try? JSONPath(path))?.strings(in: json).first else { return nil }
            result = result.replacingOccurrences(of: "{\(path)}", with: value)
        }
        return result
    }

    /// Все значения в порядке документа. `raw` — исходный текст контекста: для
    /// страницы это HTML со скриптами, которых нет в разобранном дереве.
    public func values(in element: MarkupElement, raw: String) -> [String] {
        var values: [String]
        if let css {
            values = element.select(css).compactMap(value(of:))
        } else if attr != nil, !element.name.hasPrefix("#") {
            values = value(of: element).map { [$0] } ?? []
        } else {
            values = [raw]
        }
        if let regex, let expression = try? NSRegularExpression(pattern: regex) {
            values = values.flatMap { text in
                expression.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
                    let group = match.numberOfRanges > 1 && match.range(at: 1).location != NSNotFound ? 1 : 0
                    return Range(match.range(at: group), in: text).map { String(text[$0]) }
                }
            }
        }
        if let json, let path = try? JSONPath(json) {
            values = values.flatMap { path.strings(in: $0) }
        }
        if let template {
            values = values.compactMap { Self.fill(template, from: $0) }
        }
        for replacement in replace ?? [] {
            values = values.map {
                $0.replacingOccurrences(of: replacement.pattern, with: replacement.with, options: .regularExpression)
            }
        }
        values = values.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        if let prefix { values = values.map { prefix + $0 } }
        return values
    }

    public func first(in element: MarkupElement, raw: String) -> String? {
        values(in: element, raw: raw).first
    }

    private func value(of element: MarkupElement) -> String? {
        for name in (attr ?? "text").split(separator: "|").map({ $0.trimmingCharacters(in: .whitespaces).lowercased() }) {
            let value: String?
            switch name {
            case "text": value = element.collapsedText
            case "html": value = element.outerHTML
            default: value = element[name]
            }
            if let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return value }
        }
        return nil
    }
}

/// Путь в JSON: ключи через точку, `[n]` — элемент массива, `[*]` или `*` — все
/// элементы (у объекта — значения по порядку ключей, числовые — как числа).
/// В конце строки и числа берутся как есть, массивы — поэлементно.
public struct JSONPath: Sendable, Hashable {
    enum Token: Sendable, Hashable {
        case key(String), index(Int), all
    }

    let tokens: [Token]

    public struct ParseError: Error, CustomStringConvertible {
        public let path: String
        public var description: String { "JSON-путь «\(path)» не разобран" }
    }

    public init(_ path: String) throws {
        var tokens: [Token] = []
        var scanner = Substring(path)
        while !scanner.isEmpty {
            if scanner.first == "." { scanner.removeFirst(); continue }
            if scanner.first == "[" {
                guard let close = scanner.firstIndex(of: "]") else { throw ParseError(path: path) }
                let inside = scanner[scanner.index(after: scanner.startIndex)..<close].trimmingCharacters(in: .whitespaces)
                if inside == "*" {
                    tokens.append(.all)
                } else if let index = Int(inside) {
                    tokens.append(.index(index))
                } else {
                    tokens.append(.key(inside.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))))
                }
                scanner = scanner[scanner.index(after: close)...]
                continue
            }
            let end = scanner.firstIndex { $0 == "." || $0 == "[" } ?? scanner.endIndex
            let key = String(scanner[..<end])
            tokens.append(key == "*" ? .all : .key(key))
            scanner = scanner[end...]
        }
        self.tokens = tokens
    }

    /// Строки по пути в тексте `json`. Нестрогий JSON (JS-объект с `'` и без
    /// кавычек у ключей) не разбирается — для него `regex`.
    public func strings(in json: String) -> [String] {
        guard let data = json.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else { return [] }
        return values(in: root).flatMap { value -> [String] in
            if let array = value as? [Any] { return array.compactMap(Self.leaf) }
            return Self.leaf(value).map { [$0] } ?? []
        }
    }

    /// Значения по пути как есть — объекты, массивы, строки.
    public func values(in root: Any) -> [Any] {
        var current: [Any] = [root]
        for token in tokens {
            current = current.flatMap { value -> [Any] in
                switch token {
                case .key(let key): return (value as? [String: Any])?[key].map { [$0] } ?? []
                case .index(let index):
                    guard let array = value as? [Any] else { return [] }
                    let resolved = index < 0 ? array.count + index : index
                    return array.indices.contains(resolved) ? [array[resolved]] : []
                case .all:
                    if let array = value as? [Any] { return array }
                    if let object = value as? [String: Any] {
                        return object.keys.sorted(by: Self.keyOrder).compactMap { object[$0] }
                    }
                    return []
                }
            }
        }
        return current
    }

    static func leaf(_ value: Any) -> String? {
        if let string = value as? String { return string }
        if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() { return number.stringValue }
        return nil
    }

    static func keyOrder(_ a: String, _ b: String) -> Bool {
        switch (Int(a), Int(b)) {
        case (let x?, let y?): x < y
        default: a.localizedStandardCompare(b) == .orderedAscending
        }
    }
}

// MARK: - Результаты

public struct RuleSourceEntry: Sendable, Hashable, Identifiable {
    public var id: URL { url }
    public var title: String
    public var url: URL
    public var cover: URL?

    public init(title: String, url: URL, cover: URL? = nil) {
        self.title = title
        self.url = url
        self.cover = cover
    }
}

public struct RuleSourceChapter: Sendable, Hashable, Identifiable {
    public var id: URL { url }
    public var title: String
    public var url: URL

    public init(title: String, url: URL) {
        self.title = title
        self.url = url
    }
}

public struct RuleSourceSeries: Sendable, Hashable {
    public var url: URL
    public var title: String
    public var cover: URL?
    public var description: String?
    public var authors: [String]
    public var chapters: [RuleSourceChapter]
}

// MARK: - Разбор страниц

public enum RuleSourceParser {
    /// Серии на странице списка и ссылка на следующую.
    public static func list(_ rules: ListRules, html: String, url: URL) -> (entries: [RuleSourceEntry], next: URL?) {
        let root = WebPage.parse(html)
        var seen = Set<URL>()
        var entries: [RuleSourceEntry] = []
        for item in root.select(rules.item) {
            let raw = item.outerHTML
            guard let link = rules.link.first(in: item, raw: raw).flatMap({ resolve($0, base: url) }),
                  seen.insert(link).inserted else { continue }
            let title = rules.title.first(in: item, raw: raw) ?? link.lastPathComponent
            let cover = rules.cover?.first(in: item, raw: raw).flatMap { resolve($0, base: url) }
            entries.append(RuleSourceEntry(title: title, url: link, cover: cover))
        }
        let next = rules.next?.first(in: root, raw: html).flatMap { resolve($0, base: url) }
        return (entries, next == url ? nil : next)
    }

    /// Карточка серии. Главы, если они на этой же странице, — тоже.
    public static func series(_ rules: SeriesRules, html: String, url: URL) -> RuleSourceSeries {
        let root = WebPage.parse(html)
        let title = rules.title?.first(in: root, raw: html) ?? root.firstDescendant(named: "title")?.collapsedText ?? url.lastPathComponent
        let cover = rules.cover?.first(in: root, raw: html).flatMap { resolve($0, base: url) }
        let description = rules.description?.values(in: root, raw: html).joined(separator: "\n")
        var authors = rules.authors?.values(in: root, raw: html) ?? []
        var seen = Set<String>()
        authors = authors.filter { seen.insert($0).inserted }
        var series = RuleSourceSeries(
            url: url, title: title, cover: cover, description: description?.isEmpty == false ? description : nil,
            authors: authors, chapters: []
        )
        if rules.chapters == nil {
            series.chapters = [RuleSourceChapter(title: title, url: url)]
        } else if rules.chaptersPage == nil {
            series.chapters = chapters(rules, html: html, url: url).chapters
        }
        return series
    }

    /// Адрес отдельной страницы со списком глав, если правила его задают.
    public static func chaptersPage(_ rules: SeriesRules, html: String, url: URL) -> URL? {
        guard let extract = rules.chaptersPage else { return nil }
        return extract.first(in: WebPage.parse(html), raw: html).flatMap { resolve($0, base: url) }
    }

    /// Главы на странице — по порядку сайта (разворот — в клиенте, после всех страниц).
    public static func chapters(_ rules: SeriesRules, html: String, url: URL) -> (chapters: [RuleSourceChapter], next: URL?) {
        guard let list = rules.chapters else { return ([], nil) }
        let root = WebPage.parse(html)
        var seen = Set<URL>()
        var chapters: [RuleSourceChapter] = []
        let items: [(element: MarkupElement, raw: String)]
        if let json = list.json {
            let empty = WebPage.parse("")
            items = json.values(in: root, raw: html).flatMap { jsonItems(list.item, in: $0) }.map { (empty, $0) }
        } else {
            items = root.select(list.item).map { ($0, $0.outerHTML) }
        }
        for (item, raw) in items {
            guard let link = list.link.first(in: item, raw: raw).flatMap({ resolve($0, base: url) }),
                  seen.insert(link).inserted else { continue }
            let title = list.title?.first(in: item, raw: raw) ?? String(localized: "Глава \(chapters.count + 1)")
            chapters.append(RuleSourceChapter(title: title, url: link))
        }
        let next = list.next?.first(in: root, raw: html).flatMap { resolve($0, base: url) }
        return (chapters, next == url ? nil : next)
    }

    /// Элементы JSON по пути — текстом JSON, у объектов с полями корня под `$root`.
    static func jsonItems(_ path: String, in json: String) -> [String] {
        guard let path = try? JSONPath(path), let data = json.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else { return [] }
        let scalars = (root as? [String: Any])?.filter { !($0.value is [Any]) && !($0.value is [String: Any]) }
        return path.values(in: root).compactMap { value in
            var value = value
            if var object = value as? [String: Any], let scalars {
                object["$root"] = scalars
                value = object
            }
            guard JSONSerialization.isValidJSONObject(value) || value is String || value is NSNumber,
                  let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed]) else { return nil }
            return String(decoding: data, as: UTF8.self)
        }
    }

    /// Подразделы со страницы: значения каждой группы по порядку сайта, без пустых
    /// подписей и повторов; группы без значений пропускаются.
    public static func filters(_ rules: FilterRules, html: String) -> [RuleSourceFilterGroup] {
        let root = WebPage.parse(html)
        let jsonTexts = rules.json?.values(in: root, raw: html)
        let empty = WebPage.parse("")
        return rules.groups.compactMap { group in
            var values = group.values ?? []
            if let item = group.item, let name = group.name, let value = group.value {
                let items: [(element: MarkupElement, raw: String)] = if let jsonTexts {
                    jsonTexts.flatMap { jsonItems(item, in: $0) }.map { (empty, $0) }
                } else {
                    root.select(item).map { ($0, $0.outerHTML) }
                }
                for (element, raw) in items {
                    guard let title = name.first(in: element, raw: raw)?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !title.isEmpty, let filter = value.first(in: element, raw: raw), !filter.isEmpty else { continue }
                    values.append(FilterValue(title: Entities.decode(title), value: filter))
                }
            }
            var seen = Set<String>()
            values = values.filter { seen.insert($0.value).inserted }
            return values.isEmpty ? nil : RuleSourceFilterGroup(title: group.title, values: values)
        }
    }

    /// Картинки страниц главы и ссылка на следующую HTML-страницу главы.
    public static func pages(_ rules: ChapterRules, html: String, url: URL) -> (images: [URL], next: URL?) {
        let root = WebPage.parse(html)
        var seen = Set<URL>()
        let images = rules.pages.values(in: root, raw: html).compactMap { resolve($0, base: url) }.filter { seen.insert($0).inserted }
        let next = rules.next?.first(in: root, raw: html).flatMap { resolve($0, base: url) }
        return (images, next == url ? nil : next)
    }

    /// Адрес из значения на странице: относительный, `//хост/…`, с экранированными
    /// `\/` из JS-строк, с пробелами и кириллицей.
    public static func resolve(_ value: String, base: URL) -> URL? {
        var text = Entities.decode(value.trimmingCharacters(in: .whitespacesAndNewlines))
            .replacingOccurrences(of: "\\/", with: "/")
        text = text.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
        guard !text.isEmpty, !text.hasPrefix("#"), !text.lowercased().hasPrefix("javascript:"),
              !text.lowercased().hasPrefix("data:") else { return nil }
        let url = URL(string: text, relativeTo: base)
            ?? text.addingPercentEncoding(withAllowedCharacters: .urlAllowed).flatMap { URL(string: $0, relativeTo: base) }
        guard let absolute = url?.absoluteURL, let scheme = absolute.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else { return nil }
        return absolute
    }

    /// Шаблон адреса списка: `{page}` и `{query}` — запрос в кодировке сайта.
    public static func fill(_ template: String, page: Int, query: String?, encoding: String.Encoding) -> String {
        template
            .replacingOccurrences(of: "{page}", with: String(page))
            .replacingOccurrences(of: "{query}", with: query.map { percentEncode($0, encoding: encoding) } ?? "")
    }

    /// Процентная запись в заданной кодировке: сайты на windows-1251 не поймут UTF-8.
    public static func percentEncode(_ text: String, encoding: String.Encoding) -> String {
        guard let data = text.data(using: encoding, allowLossyConversion: true) else { return "" }
        let unreserved = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~".utf8)
        return data.map { unreserved.contains($0) ? String(UnicodeScalar($0)) : String(format: "%%%02X", $0) }.joined()
    }

    /// Текст ответа: кодировка из правил, из заголовка, из `<meta charset>`, иначе UTF-8.
    public static func decode(_ data: Data, declared: String.Encoding?, contentType: String?) -> String {
        if let declared, let text = String(data: data, encoding: declared) { return text }
        if let charset = contentType.flatMap(charset(in:)), let encoding = RuleSource.encoding(named: charset),
           let text = String(data: data, encoding: encoding) { return text }
        let head = String(decoding: data.prefix(2048), as: UTF8.self)
        if let charset = charset(in: head), let encoding = RuleSource.encoding(named: charset), encoding != .utf8,
           let text = String(data: data, encoding: encoding) { return text }
        return String(decoding: data, as: UTF8.self)
    }

    /// Страница проверки «не робот» вместо содержимого — см. `SiteCheck.isCheck`.
    /// `forced` — флаг `browserCheck` правил.
    public static func isBrowserCheck(status: Int, html: String, redirected: Bool, forced: Bool = false) -> Bool {
        SiteCheck.isCheck(status: status, html: html, redirected: redirected, forced: forced)
    }

    static func charset(in text: String) -> String? {
        guard let range = text.range(of: #"charset\s*=\s*["']?([A-Za-z0-9_\-:.]+)"#, options: [.regularExpression, .caseInsensitive]) else { return nil }
        let match = text[range]
        return match.split(separator: "=", maxSplits: 1).last.map {
            $0.trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
        }
    }
}

extension CharacterSet {
    /// Всё, что допустимо в адресе целиком, — `%` уже закодированных частей не трогаем.
    static let urlAllowed: CharacterSet = {
        var set = CharacterSet.urlQueryAllowed
        set.formUnion(.urlPathAllowed)
        set.insert(charactersIn: "#%")
        return set
    }()
}
