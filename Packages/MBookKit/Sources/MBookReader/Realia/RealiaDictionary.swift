import Foundation

// MARK: - Словарь реалий (ADR-120)

/// Раздел словаря реалий.
public enum RealiaSection: String, CaseIterable, Sendable, Hashable {
    case ranks, estates, money, length, weight, volume, area, clothing, transport, household, church, military

    public var title: String {
        switch self {
        case .ranks: String(localized: "Чины")
        case .estates: String(localized: "Сословия и обращения")
        case .money: String(localized: "Деньги")
        case .length: String(localized: "Меры длины")
        case .weight: String(localized: "Меры веса")
        case .volume: String(localized: "Меры объёма")
        case .area: String(localized: "Меры площади")
        case .clothing: String(localized: "Одежда")
        case .transport: String(localized: "Транспорт и дорога")
        case .household: String(localized: "Быт")
        case .church: String(localized: "Церковь")
        case .military: String(localized: "Военное")
        }
    }

    /// Значок раздела (SF Symbols).
    public var symbol: String {
        switch self {
        case .ranks: "chevron.up.2"
        case .estates: "person.3"
        case .money: "rublesign.circle"
        case .length, .area: "ruler"
        case .weight: "scalemass"
        case .volume: "drop"
        case .clothing: "tshirt"
        case .transport: "car.side"
        case .household: "house"
        case .church: "building.columns"
        case .military: "shield"
        }
    }
}

/// Мера: одна единица в метрах, килограммах, литрах или квадратных метрах.
public struct RealiaMeasure: Sendable, Hashable {
    public enum Kind: Sendable, Hashable { case length, weight, volume, area }
    public let kind: Kind
    public let value: Double
    /// Мера «на глаз» (косая сажень, куль): точного значения нет.
    public let isApproximate: Bool
}

/// Чем считали деньги.
public enum RealiaCurrency: String, Sendable, Hashable {
    case silver, assign, credit, gold
    /// Бумажка, которая была и ассигнацией (до 1849 года), и кредитным билетом.
    case paper
}

/// Деньги: номинал в копейках и чем считали.
public struct RealiaMoney: Sendable, Hashable {
    public let kopecks: Double?
    /// Номинал после реформы 1897 года (империал стал 15 рублями).
    public let kopecks1897: Double?
    public let currency: RealiaCurrency
}

/// Чин или обращение по чину.
public struct RealiaRank: Sendable, Hashable {
    public enum Track: String, Sendable, Hashable { case civil, army, navy, court, cossack, address }
    /// Класс Табели о рангах (у обращения — диапазон классов); nil — вне Табели.
    public let classes: ClosedRange<Int>?
    /// Класс после реформы 1884 года, если он другой.
    public let after1884: Int?
    public let track: Track
}

/// Статья словаря.
public struct RealiaEntry: Sendable, Hashable, Identifiable {
    /// Заголовок без «ё», ударений и заглавных — постоянный ключ («скрыть это слово»).
    public let id: String
    public let title: String
    public let section: RealiaSection
    /// Когда реалия была в ходу; nil — не ограничено.
    public let since: Int?
    public let until: Int?
    /// 1 — редкое слово (размечается всегда), 2 — полузнакомое, 3 — знакомое и сегодня.
    public let familiarity: Int
    public let explanation: String
    public let measure: RealiaMeasure?
    public let money: RealiaMoney?
    public let rank: RealiaRank?
    /// Существительное, которое бывает прилагательным: только если за ним не идёт слово.
    public let standsAlone: Bool
    /// Только со строчной буквы: с заглавной это имя («Катенька»).
    public let lowercaseOnly: Bool
    /// Не размечать, если следующее слово — одно из этих («фунт стерлингов»).
    public let notBefore: Set<String>

    /// Годы в ходу для карточки: «1722–1917», «до 1918 года», «с 1839 года»; nil — без ограничений.
    public var era: String? {
        switch (since, until) {
        case let (from?, to?): "\(String(from))–\(String(to))"
        case let (nil, to?): String(localized: "до \(String(to)) года")
        case let (from?, nil): String(localized: "с \(String(from)) года")
        case (nil, nil): nil
        }
    }

    /// Была ли реалия в ходу в этом году (неизвестный год — да).
    public func isCurrent(in year: Int?) -> Bool {
        guard let year else { return true }
        if let since, year < since { return false }
        if let until, year > until { return false }
        return true
    }
}

