import Foundation

/// Сайты комиксов из общественного достояния — Золотой век, 1930–50-е.
/// Оба раздают CBZ/CBR/PDF, оба защищены от роботов (Cloudflare, 403/406 на
/// обычные запросы) и оба отдают файлы только вошедшим (регистрация бесплатная).
/// Поэтому всё — во встроенном браузере: вы входите сами, проверки Cloudflare
/// проходите сами, файл качается кнопкой сайта или ссылкой, найденной на уже
/// отрисованной странице. Массового скачивания нет.
public enum ComicSite: String, CaseIterable, Identifiable, Sendable {
    case comicBookPlus
    case digitalComicMuseum

    public var id: String { rawValue }

    public var name: String {
        switch self {
        case .comicBookPlus: "Comic Book Plus"
        case .digitalComicMuseum: "Digital Comic Museum"
        }
    }

    var host: String {
        switch self {
        case .comicBookPlus: "comicbookplus.com"
        case .digitalComicMuseum: "digitalcomicmuseum.com"
        }
    }

    public var home: URL { URL(string: "https://\(host)/")! }

    public func owns(_ url: URL?) -> Bool {
        guard let host = url?.host()?.lowercased() else { return false }
        return host == self.host || host.hasSuffix("." + self.host)
    }

    public static func site(for url: URL?) -> ComicSite? {
        allCases.first { $0.owns(url) }
    }

    /// Разделы сайта — закладки браузера.
    public var bookmarks: [SourceBookmark] {
        switch self {
        case .comicBookPlus:
            [
                SourceBookmark(String(localized: "Главная"), "/"),
                SourceBookmark(String(localized: "Новые"), "/?cbplus=latestuploads_l_s_0"),
                SourceBookmark(String(localized: "Комиксы"), "/?cid=1507"),
                SourceBookmark(String(localized: "Газетные стрипы"), "/?cid=6"),
                SourceBookmark(String(localized: "Жанры"), "/?cbplus=categories"),
                SourceBookmark(String(localized: "Художники и авторы"), "/?cbplus=creator"),
                SourceBookmark(String(localized: "Популярные"), "/?cbplus=mostdownloads_l_s_0"),
            ].map { $0.resolved(against: home) }
        case .digitalComicMuseum:
            [
                SourceBookmark(String(localized: "Главная"), "/"),
                SourceBookmark(String(localized: "Новые"), "/index.php?ACT=latest&start=0&limit=100"),
                SourceBookmark(String(localized: "Популярные"), "/index.php?ACT=topdl&start=0&limit=100"),
                SourceBookmark(String(localized: "Лучшие по оценкам"), "/index.php?ACT=toprate&start=0&limit=100"),
                SourceBookmark("Fawcett", "/index.php?cid=3"),
                SourceBookmark("Quality", "/index.php?cid=7"),
                SourceBookmark("Fox Feature Syndicate", "/index.php?cid=8"),
                SourceBookmark(String(localized: "Газетные стрипы"), "/index.php?cid=6"),
            ].map { $0.resolved(against: home) }
        }
    }

    /// Поиск тем же запросом, что и форма на сайте: у Comic Book Plus — поиск
    /// Google по сайту на странице `/search/`, у Digital Comic Museum — POST формы.
    public func searchRequest(_ query: String) -> URLRequest? {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return nil }
        switch self {
        case .comicBookPlus:
            var components = URLComponents(string: "https://\(host)/search/")!
            components.queryItems = [URLQueryItem(name: "q", value: query)]
            return components.url.map { URLRequest(url: $0) }
        case .digitalComicMuseum:
            var request = URLRequest(url: URL(string: "https://\(host)/index.php?ACT=dosearch")!)
            request.httpMethod = "POST"
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            var allowed = CharacterSet.alphanumerics
            allowed.insert(charactersIn: "-._*")
            let terms = query.addingPercentEncoding(withAllowedCharacters: allowed) ?? query
            request.httpBody = Data("terms=\(terms)".utf8)
            return request
        }
    }

    /// id комикса из адреса его страницы: `?dlid=123` (у обоих сайтов один движок).
    /// Ссылка скачивания `?ACT=dl&id=…` — не страница.
    public func comicID(_ url: URL) -> String? {
        guard owns(url), let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return nil }
        if items.contains(where: { $0.name.lowercased() == "act" }) { return nil }
        guard let id = items.first(where: { $0.name == "dlid" })?.value,
              !id.isEmpty, id.allSatisfy(\.isNumber) else { return nil }
        return id
    }

    /// Адрес страницы комикса — источник книги на полке.
    public func comicPage(_ id: String) -> URL {
        switch self {
        case .comicBookPlus: URL(string: "https://\(host)/?dlid=\(id)")!
        case .digitalComicMuseum: URL(string: "https://\(host)/index.php?dlid=\(id)")!
        }
    }
}

