import Foundation
import MBookTypeset

/// Пол голоса.
public enum VoiceGender: String, Codable, Sendable, CaseIterable {
    case male, female
}

/// Кто говорит реплику и откуда это известно.
public struct LineAttribution: Codable, Sendable, Equatable {
    public enum Source: String, Codable, Sendable {
        /// Ремарка: «сказал Пьер», «Harry said».
        case remark
        /// Слова автора перед репликой с двоеточием: «Пьер сказал:».
        case colon
        /// Чередование в обмене репликами без ремарок.
        case alternation
        /// Модель на устройстве.
        case model
    }

    /// Персонаж — основа имени в нижнем регистре (как `NameIndex.Entry.stem`); nil — неизвестно кто.
    public var speaker: String?
    /// Имя для списка — как чаще всего написано в книге.
    public var name: String?
    /// Пол говорящего по самой реплике («сказала», «she said») — даже если имени нет.
    public var gender: VoiceGender?
    public var source: Source?

    public init(speaker: String? = nil, name: String? = nil, gender: VoiceGender? = nil, source: Source? = nil) {
        self.speaker = speaker
        self.name = name
        self.gender = gender
        self.source = source
    }

    public static let unknown = LineAttribution()
}

/// Ответ модели по одной реплике: имя, как она его написала, и пол.
public struct ModelLineAnswer: Codable, Sendable, Equatable {
    public var name: String?
    public var gender: VoiceGender?

    public init(name: String?, gender: VoiceGender?) {
        self.name = name
        self.gender = gender
    }
}

/// Имена книги → персонаж. Сравнивается основа: «Наташу», «Наташей», «Наташа» —
/// одна запись; как у «Связей», но здесь без модели и с отсевом служебных слов.
public struct NameMatcher: Sendable {
    public let entries: [NameIndex.Entry]
    private let byStem: [String: NameIndex.Entry]

    public init(_ entries: [NameIndex.Entry]) {
        self.entries = entries
        var map: [String: NameIndex.Entry] = [:]
        for entry in entries where map[entry.stem.lowercased()] == nil { map[entry.stem.lowercased()] = entry }
        byStem = map
    }

    /// Запись для слова с заглавной; служебные слова и короткие основы — нет.
    public func entry(forWord word: String) -> NameIndex.Entry? {
        guard let first = word.unicodeScalars.first, CharacterSet.uppercaseLetters.contains(first) else { return nil }
        let stem = BookSearch.stem(word).lowercased()
        guard stem.count >= 3 else { return nil }
        if let exact = byStem[stem] { return exact }
        guard stem.count >= 4 else { return nil }
        let hits = entries.filter { entry in
            let known = entry.stem.lowercased()
            return known.count >= 4 && (known.hasPrefix(stem) || stem.hasPrefix(known))
        }
        return hits.count == 1 ? hits[0] : nil
    }

    /// Имя из ответа модели («Андрей Болконский», «Наташу»): по словам.
    public func entry(forName raw: String) -> NameIndex.Entry? {
        for word in raw.split(whereSeparator: { !$0.isLetter && $0 != "-" && $0 != "’" && $0 != "'" }) {
            if let entry = entry(forWord: String(word)) { return entry }
        }
        return nil
    }
}

/// Кто говорит: детерминированно, по ремаркам и чередованию. Модель — потом и
/// только для того, что здесь не решилось.
public enum SpeakerAttribution {
    // MARK: - Слова

    /// Основы русских глаголов речи; глагол — основа + окончание прошедшего времени.
    static let russianVerbStems: [String] = [
        "сказа", "спроси", "ответи", "отвеча", "крикну", "крича", "закрича", "прокрича", "шепта", "прошепта", "зашепта",
        "шепну", "воскликну", "проговори", "говори", "заговори", "произнё", "произне", "пробормота", "бормота",
        "переби", "возрази", "добави", "продолжа", "замети", "повтори", "подтверди", "отозва", "буркну", "проворча",
        "ворча", "вздохну", "усмехну", "засмея", "рассмея", "улыбну", "позва", "окликну", "нача", "обрати", "согласи",
        "рявкну", "протяну", "выдохну", "взмоли", "всхлипну", "процеди", "огрызну", "хмыкну", "промолви", "молви",
        "отрез", "объясни", "предложи", "призна", "сообщи", "напомни", "удиви", "поинтересова", "уточни", "спохвати",
        "пропе", "вскрича", "простона", "пискну", "фыркну", "заключи", "закончи", "подхвати", "поправи", "откликну",
        "заяви", "созна", "вмеша", "встави", "успокои", "утеши", "приказа", "скомандова",
        "попроси", "умоля", "взвизгну", "пролепета", "залепета", "выпали", "выкрикну", "резюмирова", "констатирова",
        "отпарирова", "парирова", "передразни", "поддакну", "пожалова", "осведоми",
    ]