/// Словарь реалий русской классики: статьи, их формы и стоп-слова. Источник —
/// текстовый файл `Resources/Realia/realia-ru.txt` (формат описан в его шапке):
/// одна статья — одна строка, формы пишутся основой с перечнем окончаний, поэтому
/// словарь легко дополнять руками и смотреть в диффе.
public struct RealiaDictionary: Sendable {
    /// Форма статьи: слова в нормальном виде (строчные, «е» вместо «ё», без ударений).
    struct Phrase: Sendable, Hashable {
        let words: [String]
        let entry: Int
    }

    public struct ParseError: Error, CustomStringConvertible, Equatable {
        public let line: Int
        public let message: String
        public var description: String { "realia-ru.txt:\(line): \(message)" }
    }

    public let entries: [RealiaEntry]
    /// Слова, которые сами по себе не размечаются никогда (омонимы).
    public let stopWords: Set<String>
    /// Формы по первому слову; длинные сочетания — первыми.
    let phrases: [String: [Phrase]]
    /// Начала однословных форм (4 буквы) — кому имеет смысл спрашивать лемму.
    let prefixes: Set<String>
    /// Одна и та же однословная форма у двух статей: побеждает первая (в тестах — пусто).
    let ambiguousForms: [String]
    private let index: [String: Int]

    public func entry(_ id: String) -> RealiaEntry? { index[id].map { entries[$0] } }

    /// Сколько всего форм (для журнала решений и тестов).
    public var formCount: Int { phrases.values.reduce(0) { $0 + $1.count } }

    // MARK: Встроенный словарь

    private final class Store: @unchecked Sendable {
        let lock = NSLock()
        var loaded = false
        var dictionary: RealiaDictionary?
    }

    private static let store = Store()

    /// Словарь из ресурсов пакета; читается один раз за запуск.
    public static var bundled: RealiaDictionary? {
        store.lock.lock()
        defer { store.lock.unlock() }
        if store.loaded { return store.dictionary }
        store.loaded = true
        guard let url = Bundle.module.url(forResource: "realia-ru", withExtension: "txt", subdirectory: "Realia"),
              let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        store.dictionary = try? parse(text)
        return store.dictionary
    }

    // MARK: Нормализация