/// Закладка браузера источника: подпись и адрес.
public struct SourceBookmark: Identifiable, Hashable, Sendable {
    public let title: String
    public let url: URL
    public var id: URL { url }

    public init(_ title: String, url: URL) {
        self.title = title
        self.url = url
    }

    init(_ title: String, _ path: String) {
        self.title = title
        url = URL(string: path)!
    }

    func resolved(against base: URL) -> SourceBookmark {
        SourceBookmark(title, url: URL(string: url.absoluteString, relativeTo: base)?.absoluteURL ?? url)
    }
}

/// Что удалось узнать со страницы комикса.
public struct ComicPage: Sendable, Equatable {
    public var site: ComicSite
    public var id: String
    /// Страница комикса — источник книги.
    public var url: URL
    public var title: String?
    public var series: String?
    public var issue: Double?
    public var publisher: String?
    public var year: Int?
    public var language: String?
    public var notes: String?
    /// Ссылка скачивания, если она есть на странице (только у вошедших).
    public var downloadURL: URL?
    /// Сайт просит войти, чтобы скачать.
    public var needsLogin: Bool

    /// Аннотация для полки: издатель, год, заметки сайта.
    public var summary: String? {
        let head = [publisher, year.map(String.init)].compactMap { $0 }.joined(separator: ", ")
        let parts = [head.isEmpty ? nil : head, notes].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: "\n\n")
    }
}

public enum PublicDomainComics {
    /// Страница комикса → метаданные и ссылка скачивания. nil — это не страница комикса.
    public static func page(html: String, url: URL) -> ComicPage? {
        guard let site = ComicSite.site(for: url), let id = site.comicID(url) else { return nil }
        var page = ComicPage(site: site, id: id, url: site.comicPage(id), needsLogin: false)
        switch site {
        case .comicBookPlus: fillComicBookPlus(&page, html: html)
        case .digitalComicMuseum: fillDigitalComicMuseum(&page, html: html)
        }
        if let title = page.title, page.issue == nil { page.issue = issueNumber(title: title, series: page.series) }
        page.downloadURL = downloadLink(inHTML: html, base: url, site: site)
        if page.downloadURL == nil { page.needsLogin = asksToLogIn(html, site: site) }
        return page
    }

    // MARK: - Comic Book Plus

