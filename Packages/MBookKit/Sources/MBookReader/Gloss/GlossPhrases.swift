import Foundation

// MARK: - Подстрочник: выражения из нескольких слов (ADR-107)

/// Выражение, у которого одна глосса на несколько слов: фразовый глагол («give up»),
/// отделяемая приставка немецкого глагола («kommt … an»), устойчивый оборот («of course»,
/// «tout à coup», «потому что»). По словам такое не переводится: «give» + «up» —
/// «дать» + «вверх».
public struct GlossPhrase: Sendable, Hashable, Codable {
    public enum Kind: String, Sendable, Codable, Hashable {
        case phrasalVerb, separableVerb, idiom
    }

    /// Номера слов предложения, по возрастанию. Подряд — не обязательно: «turned the lights off».
    public var tokens: [Int]
    /// Что переводить: словарная форма выражения («turn off», «se rendre compte»).
    public var canonical: String
    public var kind: Kind

    public init(tokens: [Int], canonical: String, kind: Kind) {
        self.tokens = tokens
        self.canonical = canonical
        self.kind = kind
    }

    /// Слова идут подряд — глосса стоит над всем выражением, иначе — над первым словом.
    public var isContiguous: Bool {
        zip(tokens, tokens.dropFirst()).allSatisfy { $1 == $0 + 1 }
    }

    public var title: String {
        switch kind {
        case .phrasalVerb: String(localized: "фразовый глагол")
        case .separableVerb: String(localized: "глагол с отделяемой приставкой")
        case .idiom: String(localized: "устойчивое выражение")
        }
    }
}

/// Поиск выражений в предложении: правила для фразовых глаголов (en) и отделяемых
/// приставок (de) и списки частых оборотов для en, de, fr, es, ru. Списки маленькие и
/// честные: редкие идиомы находит модель на устройстве в разборе предложения.
public enum GlossPhrases {
    /// Выражения предложения без пересечений: сначала обороты из списка (длинные
    /// раньше коротких), потом фразовые глаголы и приставки.
    public static func find(in tokens: [GlossToken], sentence: String, language: String) -> [GlossPhrase] {
        guard tokens.count >= 2 else { return [] }
        var used = Set<Int>()
        var result: [GlossPhrase] = []
        func take(_ phrase: GlossPhrase) {
            guard phrase.tokens.count >= 2, phrase.tokens.allSatisfy({ !used.contains($0) }) else { return }
            used.formUnion(phrase.tokens)
            result.append(phrase)
        }
        let patterns = (lists[language] ?? []).sorted { $0.elements.count > $1.elements.count }
        for pattern in patterns {
            var start = 0
            while start < tokens.count {
                if let matched = pattern.match(tokens, from: start, excluding: used) {
                    take(GlossPhrase(tokens: matched, canonical: pattern.canonical, kind: .idiom))
                    start = (matched.last ?? start) + 1
                } else {
                    start += 1
                }
            }
        }
        switch language {
        case "en": phrasalVerbs(tokens, sentence: sentence).forEach(take)
        case "de": separableVerbs(tokens, sentence: sentence).forEach(take)
        default: break
        }
        return result.sorted { $0.tokens[0] < $1.tokens[0] }
    }

    // MARK: Фразовые глаголы

    static let particles: Set<String> = [
        "up", "down", "out", "off", "away", "back", "over", "on", "in", "through", "around",
        "about", "along", "together", "apart", "forward", "by",
    ]

    /// Глагол + частица («gave up»), или глагол, одно-два слова дополнения и частица
    /// («turned the lights off», «put it on»). Частицей считается только то, что
    /// разметка назвала частицей: «up» в «looked up the street» — предлог.
    static func phrasalVerbs(_ tokens: [GlossToken], sentence: String) -> [GlossPhrase] {
        var result: [GlossPhrase] = []
        let string = sentence as NSString
        for (index, token) in tokens.enumerated() where token.wordClass == .verb {
            var particle: Int?
            for distance in 1...3 {
                let next = index + distance
                guard next < tokens.count, !boundary(between: tokens[next - 1], and: tokens[next], in: string) else { break }
                let candidate = tokens[next]
                if candidate.wordClass == .particle, particles.contains(candidate.lower) {
                    particle = next
                    break
                }
                // Между глаголом и частицей — только короткое дополнение.
                guard [.pronoun, .determiner, .noun, .adjective].contains(candidate.wordClass) else { break }
            }
            guard let particle else { continue }
            let verb = token.base.lowercased()
            result.append(GlossPhrase(tokens: [index, particle], canonical: "\(verb) \(tokens[particle].lower)", kind: .phrasalVerb))
        }
        return result
    }

    // MARK: Отделяемые приставки

