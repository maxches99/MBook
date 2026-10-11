import Foundation
import MBookFormats
import Security

/// Что известно о выпуске или томе до поиска (ADR-092): серия, номер выпуска,
/// том и глава, год — из ComicInfo.xml, из записи полки и из имени файла
/// («Saga 012 (2014)», «Batman (2016) 050», «Yotsuba&! Vol.03 Ch.021»).
public struct ComicQuery: Sendable, Hashable {
    public var series: String
    /// Номер выпуска как в файле, без ведущих нулей: «12», «1.5», «12a».
    public var issue: String?
    public var volume: Int?
    public var chapter: Double?
    /// Год обложки.
    public var year: Int?
    /// Год начала серии — «Batman (2016)»: так отличают перезапуски.
    public var seriesYear: Int?
    /// Манга, манхва, маньхуа — ищется в MangaUpdates и AniList.
    public var isManga: Bool
    public var publisher: String?

    public init(series: String, issue: String? = nil, volume: Int? = nil, chapter: Double? = nil, year: Int? = nil,
                seriesYear: Int? = nil, isManga: Bool = false, publisher: String? = nil) {
        self.series = series
        self.issue = issue
        self.volume = volume
        self.chapter = chapter
        self.year = year
        self.seriesYear = seriesYear
        self.isManga = isManga
        self.publisher = publisher
    }

    /// Номер книги в серии: выпуск — у западных комиксов, том (или глава) — у манги.
    public var number: Double? {
        if isManga { return volume.map(Double.init) ?? chapter ?? issue.flatMap(Self.numeric) }
        return issue.flatMap(Self.numeric) ?? volume.map(Double.init)
    }

    /// Строка для поля поиска: «Saga #12», у манги — только серия.
    public var text: String {
        guard !isManga, let issue else { return series }
        return "\(series) #\(issue)"
    }

    /// По записи полки и ComicInfo.xml (если он есть в файле).
    public init(record: BookRecord, info: ComicInfo? = nil) {
        let name = record.originalFileName.map { ($0 as NSString).lastPathComponent } ?? record.title
        var query = Self.parse(name)
        let language = (info?.language ?? record.language ?? "").lowercased().prefix(2)
        query.isManga = record.rightToLeft == true || info?.isManga == true || ["ja", "ko", "zh"].contains(String(language))
            || Self.hasCJK(record.title) || Self.hasCJK(info?.series ?? "")
        if let info {
            if let series = info.series { query.series = series }
            if let number = info.number { query.issue = Self.normalizedNumber(number) }
            if let volume = info.volume.flatMap({ Int($0.trimmingCharacters(in: .whitespaces)) }) {
                // У западных серий в Volume пишут год начала («2016») или номер перезапуска.
                if volume >= 1900 { query.seriesYear = volume } else if query.isManga { query.volume = volume }
            }
            query.year = info.year ?? query.year
            query.publisher = info.publisher
        } else if let series = MetadataMerge.nonEmpty(record.series) {
            query.series = series
        }
        if let index = record.seriesIndex {
            if query.isManga {
                if query.volume == nil, query.chapter == nil, query.issue == nil {
                    if index == index.rounded() { query.volume = Int(index) } else { query.chapter = index }
                }
            } else if query.issue == nil, query.volume == nil {
                query.issue = Self.format(index)
            }
        }
        if query.series.isEmpty { query.series = BookMatching.titleWithoutSeries(record.title) }
        self = query
    }

    /// Совпадает ли серия у источника (или одно из её других названий) с нашей.
    public func matchesSeries(_ name: String, alternatives: [String] = []) -> Bool {
        let mine = Self.seriesKey(series)
        guard !mine.isEmpty else { return false }
        return ([name] + alternatives).contains { Self.seriesKey($0) == mine }
    }

    /// «The Walking Dead (2003)» → «walking dead»; «Yotsuba&!» → «yotsuba».
    static func seriesKey(_ name: String) -> String {
        BookMatching.normalizedTitle(name)
    }

    // MARK: - Разбор имени файла

    static let comicExtensions: Set<String> = ["cbz", "cbr", "cb7", "cbt", "zip", "rar", "7z", "pdf", "epub"]