    static let englishVerbs: Set<String> = [
        "said", "says", "say", "asked", "asks", "replied", "replies", "answered", "answers", "shouted", "cried", "cries",
        "whispered", "whispers", "muttered", "mutters", "murmured", "murmurs", "called", "exclaimed", "added", "continued",
        "began", "snapped", "demanded", "insisted", "laughed", "sighed", "protested", "agreed", "observed", "remarked",
        "suggested", "explained", "repeated", "retorted", "growled", "breathed", "interrupted", "told", "spoke", "yelled",
        "screamed", "groaned", "admitted", "declared", "announced", "inquired", "enquired", "responded", "stammered",
        "stuttered", "pleaded", "begged", "hissed", "grumbled", "chuckled", "gasped", "sobbed", "mumbled", "ventured",
        "conceded", "corrected", "concluded", "warned", "urged", "wondered", "went", "thought", "returned", "rejoined",
    ]

    static let malePronouns: Set<String> = ["он", "he", "him"]
    static let femalePronouns: Set<String> = ["она", "she", "her"]

    /// Русский глагол речи и пол по окончанию: «сказала» — женский, «сказал» — мужской.
    static func russianVerb(_ word: String) -> (isVerb: Bool, gender: VoiceGender?) {
        let lower = word.lowercased()
        // Мужской род без «л»: «произнёс», «произнес».
        if lower == "произнёс" || lower == "произнес" { return (true, .male) }
        let endings: [(String, VoiceGender?)] = [
            ("лась", .female), ("лся", .male), ("лись", nil), ("ла", .female), ("ло", nil), ("ли", nil), ("л", .male),
        ]
        guard let (ending, gender) = endings.first(where: { lower.hasSuffix($0.0) }) else { return (false, nil) }
        let base = String(lower.dropLast(ending.count))
        guard base.count >= 3, russianVerbStems.contains(where: { base.hasPrefix($0) }) else { return (false, nil) }
        return (true, gender)
    }

    struct Token {
        let text: String
        let lower: String
    }

    static func tokens(_ text: String) -> [Token] {
        text.split(whereSeparator: { !$0.isLetter && $0 != "-" && $0 != "’" && $0 != "'" })
            .map { word in
                let trimmed = word.trimmingCharacters(in: CharacterSet(charactersIn: "-’'"))
                return Token(text: trimmed, lower: trimmed.lowercased())
            }
            .filter { !$0.text.isEmpty }
    }

    /// Что говорит ремарка: персонаж (если назван рядом с глаголом речи) и пол.
    /// `requireVerb: false` — ремарка-действие: «Пьер обернулся» в начале абзаца.
    static func read(remark text: String, names: NameMatcher, requireVerb: Bool = true) -> LineAttribution? {
        let words = tokens(text)
        guard !words.isEmpty else { return nil }
        var verbIndex: Int?
        var gender: VoiceGender?
        for (index, word) in words.enumerated() {
            let russian = russianVerb(word.text)
            if russian.isVerb {
                verbIndex = index
                gender = russian.gender
                break
            }
            if englishVerbs.contains(word.lower) {
                verbIndex = index
                break
            }
        }
        if let verb = verbIndex {
            // Имя рядом с глаголом: «сказал Пьер», «Пьер сказал», «said Harry Potter».
            // Глагол первым — инверсия, имя после («сказал Пьер»); иначе подлежащее перед
            // глаголом («Наташа позвала Петю» — говорит Наташа, а не Петя).
            let after = [verb + 1, verb + 2, verb + 3]
            let before = [verb - 1, verb - 2, verb - 3]
            let window = (verb == 0 ? after + before : before + after).filter(words.indices.contains)
            for index in window {
                if malePronouns.contains(words[index].lower) || femalePronouns.contains(words[index].lower) {
                    gender = gender ?? (malePronouns.contains(words[index].lower) ? .male : .female)
                    break
                }
                if let entry = names.entry(forWord: words[index].text) {
                    return LineAttribution(speaker: entry.stem.lowercased(), name: entry.name, gender: gender, source: .remark)
                }
            }
            return gender.map { LineAttribution(gender: $0, source: .remark) }
        }
        guard !requireVerb else { return nil }
        for word in words.prefix(3) {
            if let entry = names.entry(forWord: word.text) {
                return LineAttribution(speaker: entry.stem.lowercased(), name: entry.name, source: .remark)
            }
        }
        return nil
    }

