import Foundation
import MBookTypeset
import NaturalLanguage

/// Упоминание имени из словаря имён в тексте.
public struct AtlasMention: Sendable, Hashable {
    /// Номер имени в `AtlasScan.names`.
    public let entry: Int
    public let position: AtlasPosition
    public let length: Int
    /// Номер абзаца в главе — для соседства «персонаж и место в одном абзаце».
    public let paragraph: Int

    public init(entry: Int, position: AtlasPosition, length: Int, paragraph: Int) {
        self.entry = entry
        self.position = position
        self.length = length
        self.paragraph = paragraph
    }
}

/// Как имя стоит в тексте: после «в», «из», «in», «at» — похоже на место; после
/// «сказал», «князь», «Mr» — на человека. Плюс голоса системного разметчика имён.
public struct AtlasFeatures: Sendable, Hashable {
    public var total = 0
    /// После предлога места.
    public var locative = 0
    /// После глагола речи или титула, перед глаголом речи.
    public var person = 0
    /// Системный разметчик назвал местом / человеком.
    public var taggedPlace = 0
    public var taggedPerson = 0
    /// Формы слова и сколько раз встретились.
    public var forms: [String: Int] = [:]
    /// Формы не после предлога — скорее именительный падеж: «Москва», а не «Москве».
    public var plainForms: [String: Int] = [:]

    public init() {}
}

/// Разметка имён системой: где в абзаце начинаются места и люди (смещения UTF-16).
public typealias AtlasNameTagging = (_ paragraph: String) -> (places: Set<Int>, people: Set<Int>)