    /// «Saga 012 (2014) (Digital) (Zone-Empire)» → Saga, №12, 2014.
    /// «Batman (2016) 050» → Batman (серия 2016-го), №50.
    /// «Yotsuba&! Vol.03 Ch.021 [Group]» → Yotsuba&!, том 3, глава 21.
    /// «Ван-Пис. Том 3» → Ван-Пис, том 3.
    public static func parse(_ raw: String) -> ComicQuery {
        var text = raw
        if comicExtensions.contains((text as NSString).pathExtension.lowercased()) {
            text = (text as NSString).deletingPathExtension
        }
        text = text.replacingOccurrences(of: "_", with: " ")
        text = text.replacingOccurrences(of: #"\[[^\]]*\]|\{[^}]*\}"#, with: " ", options: .regularExpression)

        // Скобки — в метку \u{1}: позиция нужна (год до номера — год серии), содержимое — нет.
        var cleaned = ""
        var parenYears: [(offset: Int, year: Int)] = []
        var rest = Substring(text)
        while let open = rest.firstIndex(of: "("), let close = rest[open...].firstIndex(of: ")") {
            cleaned += rest[..<open]
            let inner = rest[rest.index(after: open)..<close].trimmingCharacters(in: .whitespaces)
            if inner.count == 4, let year = Int(inner), (1900...2099).contains(year) {
                parenYears.append(((cleaned as NSString).length, year))
            }
            cleaned += " \u{1} "
            rest = rest[rest.index(after: close)...]
        }
        cleaned += rest
        let string = cleaned as NSString
        let whole = NSRange(location: 0, length: string.length)

        func firstMatch(_ pattern: String) -> NSTextCheckingResult? {
            (try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]))?.firstMatch(in: cleaned, range: whole)
        }

        var cut = string.length
        var issue: String?
        var issueLocation: Int?
        var volume: Int?
        var chapter: Double?
        var markers: [NSRange] = []

        if let match = firstMatch(#"#\s*(\d+(?:\.\d+)?[a-z]?)"#) {
            issue = normalizedNumber(string.substring(with: match.range(at: 1)))
            issueLocation = match.range.location
            cut = min(cut, match.range.location)
            markers.append(match.range)
        }
        if let match = firstMatch(#"(?<![\p{L}\d])(?:vol(?:ume)?\.?\s*|v\.?|т\.\s*|том\s*|tome\s*)(\d{1,3})(?!\d)"#) {
            volume = Int(string.substring(with: match.range(at: 1)))
            cut = min(cut, match.range.location)
            markers.append(match.range)
        }
        if let match = firstMatch(#"(?<![\p{L}\d])(?:ch(?:apter|ap)?\.?\s*|c(?=\d)|гл(?:ава)?\.?\s*)(\d{1,4}(?:\.\d+)?)(?!\d)"#) {
            chapter = Double(string.substring(with: match.range(at: 1)))
            cut = min(cut, match.range.location)
            markers.append(match.range)
        }
        var year: Int?
        if issue == nil, let regex = try? NSRegularExpression(pattern: #"(?<![\p{L}\d#.])(\d{1,4}(?:\.\d{1,2})?)(?![\p{L}\d])"#) {
            // Отдельно стоящее число после названия; последнее — «X-Men 92 001» → 1.
            // Год без скобок (19xx, 20xx) — не номер.
            let numbers = regex.matches(in: cleaned, range: whole).filter { match in
                guard match.range.location > 0, !markers.contains(where: { NSIntersectionRange($0, match.range).length > 0 }) else {
                    return false
                }
                let before = string.substring(to: match.range.location)
                return before.contains { $0.isLetter }
            }
            for match in numbers.reversed() {
                let token = string.substring(with: match.range(at: 1))
                if token.count == 4, let value = Int(token), (1900...2099).contains(value) {
                    year = year ?? value
                    continue
                }
                issue = normalizedNumber(token)
                issueLocation = match.range.location
                cut = min(cut, match.range.location)
                break
            }
        }
        let placeholder = string.range(of: "\u{1}")
        if placeholder.location != NSNotFound { cut = min(cut, placeholder.location) }
        var seriesYear: Int?
        for item in parenYears {
            if let issueLocation, item.offset < issueLocation { seriesYear = seriesYear ?? item.year } else { year = year ?? item.year }
        }
        var series = string.substring(to: cut).replacingOccurrences(of: "\u{1}", with: " ")
        series = series.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        series = series.trimmingCharacters(in: CharacterSet(charactersIn: " -–—:,.#\t"))
        return ComicQuery(series: series, issue: issue, volume: volume, chapter: chapter, year: year, seriesYear: seriesYear)
    }

    /// «012» → «12», «0» → «0», «1.50» → «1.5».
    static func normalizedNumber(_ text: String) -> String {
        var value = text.trimmingCharacters(in: .whitespaces)
        while value.count > 1, value.hasPrefix("0"), value.dropFirst().first?.isNumber == true { value.removeFirst() }
        if value.contains("."), let number = Double(value) { return format(number) }
        return value
    }

    static func numeric(_ text: String) -> Double? {
        let digits = text.replacingOccurrences(of: ",", with: ".").prefix { $0.isNumber || $0 == "." }
        if text.trimmingCharacters(in: .whitespaces) == "½" { return 0.5 }
        return Double(digits)
    }

    static func format(_ number: Double) -> String {
        number == number.rounded() ? String(Int(number)) : String(number)
    }

    static func hasCJK(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            (0x3040...0x30FF).contains(scalar.value) || (0x4E00...0x9FFF).contains(scalar.value) || (0xAC00...0xD7AF).contains(scalar.value)
        }
    }
}