    /// Слово для сравнения: строчные, «е» вместо «ё», без знаков ударения и мягких
    /// переносов, дефисы — обычным минусом.
    public static func normalize<S: StringProtocol>(_ word: S) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in word.lowercased().unicodeScalars {
            switch scalar.value {
            case 0x0300, 0x0301, 0x00AD: continue
            case 0x0451: scalars.append("е")
            case 0x2010, 0x2011: scalars.append("-")
            default: scalars.append(scalar)
            }
        }
        return String(scalars)
    }

    // MARK: Разбор

    public static func parse(_ text: String) throws -> RealiaDictionary {
        var macros: [Character: [String]] = [:]
        var stop: Set<String> = []
        var section: RealiaSection?
        var entries: [RealiaEntry] = []
        var forms: [[[String]]] = []
        var ids: [String: Int] = [:]

        for (offset, raw) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            let lineNumber = offset + 1
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#") else { continue }
            if line.hasPrefix("%") {
                let parts = line.dropFirst().split(separator: "=", maxSplits: 1)
                guard parts.count == 2, let name = parts[0].trimmingCharacters(in: .whitespaces).first,
                      parts[0].trimmingCharacters(in: .whitespaces).count == 1
                else { throw ParseError(line: lineNumber, message: "набор окончаний: «%X = …»") }
                macros[name] = parts[1].split(separator: "|", omittingEmptySubsequences: false)
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                continue
            }
            if line.hasPrefix("!") {
                for word in line.dropFirst().split(separator: ",") {
                    let value = normalize(word.trimmingCharacters(in: .whitespaces))
                    if !value.isEmpty { stop.insert(value) }
                }
                continue
            }
            if line.hasPrefix("[") {
                guard line.hasSuffix("]"), let value = RealiaSection(rawValue: String(line.dropFirst().dropLast()))
                else { throw ParseError(line: lineNumber, message: "неизвестный раздел \(line)") }
                section = value
                continue
            }
            guard let section else { throw ParseError(line: lineNumber, message: "статья вне раздела") }
            let fields = splitFields(line)
            guard fields.count == 6 else {
                throw ParseError(line: lineNumber, message: "полей \(fields.count), а нужно 6")
            }
            let title = fields[0]
            let id = normalize(title)
            guard !title.isEmpty, !fields[5].isEmpty else {
                throw ParseError(line: lineNumber, message: "пустой заголовок или пояснение")
            }
            guard ids[id] == nil else { throw ParseError(line: lineNumber, message: "статья «\(title)» уже есть") }
            guard let familiarity = Int(fields[4]), (1...3).contains(familiarity) else {
                throw ParseError(line: lineNumber, message: "известность — 1, 2 или 3")
            }
            let (since, until) = try years(fields[2], line: lineNumber)
            let data = try entryData(fields[3], section: section, line: lineNumber)

            var phrases: Set<[String]> = []
            for form in [title] + fields[1].split(separator: ",").map({ $0.trimmingCharacters(in: .whitespaces) }) where !form.isEmpty {
                for phrase in try expand(form, macros: macros, line: lineNumber) {
                    if phrase.count == 1, stop.contains(phrase[0]) {
                        throw ParseError(line: lineNumber, message: "форма «\(phrase[0])» — в стоп-листе")
                    }
                    phrases.insert(phrase)
                }
            }
            ids[id] = entries.count
            forms.append(Array(phrases))
            entries.append(RealiaEntry(
                id: id, title: title, section: section, since: since, until: until,
                familiarity: familiarity, explanation: fields[5],
                measure: data.measure, money: data.money, rank: data.rank,
                standsAlone: data.alone, lowercaseOnly: data.lower, notBefore: data.notBefore
            ))
        }

        var phrases: [String: [Phrase]] = [:]
        var singles: [String: Int] = [:]
        var ambiguous: [String] = []
        var prefixes: Set<String> = []
        for (entry, list) in forms.enumerated() {
            for words in list {
                if words.count == 1 {
                    if let other = singles[words[0]], other != entry {
                        ambiguous.append(words[0])
                        continue
                    }
                    singles[words[0]] = entry
                    prefixes.insert(String(words[0].prefix(4)))
                }
                phrases[words[0], default: []].append(Phrase(words: words, entry: entry))
            }
        }
        for key in phrases.keys {
            phrases[key]?.sort { ($0.words.count, $1.entry) > ($1.words.count, $0.entry) }
        }
        return RealiaDictionary(
            entries: entries, stopWords: stop, phrases: phrases, prefixes: prefixes,
            ambiguousForms: ambiguous.sorted(), index: ids
        )
    }

    /// Поля через «|» — но не внутри скобок, где «|» разделяет окончания.
    static func splitFields(_ line: String) -> [String] {
        var fields: [String] = []
        var current = ""
        var depth = 0
        for character in line {
            switch character {
            case "(": depth += 1; current.append(character)
            case ")": depth -= 1; current.append(character)
            case "|" where depth == 0:
                fields.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
            default: current.append(character)
            }
        }
        fields.append(current.trimmingCharacters(in: .whitespaces))
        return fields
    }

    private static func years(_ field: String, line: Int) throws -> (Int?, Int?) {
        guard !field.isEmpty else { return (nil, nil) }
        let parts = field.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2 else { throw ParseError(line: line, message: "годы: «1722-1917», «-1918» или «1839-»") }
        let since = parts[0].isEmpty ? nil : Int(parts[0])
        let until = parts[1].isEmpty ? nil : Int(parts[1])
        guard (parts[0].isEmpty || since != nil), (parts[1].isEmpty || until != nil), since != nil || until != nil
        else { throw ParseError(line: line, message: "годы: «\(field)»") }
        return (since, until)
    }

    private struct EntryData {
        var measure: RealiaMeasure?
        var money: RealiaMoney?
        var rank: RealiaRank?
        var alone = false
        var lower = false
        var notBefore: Set<String> = []
    }

    private static func entryData(_ field: String, section: RealiaSection, line: Int) throws -> EntryData {
        var result = EntryData()
        var values: [String: String] = [:]
        var approximate = false
        for item in field.split(separator: ";").map({ $0.trimmingCharacters(in: .whitespaces) }) where !item.isEmpty {
            let pair = item.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            switch pair[0] {
            case "approx": approximate = true
            case "alone": result.alone = true
            case "lower": result.lower = true
            case "not" where pair.count == 2:
                result.notBefore = Set(pair[1].split(separator: "/").map { normalize($0) })
            case "m", "kg", "l", "ha", "m2", "kop", "kop1897", "cur", "class", "after1884", "track":
                guard pair.count == 2 else { throw ParseError(line: line, message: "«\(item)» без значения") }
                values[pair[0]] = pair[1]
            default:
                throw ParseError(line: line, message: "неизвестное поле «\(item)»")
            }
        }
        func number(_ key: String) throws -> Double? {
            guard let raw = values[key] else { return nil }
            guard let value = Double(raw), value > 0 else { throw ParseError(line: line, message: "\(key)=\(raw)") }
            return value
        }
        if let value = try number("m") { result.measure = RealiaMeasure(kind: .length, value: value, isApproximate: approximate) }
        if let value = try number("kg") { result.measure = RealiaMeasure(kind: .weight, value: value, isApproximate: approximate) }
        if let value = try number("l") { result.measure = RealiaMeasure(kind: .volume, value: value, isApproximate: approximate) }
        if let value = try number("m2") { result.measure = RealiaMeasure(kind: .area, value: value, isApproximate: approximate) }
        if let value = try number("ha") {
            result.measure = RealiaMeasure(kind: .area, value: value * 10_000, isApproximate: approximate)
        }
        if let raw = values["cur"] {
            guard let currency = RealiaCurrency(rawValue: raw) else { throw ParseError(line: line, message: "cur=\(raw)") }
            result.money = RealiaMoney(kopecks: try number("kop"), kopecks1897: try number("kop1897"), currency: currency)
        } else if values["kop"] != nil {
            throw ParseError(line: line, message: "kop= без cur=")
        }
        if let raw = values["track"] {
            guard let track = RealiaRank.Track(rawValue: raw) else { throw ParseError(line: line, message: "track=\(raw)") }
            var classes: ClosedRange<Int>?
            if let value = values["class"] {
                let bounds = value.split(separator: "-").compactMap { Int($0) }
                guard (1...2).contains(bounds.count), bounds.allSatisfy({ (1...14).contains($0) }),
                      bounds.first! <= bounds.last!
                else { throw ParseError(line: line, message: "class=\(value)") }
                classes = bounds.first!...bounds.last!
            }
            var after: Int?
            if let value = values["after1884"] {
                guard let number = Int(value), (1...14).contains(number) else {
                    throw ParseError(line: line, message: "after1884=\(value)")
                }
                after = number
            }
            result.rank = RealiaRank(classes: classes, after1884: after, track: track)
        } else if values["class"] != nil {
            throw ParseError(line: line, message: "class= без track=")
        }
        return result
    }

    /// Форма → все сочетания слов: «рубл(ь|я) серебром» → [[рубль, серебром], [рубля, серебром]].
    static func expand(_ form: String, macros: [Character: [String]], line: Int) throws -> [[String]] {
        var result: [[String]] = [[]]
        for word in form.split(separator: " ") {
            let variants = try expandWord(Substring(word), macros: macros, line: line)
            result = result.flatMap { prefix in variants.map { prefix + [$0] } }
        }
        return result.filter { !$0.isEmpty && $0.allSatisfy { !$0.isEmpty } }
    }

    private static func expandWord(_ word: Substring, macros: [Character: [String]], line: Int) throws -> [String] {
        var variants = [""]
        var index = word.startIndex
        while index < word.endIndex {
            let character = word[index]
            var options: [String]
            if character == "(" {
                guard let close = word[index...].firstIndex(of: ")") else {
                    throw ParseError(line: line, message: "нет «)» в «\(word)»")
                }
                options = word[word.index(after: index)..<close].split(separator: "|", omittingEmptySubsequences: false).map(String.init)
                index = word.index(after: close)
            } else if character == "%" {
                let name = word.index(after: index)
                guard name < word.endIndex, let set = macros[word[name]] else {
                    throw ParseError(line: line, message: "неизвестный набор окончаний в «\(word)»")
                }
                options = set
                index = word.index(after: name)
            } else {
                let end = word[index...].firstIndex(where: { $0 == "(" || $0 == "%" }) ?? word.endIndex
                options = [String(word[index..<end])]
                index = end
            }
            variants = variants.flatMap { prefix in options.map { prefix + $0 } }
        }
        return variants.map { normalize($0) }
    }
}
