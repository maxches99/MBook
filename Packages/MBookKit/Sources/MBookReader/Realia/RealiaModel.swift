import Foundation

// MARK: - Настройки, плотность и карточка реалии (ADR-120)

/// Настройки комментария: включён ли он у книги — своё у каждой книги; плотность
/// и скрытые слова — общие для всех книг (скрыл «бричку» — она не нужна нигде).
public struct RealiaSettings: Sendable, Equatable {
    /// Плотность: 1 — только редкие слова, 2 — и полузнакомые, 3 — все.
    public static let densities = 1...3
    public static let defaultDensity = 2

    /// nil — читатель ещё не решал: можно предложить.
    public var enabled: Bool?
    public var suggestionDismissed = false
    public var density = RealiaSettings.defaultDensity
    public var hidden: Set<String> = []

    public init(enabled: Bool? = nil, suggestionDismissed: Bool = false, density: Int = RealiaSettings.defaultDensity,
                hidden: Set<String> = []) {
        self.enabled = enabled
        self.suggestionDismissed = suggestionDismissed
        self.density = density
        self.hidden = hidden
    }

    static func enabledKey(_ book: UUID) -> String { "realia.book.\(book.uuidString)" }
    static func suggestionKey(_ book: UUID) -> String { "realia.suggested.\(book.uuidString)" }
    static let densityKey = "realia.density"
    static let hiddenKey = "realia.hidden"

    public static func load(book: UUID, defaults: UserDefaults) -> RealiaSettings {
        var settings = RealiaSettings()
        if defaults.object(forKey: enabledKey(book)) != nil { settings.enabled = defaults.bool(forKey: enabledKey(book)) }
        settings.suggestionDismissed = defaults.bool(forKey: suggestionKey(book))
        if defaults.object(forKey: densityKey) != nil {
            settings.density = min(max(defaults.integer(forKey: densityKey), densities.lowerBound), densities.upperBound)
        }
        settings.hidden = Set(defaults.stringArray(forKey: hiddenKey) ?? [])
        return settings
    }

    public func save(book: UUID, defaults: UserDefaults) {
        if let enabled { defaults.set(enabled, forKey: Self.enabledKey(book)) } else { defaults.removeObject(forKey: Self.enabledKey(book)) }
        defaults.set(suggestionDismissed, forKey: Self.suggestionKey(book))
        defaults.set(density, forKey: Self.densityKey)
        defaults.set(hidden.sorted(), forKey: Self.hiddenKey)
    }
}

/// Какие из найденных реалий разметить.
public enum RealiaSelection {
    /// Плотность пропускает слово этой известности.
    public static func allows(familiarity: Int, density: Int) -> Bool { familiarity <= density }

    /// Разметка главы: по плотности, без скрытых слов и только первое вхождение
    /// каждой реалии в главе — повторы уже знакомы читателю.
    public static func marks(_ matches: [RealiaMatch], dictionary: RealiaDictionary, density: Int, hidden: Set<String>) -> [RealiaMatch] {
        var seen: Set<String> = []
        var result: [RealiaMatch] = []
        for match in matches.sorted(by: { $0.plainOffset < $1.plainOffset }) {
            guard !hidden.contains(match.entryID), let entry = dictionary.entry(match.entryID),
                  allows(familiarity: entry.familiarity, density: density),
                  seen.insert(match.entryID).inserted else { continue }
            result.append(match)
        }
        return result
    }
}

/// Предложить ли комментарий: книга по-русски и, скорее всего, классика — написана
/// до 1931 года, помечена как классика или историческая проза, или её автор — из
/// списка классиков XIX века.
public enum RealiaSuggestion {
    /// Год написания (первой публикации), до которого включительно книгу предлагаем.
    public static let lastYear = 1930

    static let tagHints = ["классик", "classic", "историческ", "historical", "xix век", "19th century", "дореволюц"]
    static let classicAuthors = [
        "пушкин", "гоголь", "лермонтов", "тургенев", "толстой", "достоевский", "чехов", "гончаров", "лесков",
        "островский", "салтыков", "грибоедов", "некрасов", "карамзин", "фонвизин", "крылов", "аксаков", "писемский",
        "герцен", "бунин", "куприн", "мамин-сибиряк", "короленко", "гаршин", "помяловский", "радищев", "жуковский",
        "державин", "чернышевский", "мельников-печерский", "загоскин", "лажечников", "булгарин", "сологуб",
    ]

    public static func isRussian(_ language: String?) -> Bool {
        guard let language else { return false }
        return WordFrequency.baseLanguage(language) == "ru"
    }

    public static func isLikely(language: String?, year: Int?, tags: [String], authors: [String]) -> Bool {
        guard isRussian(language) else { return false }
        if let year, year <= lastYear { return true }
        let tagText = tags.map { RealiaDictionary.normalize($0) }
        if tagText.contains(where: { tag in tagHints.contains { tag.contains($0) } }) { return true }
        let authorText = authors.map { RealiaDictionary.normalize($0) }
        return authorText.contains { author in classicAuthors.contains { author.contains($0) } }
    }
}