    static let separablePrefixes: Set<String> = [
        "an", "auf", "aus", "ab", "ein", "mit", "nach", "vor", "zurück", "weg", "los", "fest", "her", "hin",
        "heraus", "herein", "hinaus", "weiter", "zusammen", "fort", "bei", "zu", "vorbei", "herum", "um",
    ]

    /// Немецкий главный член предложения: глагол на втором месте, приставка — в конце
    /// предложения или перед запятой («Er kommt morgen an» → «ankommt»). Разметки
    /// частей речи для немецкого нет, поэтому второе место считаем сами: после
    /// местоимения или имени — второе слово; после артикля — первое слово за
    /// существительным (у немецкого существительные с заглавной). «Kommst du mit?» —
    /// вопрос: глагол первый.
    static func separableVerbs(_ tokens: [GlossToken], sentence: String) -> [GlossPhrase] {
        let string = sentence as NSString
        var clauses: [[Int]] = [[]]
        for index in tokens.indices {
            if index > 0, boundary(between: tokens[index - 1], and: tokens[index], in: string) { clauses.append([]) }
            clauses[clauses.count - 1].append(index)
        }
        var result: [GlossPhrase] = []
        for clause in clauses where clause.count >= 3 {
            guard let last = clause.last, separablePrefixes.contains(tokens[last].surface),
                  // Приставка — последнее слово перед знаком препинания или концом предложения.
                  trailingPunctuation(after: tokens[last], in: string)
            else { continue }
            let first = tokens[clause[0]]
            var verb: Int?
            let isQuestion = string.substring(from: tokens[last].range.location + tokens[last].range.length)
                .trimmingCharacters(in: .whitespaces).hasPrefix("?")
            if isQuestion, clause[0] == 0 {
                verb = clause[0]
            } else if first.wordClass == .determiner || GlossText.articles["de"]?.contains(first.lower) == true {
                // Артикль, прилагательные, существительное — и за ним глагол.
                if let noun = clause.dropFirst().first(where: { isCapitalized(tokens[$0].surface) }),
                   let position = clause.firstIndex(of: noun), position + 1 < clause.count - 1 {
                    verb = clause[position + 1]
                }
            } else {
                verb = clause[1]
            }
            guard let verb, verb != last, !isCapitalized(tokens[verb].surface) || verb == 0,
                  !separablePrefixes.contains(tokens[verb].lower) else { continue }
            let canonical = tokens[last].surface + tokens[verb].surface.lowercased()
            result.append(GlossPhrase(tokens: [verb, last], canonical: canonical, kind: .separableVerb))
        }
        return result
    }

    private static func isCapitalized(_ word: String) -> Bool {
        word.first.map { $0.isUppercase } ?? false
    }

    /// Между словами знак, который кончает часть предложения.
    static func boundary(between a: GlossToken, and b: GlossToken, in string: NSString) -> Bool {
        let start = a.range.location + a.range.length
        guard b.range.location > start else { return false }
        let gap = string.substring(with: NSRange(location: start, length: b.range.location - start))
        return gap.contains(where: { ",;:.!?—–()\"«»“”".contains($0) })
    }

    private static func trailingPunctuation(after token: GlossToken, in string: NSString) -> Bool {
        let rest = string.substring(from: token.range.location + token.range.length).trimmingCharacters(in: .whitespaces)
        return rest.isEmpty || ",;:.!?—–)\"«»“”…".contains(rest.first!)
    }

    // MARK: Списки оборотов

    /// Оборот из списка. Запись: слова через пробел; варианты слова — через «|»; «*» в
    /// конце — начало слова; «~» в начале — перед словом может стоять одно лишнее
    /// («s'est rendu compte»); после «=» — словарная форма для перевода. Слово
    /// совпадает с вариантом по написанию или по лемме, без регистра и «ё».
    struct Pattern: Sendable {
        struct Element: Sendable {
            let alternatives: [String]
            let allowsGap: Bool

            func matches(_ token: GlossToken) -> Bool {
                let surface = Pattern.fold(token.surface)
                let lemma = token.lemma.map(Pattern.fold)
                return alternatives.contains { alternative in
                    if alternative.hasSuffix("*") {
                        let stem = String(alternative.dropLast())
                        return surface.hasPrefix(stem) || (lemma?.hasPrefix(stem) ?? false)
                    }
                    return surface == alternative || lemma == alternative
                }
            }
        }

        let elements: [Element]
        let canonical: String

        init(_ line: String) {
            let parts = line.components(separatedBy: " = ")
            let body = parts[0].trimmingCharacters(in: .whitespaces)
            elements = body.split(separator: " ").map { word in
                var text = String(word)
                let gap = text.hasPrefix("~")
                if gap { text.removeFirst() }
                return Element(alternatives: text.split(separator: "|").map { Pattern.fold(String($0)) }, allowsGap: gap)
            }
            canonical = parts.count > 1
                ? parts[1].trimmingCharacters(in: .whitespaces)
                : body.split(separator: " ").map { String($0.split(separator: "|")[0]).replacingOccurrences(of: "~", with: "") }
                    .joined(separator: " ")
        }