/// Один проход по тексту книги: упоминания имён по порядку и признаки «место или
/// человек». Глава за главой — текст целиком в памяти не держим.
public struct AtlasScanner {
    public let names: [NameIndex.Entry]
    public private(set) var mentions: [AtlasMention] = []
    public private(set) var features: [AtlasFeatures]
    private var tagger: AtlasNameTagging?
    /// Сколько знаков ещё можно отдать разметчику: он медленный, книге хватит образца.
    private var taggingBudget: Int
    private var index: [String: Int] = [:]
    private var shortened: [String: Int] = [:]
    private static let pattern = try! NSRegularExpression(pattern: #"\p{L}[\p{L}’'\-]*"#)

    public init(names: [NameIndex.Entry], tagger: AtlasNameTagging? = nil, taggingBudget: Int = 300_000) {
        self.names = names
        self.tagger = tagger
        self.taggingBudget = taggingBudget
        features = Array(repeating: AtlasFeatures(), count: names.count)
        for (number, entry) in names.enumerated() {
            let key = AtlasPlace.key(entry)
            if index[key] == nil { index[key] = number }
        }
        // Основы одного имени бывают длиннее ключа на одну-две буквы (как в `NameIndex.merged`).
        for (key, number) in index {
            for cut in 1...2 where key.count - cut >= 3 {
                let short = String(key.dropLast(cut))
                if index[short] == nil, shortened[short] == nil { shortened[short] = number }
            }
        }
    }

    /// Имя по слову текста: та же основа или длиннее/короче ключа на одну-две буквы.
    func entry(for word: String) -> Int? {
        let stem = BookSearch.stem(word).lowercased()
        if let found = index[stem] { return found }
        for cut in 1...2 where stem.count - cut >= 3 {
            if let found = index[String(stem.dropLast(cut))] { return found }
        }
        return shortened[stem]
    }

    public mutating func add(spine: Int, text: String) {
        let string = text as NSString
        guard string.length > 0 else { return }
        var breaks: [Int] = []
        for location in 0..<string.length where string.character(at: location) == 0x0A {
            breaks.append(location)
        }
        var paragraph = 0
        var taggedParagraph = -1
        var taggedPlaces = Set<Int>(), taggedPeople = Set<Int>()
        for match in Self.pattern.matches(in: text, range: NSRange(location: 0, length: string.length)) {
            let location = match.range.location
            guard let first = string.substring(with: NSRange(location: location, length: 1)).unicodeScalars.first,
                  CharacterSet.uppercaseLetters.contains(first) else { continue }
            let word = string.substring(with: match.range).trimmingCharacters(in: CharacterSet(charactersIn: "-’'"))
            guard word.count >= 2, let number = entry(for: word) else { continue }
            while paragraph < breaks.count, breaks[paragraph] < location { paragraph += 1 }
            mentions.append(AtlasMention(entry: number, position: AtlasPosition(spine: spine, offset: location),
                                         length: match.range.length, paragraph: paragraph))
            var feature = features[number]
            feature.total += 1
            feature.forms[word, default: 0] += 1
            let previous = Self.word(in: string, before: location)?.lowercased()
            let next = Self.word(in: string, after: location + match.range.length)?.lowercased()
            let weight = previous.map(Self.locativeWeight) ?? 0
            if weight > 0 {
                feature.locative += weight >= 1 ? 1 : 0
            } else if previous.map({ !Self.nonPlainBefore.contains($0) }) ?? true {
                feature.plainForms[word, default: 0] += 1
            }
            if let previous, Self.personBefore.contains(previous) { feature.person += 1 }
            else if let next, Self.speechVerbs.contains(next) { feature.person += 1 }
            if tagger != nil, taggingBudget > 0 {
                if taggedParagraph != paragraph {
                    taggedParagraph = paragraph
                    let start = paragraph == 0 ? 0 : breaks[paragraph - 1] + 1
                    let end = paragraph < breaks.count ? breaks[paragraph] : string.length
                    let body = string.substring(with: NSRange(location: start, length: end - start))
                    taggingBudget -= (body as NSString).length
                    let tags = tagger?(body) ?? (places: [], people: [])
                    taggedPlaces = Set(tags.places.map { $0 + start })
                    taggedPeople = Set(tags.people.map { $0 + start })
                }
                if taggedPlaces.contains(location) { feature.taggedPlace += 1 }
                if taggedPeople.contains(location) { feature.taggedPerson += 1 }
            }
            features[number] = feature
        }
    }

    public func finish() -> AtlasScan {
        AtlasScan(names: names, mentions: mentions, features: features)
    }

    // MARK: - Окружение слова

    /// Предыдущее слово через пробелы и открывающие кавычки; знак препинания между — нет слова.
    static func word(in text: NSString, before location: Int) -> String? {
        var end = location
        while end > 0, [0x20, 0xA0, 0xAB, 0x201E, 0x201C, 0x22].contains(text.character(at: end - 1)) { end -= 1 }
        var start = end
        while start > 0, isLetter(text.character(at: start - 1)) || text.character(at: start - 1) == 0x2D { start -= 1 }
        guard start < end else { return nil }
        return text.substring(with: NSRange(location: start, length: end - start))
    }

    static func word(in text: NSString, after location: Int) -> String? {
        var start = location
        while start < text.length, [0x20, 0xA0, 0xBB, 0x201C, 0x201D, 0x22].contains(text.character(at: start)) { start += 1 }
        var end = start
        while end < text.length, isLetter(text.character(at: end)) { end += 1 }
        guard start < end else { return nil }
        return text.substring(with: NSRange(location: start, length: end - start))
    }

    private static func isLetter(_ unit: unichar) -> Bool {
        guard let scalar = UnicodeScalar(unit) else { return false }
        return CharacterSet.letters.contains(scalar)
    }

    /// Предлоги места: 1 — уверенно («в Москве», «in London»), 0,5 — шумные
    /// («смотрел на Пьера»): форма после них не именительная, но и место не подтверждает.
    /// «у» не берём: «у Ростовых» — про людей.
    static func locativeWeight(_ word: String) -> Double {
        if strongLocatives.contains(word) { return 1 }
        if weakLocatives.contains(word) { return 0.5 }
        return 0
    }

    static let strongLocatives: Set<String> = [
        "в", "во", "из", "изо", "под", "до", "через", "около", "возле", "близ", "из-под", "из-за",
        "in", "at", "from", "near", "into", "towards", "toward", "across", "outside", "inside", "through",
        "nach", "aus", "im", "à", "en", "vers", "depuis", "desde", "hacia", "em",
    ]
    static let weakLocatives: Set<String> = ["на", "по", "за", "над", "to", "bei", "zu", "de", "a", "da", "no", "na", "di"]
    /// После этих форма не именительная, но и не место: «о Москве», «с Пьером», «к Наташе».
    static let nonPlainBefore: Set<String> = ["о", "об", "обо", "про", "с", "со", "к", "ко", "от", "у", "при", "перед", "без"]
    static let personBefore: Set<String> = [
        "сказал", "сказала", "ответил", "ответила", "спросил", "спросила", "подумал", "подумала", "закричал",
        "закричала", "прошептал", "прошептала", "воскликнул", "воскликнула", "говорил", "говорила",
        "князь", "княжна", "княгиня", "граф", "графиня", "барон", "баронесса", "генерал", "капитан", "доктор",
        "said", "asked", "replied", "cried", "thought", "mr", "mrs", "miss", "sir", "lady", "lord", "dr", "captain",
        "monsieur", "madame", "mademoiselle", "herr", "frau", "señor", "señora", "signor", "signora",
    ]
    static let speechVerbs: Set<String> = [
        "сказал", "сказала", "ответил", "ответила", "спросил", "спросила", "подумал", "подумала", "улыбнулся",
        "улыбнулась", "засмеялся", "засмеялась", "said", "asked", "replied", "smiled", "laughed", "thought", "sagte",
        "dit", "dijo", "disse",
    ]
}

/// Итог прохода: имена, их упоминания по порядку текста и признаки.
public struct AtlasScan: Sendable {
    public let names: [NameIndex.Entry]
    public let mentions: [AtlasMention]
    public let features: [AtlasFeatures]