    /// Карточка «Index Card»: заголовок `h1.h1card`, строки «Title» (серия),
    /// «Date» (`datePublished`), «Notes»; язык — `inLanguage`; издатель — третья
    /// «крошка» в разделе Comic Books (Home › Comic Books › Ace Magazines › The Beyond).
    static func fillComicBookPlus(_ page: inout ComicPage, html: String) {
        page.title = first(#"<h1[^>]*class="h1card"[^>]*>(.*?)</h1>"#, in: html).map(text)
            ?? first(#"<meta property="og:title" content="([^"]*)""#, in: html).map(text)
        if let row = cardRow("Title", in: html) {
            page.series = first(#"<a\b[^>]*>(.*?)</a>"#, in: row).map(text).flatMap(nonEmpty)
        }
        page.year = first(#"itemprop="datePublished"[^>]*datetime="(\d{4})"#, in: html).flatMap { Int($0) }
        page.language = first(#"itemprop="inLanguage"[^>]*>\s*([A-Za-z-]{2,8})\s*<"#, in: html)
            ?? first(#"<meta itemprop="inLanguage" content="([A-Za-z-]{2,8})""#, in: html)
        if let notes = cardRow("Notes", in: html).map(text).flatMap(nonEmpty),
           !notes.lowercased().contains("bottom of the page") {
            page.notes = notes
        }
        if let crumbs = first(#"class="breadcrumbs"(.*?)</div>"#, in: html) {
            let names = all(#"itemprop="name">(.*?)</span>"#, in: crumbs).map(text)
            // Home, Comic Books, издатель, серия, выпуск. Бывает и подраздел
            // («UK Comic Books») вместо издателя — его издателем не считаем.
            if names.count >= 5, names[1].lowercased() == "comic books", !names[2].lowercased().contains("comic books") {
                page.publisher = names[2]
            }
        }
    }

    /// Строка карточки CB+: `<td class="rightfloatbold">Имя</td><td …>значение</td>`.
    static func cardRow(_ name: String, in html: String) -> String? {
        first(#"<td class="rightfloatbold">\s*"# + NSRegularExpression.escapedPattern(for: name)
              + #"\s*</td>\s*<td[^>]*>(.*?)</td>\s*</tr>"#, in: html)
    }

    // MARK: - Digital Comic Museum

    /// Заголовок — первый `#catname`; «крошки» Home › издатель › серия › выпуск;
    /// описание — блок Description, год ищется в нём.
    static func fillDigitalComicMuseum(_ page: inout ComicPage, html: String) {
        page.title = first(#"<div id=['"]catname['"]>\s*<a[^>]*>(.*?)</a>"#, in: html).map(text).flatMap(nonEmpty)
        // «Крошки»: в старой вёрстке — `span.nav`, в новой (2026) — таблица в `div.dcm-bc`.
        if let nav = first(#"<span class=['"]nav['"]>(.*?)</span>"#, in: html)
            ?? first(#"class=['"]dcm-bc['"](.*?)</table>"#, in: html) {
            let names = all(#"<a\b[^>]*>(.*?)</a>"#, in: nav).map(text)
            if page.title == nil { page.title = names.last.flatMap(nonEmpty) }
            if names.count >= 4 {
                // Home › издатель › серия › выпуск («Fox Feature Syndicate › Romeo Tubbs»).
                // Если выпуск называется не по третьей «крошке», то это не серия, а
                // издатель внутри группы («Canadian Comics › Superior › My Secret 001»).
                let title = (page.title ?? names[names.count - 1]).lowercased()
                if !names[2].isEmpty, title.hasPrefix(names[2].lowercased()) {
                    page.publisher = nonEmpty(names[1])
                    page.series = names[2]
                } else {
                    page.publisher = nonEmpty(names[2]) ?? nonEmpty(names[1])
                }
            }
        }
        if let range = html.range(of: ">Description<") {
            let rest = String(html[range.upperBound...])
            if let cell = first(#"<tr class=['"]mainrow['"]>\s*<td>(.*?)</td>"#, in: rest) {
                let notes = text(cell.replacingOccurrences(of: #"<br\s*/?>"#, with: "\n", options: [.regularExpression, .caseInsensitive]))
                page.notes = nonEmpty(notes)
                page.year = first(#"\b(19[0-9]{2}|20[0-2][0-9])\b"#, in: notes).flatMap { Int($0) }
            }
        }
        // Справка Grand Comics Database, если есть: «Issue: #1», «Published: August 1949».
        if let issue = first(#"<strong>Issue:</strong>\s*#?(\d{1,4}(?:\.\d+)?)"#, in: html).flatMap(Double.init) {
            page.issue = issue
        }
        if let year = first(#"<strong>Published:</strong>[^<]*?\b(1[89][0-9]{2}|20[0-2][0-9])\b"#, in: html).flatMap({ Int($0) }) {
            page.year = year
        }
        // Серии нет в «крошках» — это название без номера: «My Secret 001» → «My Secret».
        if page.series == nil, let title = page.title,
           let name = first(#"^(.*?\S)\s+#?\d{1,4}(?:\.\d+)?\b"#, in: title) {
            page.series = name
        }
    }

    // MARK: - Ссылка скачивания

    /// Ссылка на файл на странице комикса. Оба сайта — один движок, у вошедших
    /// кнопка ведёт на `index.php?ACT=dl&id=…`; на всякий случай годится и прямая
    /// ссылка на файл комикса. Вход, регистрация, рейтинги скачиваний — не она.
    public static func downloadLink(inHTML html: String, base: URL, site: ComicSite? = nil) -> URL? {
        let site = site ?? ComicSite.site(for: base)
        let pattern = #"<a\b[^>]*?href\s*=\s*["']([^"'#]+)["'][^>]*>(.*?)</a>"#
        var direct: URL?
        var labelled: URL?
        for match in matches(pattern, in: html) {
            let href = decode(match[0])
            guard let url = URL(string: href, relativeTo: base)?.absoluteURL,
                  site.map({ $0.owns(url) }) ?? true else { continue }
            let address = url.absoluteString.lowercased()
            if ["login", "register", "topdl", "mostdownloads", "forum", "action="].contains(where: address.contains) { continue }
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            if query.contains(where: { $0.name.lowercased() == "act" && $0.value?.lowercased() == "dl" }) { return url }
            if direct == nil, comicExtensions.contains(url.pathExtension.lowercased()) { direct = url }
            let label = match[1].lowercased()
            if labelled == nil, label.contains("download"), !label.contains("guest") { labelled = url }
        }
        return direct ?? labelled
    }

    static let comicExtensions: Set<String> = ["cbz", "cbr", "cb7", "cbt", "pdf", "zip", "rar", "epub"]

    /// «To download files please Log in» у CB+, картинка `download_guest` и «Guest User» у DCM.
    static func asksToLogIn(_ html: String, site: ComicSite) -> Bool {
        let lower = html.lowercased()
        switch site {
        case .comicBookPlus:
            return lower.contains("to download files please") || lower.contains("action=login&amp;cbpqs=dlid")
        case .digitalComicMuseum:
            let guest = lower.range(of: #"logged in as:(\s|<[^>]*>)*guest user"#, options: .regularExpression) != nil
            return guest || lower.contains("download_guest") || lower.contains("login to download")
        }
    }

    // MARK: - Номер выпуска

    /// «The Beyond 26 - Version 2» при серии «The Beyond» → 26; «Romeo Tubbs 028» → 28;
    /// «Four Favorites #12» → 12. Номер берётся сразу за серией, иначе — последнее
    /// число в названии, если это не год.
    static func issueNumber(title: String, series: String?) -> Double? {
        let number = #"#?\s*(\d{1,4}(?:\.\d+)?)"#
        if let series, !series.isEmpty, title.lowercased().hasPrefix(series.lowercased()) {
            let rest = String(title.dropFirst(series.count))
            return first(#"^\s*"# + number + #"\b"#, in: rest).flatMap(Double.init)
        }
        guard let last = all(#"(?:^|\s)"# + number + #"(?=\s|$|\s*[-–(])"#, in: title).last,
              let value = Double(last), !(1900...2100).contains(value) else { return nil }
        return value
    }

    // MARK: - Разбор

    static func matches(_ pattern: String, in string: String) -> [[String]] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) else { return [] }
        let source = string as NSString
        return regex.matches(in: string, range: NSRange(location: 0, length: source.length)).map { match in
            (1..<match.numberOfRanges).map { index in
                let range = match.range(at: index)
                return range.location == NSNotFound ? "" : source.substring(with: range)
            }
        }
    }

    static func first(_ pattern: String, in string: String) -> String? {
        matches(pattern, in: string).first?.first
    }

    static func all(_ pattern: String, in string: String) -> [String] {
        matches(pattern, in: string).compactMap(\.first)
    }

    static func nonEmpty(_ string: String) -> String? {
        string.isEmpty ? nil : string
    }

    /// Текст из разметки: без тегов, сущности раскрыты, пробелы схлопнуты (переводы строк остаются).
    static func text(_ html: String) -> String {
        let stripped = html.replacingOccurrences(of: #"<[^>]+>"#, with: " ", options: .regularExpression)
        return decode(stripped).replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: #"[ \t\u{00A0}]+"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #" *\n *"#, with: "\n", options: .regularExpression)
            .replacingOccurrences(of: #"\n{3,}"#, with: "\n\n", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func decode(_ string: String) -> String {
        guard string.contains("&") else { return string }
        var result = string
        for (entity, value) in [("&nbsp;", " "), ("&quot;", "\""), ("&#39;", "'"), ("&apos;", "'"), ("&lt;", "<"), ("&gt;", ">"),
                                ("&laquo;", "«"), ("&raquo;", "»"), ("&hellip;", "…"), ("&ndash;", "–"), ("&mdash;", "—")] {
            result = result.replacingOccurrences(of: entity, with: value)
        }
        for match in matches(#"&#(x?[0-9a-fA-F]+);"#, in: result) {
            let code = match[0]
            let scalar = code.hasPrefix("x") || code.hasPrefix("X") ? UInt32(code.dropFirst(), radix: 16) : UInt32(code)
            if let scalar, let character = Unicode.Scalar(scalar) {
                result = result.replacingOccurrences(of: "&#\(code);", with: String(character))
            }
        }
        return result.replacingOccurrences(of: "&amp;", with: "&")
    }
}