// MARK: - Карточка

/// Что показать в карточке реалии: пояснение словаря и пересчёт под год книги.
public struct RealiaFacts: Sendable, Equatable {
    /// «1 верста = 1,0668 км».
    public var exact: String?
    /// «пять вёрст ≈ 5,33 км».
    public var quantity: String?
    /// «10 руб. золотом».
    public var nominal: String?
    /// Для ассигнаций: «≈ 28,6 коп. серебром» и курс «3,5 : 1».
    public var silver: String?
    public var rate: String?
    /// «≈ 2 000–3 000 ₽».
    public var today: RealiaMoneyMath.Estimate?
    /// У реалии нет номинала («ассигнация», «кредитный билет»): оценка — за один рубль.
    public var perRuble = false
    /// Класс в год книги и, если он другой, после 1884 года.
    public var rankClass: Int?
    public var rankClassAfter1884: Int?
    public var address: String?
    /// Вне Табели о рангах (нижний чин, должность).
    public var outsideTable = false

    public static func make(entry: RealiaEntry, match: RealiaMatch?, year: Int?, ladder: RankLadder?) -> RealiaFacts {
        var facts = RealiaFacts()
        let quantity = match?.quantity
        if let measure = entry.measure {
            facts.exact = "1 " + entry.title + " = " + RealiaConversion.exact(measure)
            if let quantity, quantity != 1, let match {
                let words = match.quantitySurface.map { $0 + " " + match.surface } ?? match.surface
                facts.quantity = words + " ≈ " + RealiaConversion.approximate(measure, quantity: quantity)
            }
        }
        if let money = entry.money {
            let count = quantity ?? 1
            facts.perRuble = money.kopecks == nil
            if let nominal = RealiaMoneyMath.nominal(money, year: year) {
                facts.nominal = RealiaConversion.money(kopecks: nominal * count) + " "
                    + RealiaConversion.currencyWord(money.currency, year: year)
            }
            let isAssignation = money.currency == .assign || (money.currency == .paper && RealiaMoneyMath.paperIsAssignation(year: year))
            if isAssignation, let rate = RealiaMoneyMath.assignationRate(year: year ?? 1839) {
                facts.rate = RealiaConversion.number(rate, fraction: 2) + " : 1"
                // Номинала нет (сама «ассигнация») — пересчитываем рубль.
                let kopecks = (RealiaMoneyMath.nominal(money, year: year) ?? 100) * (money.kopecks == nil ? 1 : count)
                facts.silver = "≈ " + RealiaConversion.money(kopecks: kopecks / rate) + " серебром"
            }
            let base = RealiaMoney(kopecks: money.kopecks ?? 100, kopecks1897: money.kopecks1897, currency: money.currency)
            if let silver = RealiaMoneyMath.silverKopecks(base, quantity: money.kopecks == nil ? 1 : count, year: year) {
                facts.today = RealiaMoneyMath.estimate(silverKopecks: silver, year: year)
            }
        }
        if let rank = entry.rank, rank.track != .address {
            if let value = RankLadder.effectiveClass(of: entry, year: year) {
                facts.rankClass = value
                if let after = rank.after1884, after != value, year == nil || year! < 1884 { facts.rankClassAfter1884 = after }
                facts.address = ladder?.address(forClass: value)
            } else if rank.classes == nil {
                facts.outsideTable = true
            }
        }
        return facts
    }
}

/// Карточка реалии: статья, место в тексте и пересчёт.
public struct RealiaCard: Sendable, Equatable, Identifiable {
    public let id = UUID()
    public let entry: RealiaEntry
    public let match: RealiaMatch?
    public let facts: RealiaFacts
    /// Год книги, под который посчитан пересчёт.
    public let year: Int?
}

/// Объяснение модели для слова, которого нет в словаре: не справка, а догадка.
public struct RealiaExplanation: Sendable, Equatable, Identifiable {
    public enum State: Sendable, Equatable {
        case working
        case done
        case unavailable(String)
        case failed(String)
    }

    public let id = UUID()
    public let word: String
    public var text = ""
    public var state: State = .working
}

/// Запрос к модели на устройстве: коротко, по-русски, без пересказа сюжета.
enum RealiaPrompts {
    static func explain(word: String, context: String, year: Int?) -> RecapRequest {
        let era = year.map { " The book was written around \($0)." } ?? ""
        return RecapRequest(
            kind: .answer,
            instructions: """
            You help a modern reader of Russian classic literature. Explain the given old word or expression — \
            a rank, coin, measure, garment, carriage, household or church item, or custom of Imperial Russia — \
            in Russian, in 1–3 short sentences, as a footnote would. Use the sentence only to pick the right meaning; \
            do not retell the plot or mention characters. If you are not sure what it means, say so plainly in Russian \
            instead of guessing.\(era)
            """,
            prompt: "Слово: \(word)\nПредложение: \(context)",
            maxTokens: 220
        )
    }
}