        static func fold(_ text: String) -> String {
            text.lowercased().replacingOccurrences(of: "ё", with: "е").replacingOccurrences(of: "\u{2019}", with: "'")
        }

        /// Номера слов, если оборот начинается со слова `start`.
        func match(_ tokens: [GlossToken], from start: Int, excluding used: Set<Int>) -> [Int]? {
            var indices: [Int] = []
            var position = start
            for (number, element) in elements.enumerated() {
                if number == 0 {
                    guard position < tokens.count, !used.contains(position), element.matches(tokens[position]) else { return nil }
                    indices.append(position)
                    position += 1
                    continue
                }
                if position < tokens.count, !used.contains(position), element.matches(tokens[position]) {
                    indices.append(position)
                    position += 1
                } else if element.allowsGap, position + 1 < tokens.count, !used.contains(position + 1),
                          element.matches(tokens[position + 1]) {
                    indices.append(position + 1)
                    position += 2
                } else {
                    return nil
                }
            }
            return indices
        }
    }

    static let lists: [String: [Pattern]] = [
        "en": [
            "of course", "at least", "at last", "at all", "at once", "at first", "after all", "in fact", "in spite of",
            "instead of", "as well as", "as soon as", "as if", "as though", "all of a sudden", "by the way", "in order to",
            "rather than", "even though", "no longer", "once again", "each other", "one another", "a lot of", "kind of",
            "sort of", "had better", "for good", "so far", "at the same time", "on purpose", "by heart", "make sure",
            "take place", "take care of", "pay attention", "look forward to", "look after", "look for", "come across",
            "run into", "get over", "take after", "deal with", "put up with", "get along with", "come up with",
            "run out of", "get rid of", "used to",
        ].map(Pattern.init),
        "de": [
            "zum Beispiel", "auf einmal", "nach und nach", "es gibt", "gibt es = es gibt", "gab es = es gab", "ab und zu",
            "vor allem", "immer noch", "noch nicht", "nicht mehr", "auf jeden Fall", "auf keinen Fall", "zum ersten Mal",
            "eines Tages", "ein bisschen", "ein paar", "so dass", "im Gegenteil", "in der Tat", "zu Hause", "nach Hause",
            "trotzdem noch", "nach wie vor", "so gut wie", "am Ende", "von Zeit zu Zeit",
        ].map(Pattern.init),
        "fr": [
            "tout de suite", "tout à coup", "tout à fait", "tout le monde", "d abord = d'abord", "il y a", "au lieu de",
            "à peine", "à cause de", "grâce à", "parce que", "parce qu = parce que", "bien sûr", "en fait", "en train de",
            "avoir|ai|as|a|avons|avez|ont|avait|avais|avaient|aura|eu ~besoin de = avoir besoin de",
            "se|s|me|m|te|t|nous|vous ~rend* compte = se rendre compte",
            "faire|fais|fait|faisait|font ~semblant = faire semblant",
            "avoir|ai|as|a|avons|avez|ont|avait|avais|avaient|eu peur = avoir peur",
            "en effet", "de nouveau", "à nouveau", "quand même", "tout de même", "de temps en temps", "par exemple",
            "en même temps", "peu à peu", "à la fois",
        ].map(Pattern.init),
        "es": [
            "de repente", "sin embargo", "a pesar de", "hay que", "tener que", "se|me|te|nos|os ~dar cuenta = darse cuenta",
            "darse|darme|darte cuenta = darse cuenta", "echar de menos", "llevar a cabo", "dar a luz", "por fin", "a menudo",
            "de nuevo", "a veces", "tal vez", "acabar de", "volver a", "en cuanto", "por supuesto", "sobre todo",
            "poco a poco", "a lo mejor", "de vez en cuando", "en seguida", "hacer falta", "a la vez",
        ].map(Pattern.init),
        "ru": [
            "потому что", "так как", "тем не менее", "как будто", "в том числе", "до сих пор", "на самом деле", "то есть",
            "так что", "после того как", "для того чтобы", "несмотря на", "в конце концов", "друг друга|другу|другом = друг друга",
            "как раз", "время от времени", "на всякий случай", "в общем", "между тем", "тем более", "по крайней мере",
            "так или иначе", "без сомнения", "ни за что", "во что бы то ни стало", "в то же время", "как только",
            "до того как", "в самом деле", "чуть не", "вряд ли", "сразу же", "все равно = всё равно", "кроме того",
        ].map(Pattern.init),
    ]
}