    public init(names: [NameIndex.Entry], mentions: [AtlasMention], features: [AtlasFeatures]) {
        self.names = names
        self.mentions = mentions
        self.features = features
    }

    public static let empty = AtlasScan(names: [], mentions: [], features: [])

    /// Номер имени по ключу места.
    public func entry(forKey key: String) -> Int? {
        names.firstIndex { AtlasPlace.key($0) == key }
    }
}

/// Строчка вокруг упоминания для списка: обрезана по словам, с подсветкой.
public enum AtlasSnippet {
    public static func make(text: NSString, offset: Int, length: Int, radius: Int = 70) -> (text: String, highlight: NSRange) {
        let location = min(max(offset, 0), text.length)
        let length = min(length, text.length - location)
        var start = max(0, location - radius)
        var end = min(text.length, location + length + radius)
        // До границы слова и не через абзац.
        while start > 0, start < location, !isBreak(text.character(at: start - 1)) { start += 1 }
        while end < text.length, end > location + length, !isBreak(text.character(at: end)) { end -= 1 }
        for index in stride(from: location - 1, through: start, by: -1) where text.character(at: index) == 0x0A {
            start = index + 1
            break
        }
        if let newline = (location + length..<end).first(where: { text.character(at: $0) == 0x0A }) { end = newline }
        let raw = text.substring(with: NSRange(location: start, length: end - start))
        let leading = start > 0 && text.character(at: start - 1) != 0x0A ? "…" : ""
        let trailing = end < text.length && text.character(at: end) != 0x0A ? "…" : ""
        let trimmedLeading = raw.prefix { $0 == " " }.utf16.count
        let body = raw.trimmingCharacters(in: .whitespaces)
        let highlight = NSRange(location: (leading as NSString).length + location - start - trimmedLeading, length: length)
        return (leading + body + trailing, highlight)
    }

    private static func isBreak(_ unit: unichar) -> Bool {
        unit == 0x20 || unit == 0x0A || unit == 0xA0
    }
}

/// Системный разметчик имён (`NLTagger`, `.nameType`): на пробе русский он узнаёт
/// не всегда («в Москву» — место, «из Москвы» — нет), поэтому это лишь голос
/// рядом с предлогами, а не решение.
public enum AtlasSystemTagger {
    public static func make(language: String?) -> AtlasNameTagging {
        let tagger = NLTagger(tagSchemes: [.nameType])
        let code = language.map { NLLanguage($0) }
        return { paragraph in
            tagger.string = paragraph
            if let code { tagger.setLanguage(code, range: paragraph.startIndex..<paragraph.endIndex) }
            var places = Set<Int>(), people = Set<Int>()
            tagger.enumerateTags(in: paragraph.startIndex..<paragraph.endIndex, unit: .word, scheme: .nameType,
                                 options: [.omitWhitespace, .omitPunctuation, .omitOther]) { tag, range in
                let offset = paragraph.utf16.distance(from: paragraph.utf16.startIndex, to: range.lowerBound.samePosition(in: paragraph.utf16) ?? paragraph.utf16.startIndex)
                if tag == .placeName { places.insert(offset) } else if tag == .personalName { people.insert(offset) }
                return true
            }
            return (places, people)
        }
    }
}