/// Уверенное совпадение для пакета (ADR-092). Выпуск — та же серия и тот же номер;
/// если таких несколько (у «Batman» десяток перезапусков), решает год: начала
/// серии или обложки ±1. Манга — серия по любому из названий; несколько — самая
/// известная, если обгоняет следующую в 10 раз (как у книг).
public enum ComicPick {
    public static func decide(_ query: ComicQuery, candidates: [MetadataCandidate]) -> MetadataPick.Decision {
        guard !candidates.isEmpty else { return .none }
        let sameSeries = candidates.filter { query.matchesSeries($0.series ?? $0.title, alternatives: $0.alternativeTitles) }
        guard !sameSeries.isEmpty else { return .uncertain(Array(candidates.prefix(8))) }
        if query.isManga || candidates.first?.source.isMangaSource == true {
            if sameSeries.count == 1 { return .confident(sameSeries[0]) }
            let ranked = sameSeries.sorted { $0.popularity > $1.popularity }
            if ranked[0].popularity >= max(1, ranked[1].popularity) * MetadataPick.dominance { return .confident(ranked[0]) }
            return .uncertain(ranked)
        }
        guard let number = query.number else { return .uncertain(sameSeries) }
        let sameNumber = sameSeries.filter { $0.seriesIndex == number }
        guard !sameNumber.isEmpty else { return .uncertain(sameSeries) }
        if sameNumber.count == 1 { return .confident(sameNumber[0]) }
        if let seriesYear = query.seriesYear {
            let byStart = sameNumber.filter { $0.seriesYear == seriesYear }
            if byStart.count == 1 { return .confident(byStart[0]) }
        }
        if let year = query.year {
            let byCover = sameNumber.filter { candidate in candidate.year.map { abs($0 - year) <= 1 } ?? false }
            if byCover.count == 1 { return .confident(byCover[0]) }
        }
        return .uncertain(sameNumber)
    }
}

extension MetadataSource {
    /// Источник про мангу: в нём серия — это вся манга, а номер — том.
    public var isMangaSource: Bool { self == .mangaUpdates || self == .aniList }
}

// MARK: - Токены и ключи

/// Токен Metron (или имя и пароль — у старых учётных записей) и ключ ComicVine.
/// Хранятся в Связке ключей только на этом устройстве, в профиль и синхронизацию не идут.
public struct ComicCredentials: Sendable, Equatable {
    public var metronToken: String?
    public var metronUser: String?
    public var metronPassword: String?
    public var comicVineKey: String?

    public init(metronToken: String? = nil, metronUser: String? = nil, metronPassword: String? = nil, comicVineKey: String? = nil) {
        self.metronToken = metronToken
        self.metronUser = metronUser
        self.metronPassword = metronPassword
        self.comicVineKey = comicVineKey
    }

    public var hasMetron: Bool { metronAuthorization != nil }
    public var hasComicVine: Bool { MetadataMerge.nonEmpty(comicVineKey) != nil }

    public func has(_ source: MetadataSource) -> Bool {
        switch source {
        case .metron: hasMetron
        case .comicVine: hasComicVine
        default: true
        }
    }

    /// Заголовок Authorization для Metron: токен — Bearer, имя с паролем — Basic.
    var metronAuthorization: String? {
        if let token = MetadataMerge.nonEmpty(metronToken) { return "Bearer \(token)" }
        guard let user = MetadataMerge.nonEmpty(metronUser), let password = metronPassword, !password.isEmpty else { return nil }
        return "Basic " + Data("\(user):\(password)".utf8).base64EncodedString()
    }

    public enum Account: String, CaseIterable, Sendable {
        case metronToken, metronUser, metronPassword, comicVineKey
    }

    public static let keychainService = "MBook.ComicMetadata"

    /// Что сохранено в Связке ключей.
    public static func stored() -> ComicCredentials {
        ComicCredentials(metronToken: read(.metronToken), metronUser: read(.metronUser),
                         metronPassword: read(.metronPassword), comicVineKey: read(.comicVineKey))
    }

    /// Сохранить или (пустое) удалить.
    public static func save(_ value: String?, for account: Account) {
        let base: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword, kSecAttrService: keychainService, kSecAttrAccount: account.rawValue,
        ]
        SecItemDelete(base as CFDictionary)
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return }
        var query = base
        query[kSecValueData] = Data(value.utf8)
        query[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(query as CFDictionary, nil)
    }

    static func read(_ account: Account) -> String? {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword, kSecAttrService: keychainService, kSecAttrAccount: account.rawValue,
            kSecReturnData: true, kSecMatchLimit: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

/// Настройки сведений о комиксах, которые не секрет.
public enum ComicMetadataSettings {
    static let writesComicInfoKey = "comicMetadata.writesComicInfo"

    /// Записывать принятые сведения в ComicInfo.xml внутри CBZ. По умолчанию — нет:
    /// файл книги меняется, а это должен решить человек.
    public static var writesComicInfo: Bool {
        get { UserDefaults.standard.bool(forKey: writesComicInfoKey) }
        set { UserDefaults.standard.set(newValue, forKey: writesComicInfoKey) }
    }
}