    // MARK: - Глава

    /// Кто говорит каждую реплику главы. `model` — ответы модели по ключу реплики
    /// (`DialogueLine.key`): используются там, где ремарки и чередование не помогли.
    public static func attribute(
        _ script: DialogueScript, in text: String, names: NameMatcher,
        model: [String: ModelLineAnswer] = [:]
    ) -> [LineAttribution] {
        let string = text as NSString
        var result = script.lines.map { line -> LineAttribution in
            // Ремарка внутри абзаца — самое надёжное.
            var gender: VoiceGender?
            for remark in line.remarks {
                let words = string.substring(with: remark)
                if let found = read(remark: words, names: names, requireVerb: false) {
                    if found.speaker != nil { return found }
                    gender = gender ?? found.gender
                }
            }
            // Слова автора с двоеточием перед репликой: «Пьер сказал:».
            if let narration = line.precedingNarration {
                let words = string.substring(with: narration).trimmingCharacters(in: .whitespacesAndNewlines)
                if words.hasSuffix(":"), let found = read(remark: lastSentence(words), names: names), found.speaker != nil {
                    return LineAttribution(speaker: found.speaker, name: found.name, gender: found.gender, source: .colon)
                }
            }
            return gender.map { LineAttribution(gender: $0, source: .remark) } ?? .unknown
        }
        alternate(&result, script: script)
        // Модель — для оставшихся, и снова чередование: её ответ может замкнуть обмен.
        guard !model.isEmpty else { return result }
        var changed = false
        for (index, line) in script.lines.enumerated() where result[index].speaker == nil {
            guard let answer = model[line.key] else { continue }
            if let raw = answer.name, let entry = names.entry(forName: raw) {
                result[index] = LineAttribution(speaker: entry.stem.lowercased(), name: entry.name,
                                                gender: result[index].gender ?? answer.gender, source: .model)
                changed = true
            } else if let raw = answer.name, let stem = Self.adHocStem(raw) {
                // Персонажа нет в «Именах» (редкое имя, «старуха»): берём как назвала модель.
                result[index] = LineAttribution(speaker: stem, name: raw, gender: result[index].gender ?? answer.gender, source: .model)
                changed = true
            } else if result[index].gender == nil, let gender = answer.gender {
                result[index].gender = gender
            }
        }
        if changed { alternate(&result, script: script) }
        return result
    }

    /// Имя, которого нет в словаре: основа первого слова с заглавной; служебное — нет.
    static func adHocStem(_ raw: String) -> String? {
        let words = tokens(raw)
        guard let word = words.first(where: { $0.text.first?.isUppercase == true }) ?? words.first,
              word.text.count >= 2, !["unknown", "narrator", "неизвестно", "рассказчик"].contains(word.lower) else { return nil }
        return "~" + BookSearch.stem(word.text).lowercased()
    }

    static func lastSentence(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: CharacterSet(charactersIn: ": "))
        guard let cut = trimmed.lastIndex(where: { ".!?…".contains($0) }) else { return trimmed }
        return String(trimmed[trimmed.index(after: cut)...])
    }

    /// Чередование: в разговоре двоих без ремарок реплики идут через одну. Неясная
    /// реплика получает того, кто говорил через одну до (или после) неё, если
    /// между ними говорил другой. Пол реплики, если известен, должен совпасть.
    static func alternate(_ result: inout [LineAttribution], script: DialogueScript) {
        guard script.lines.count > 2 else { return }
        var genders: [String: VoiceGender] = [:]
        for attribution in result {
            if let speaker = attribution.speaker, let gender = attribution.gender { genders[speaker] = gender }
        }
        func linked(_ a: Int, _ b: Int) -> Bool {
            let (low, high) = a < b ? (a, b) : (b, a)
            guard low >= 0, high < script.lines.count else { return false }
            return (low + 1...high).allSatisfy(script.continuesExchange)
        }
        var changed = true
        var rounds = 0
        while changed, rounds < 8 {
            changed = false
            rounds += 1
            for index in result.indices where result[index].speaker == nil {
                for (far, near) in [(index - 2, index - 1), (index + 2, index + 1)] where linked(index, far) {
                    guard let candidate = result[far].speaker, let between = result[near].speaker, between != candidate
                    else { continue }
                    if let gender = result[index].gender, let known = genders[candidate], known != gender { continue }
                    result[index] = LineAttribution(speaker: candidate, name: result[far].name,
                                                    gender: result[index].gender, source: .alternation)
                    changed = true
                    break
                }
            }
        }
    }
}
