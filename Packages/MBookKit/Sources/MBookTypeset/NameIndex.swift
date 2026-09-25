import Foundation

/// Имена в книге — персонажи, места: слово с заглавной буквы посреди
/// предложения, которое со строчной почти не встречается. Падежи сводятся по
/// основе («Наташа», «Наташу», «Наташей» — одно имя). Без словарей и сети:
/// статистика по тексту самой книги.
public enum NameIndex {
    public struct Entry: Sendable, Hashable, Identifiable {
        /// Как имя чаще всего написано — обычно именительный падеж.
        public let name: String
        /// Основа — по ней ищутся все упоминания.
        public let stem: String
        public let count: Int
        public let firstSpine: Int
        public let firstOffset: Int
        public var id: String { stem }
    }

    /// Слова, которые пишут с заглавной не только в именах: обращения,
    /// местоимения вежливости, частые начала реплик после тире.
    static let stopwords: Set<String> = [
        "бог", "господь", "господи", "боже", "вы", "вас", "вам", "ваш", "ваша", "ваше", "ваши", "мистер", "миссис",
        "мисс", "сэр", "леди", "лорд", "господин", "госпожа", "пан", "пани", "да", "нет", "ну", "ох", "ах", "эй",
        "the", "and", "but", "mr", "mrs", "miss", "sir", "lady", "lord", "i", "oh", "yes", "no",
    ]

    struct Tally {
        var forms: [String: Int] = [:]
        var midSentence = 0
        var total = 0
        var firstSpine = Int.max
        var firstOffset = Int.max
    }

    /// `chapters` — тексты глав в порядке чтения (номер в spine и текст без переносов).
    public static func names(in chapters: [(spine: Int, text: String)], limit: Int = 200) -> [Entry] {
        var tallies: [String: Tally] = [:]
        var lowercase: [String: Int] = [:]
        let pattern = try! NSRegularExpression(pattern: #"\p{L}[\p{L}’'\-]*"#)
        for chapter in chapters {
            let text = chapter.text as NSString
            for match in pattern.matches(in: chapter.text, range: NSRange(location: 0, length: text.length)) {
                let word = text.substring(with: match.range).trimmingCharacters(in: CharacterSet(charactersIn: "-’'"))
                guard word.count >= 2, let first = word.unicodeScalars.first else { continue }
                let lower = word.lowercased()
                guard CharacterSet.uppercaseLetters.contains(first) else {
                    lowercase[BookSearch.stem(lower).lowercased(), default: 0] += 1
                    continue
                }
                // ВСЁ ЗАГЛАВНЫМИ — заголовок или крик, не имя.
                guard word.dropFirst().contains(where: \.isLowercase), !stopwords.contains(lower) else { continue }
                let stem = BookSearch.stem(word).lowercased()
                var tally = tallies[stem] ?? Tally()
                tally.forms[word, default: 0] += 1
                tally.total += 1
                if !isSentenceStart(text, before: match.range.location) { tally.midSentence += 1 }
                if chapter.spine < tally.firstSpine || (chapter.spine == tally.firstSpine && match.range.location < tally.firstOffset) {
                    tally.firstSpine = chapter.spine
                    tally.firstOffset = match.range.location
                }
                tallies[stem] = tally
            }
        }
        tallies = merged(tallies)
        let entries = tallies.compactMap { stem, tally -> Entry? in
            // Имя: встречается хотя бы трижды, хотя бы дважды посреди фразы и со
            // строчной — редко (иначе это обычное слово в начале предложений).
            guard tally.total >= 3, tally.midSentence >= 2,
                  Double(lowercase[stem] ?? 0) < Double(tally.total) * 0.2 else { return nil }
            let name = tally.forms.max { ($0.value, $1.key) < ($1.value, $0.key) }?.key ?? stem
            return Entry(name: name, stem: BookSearch.stem(name), count: tally.total,
                         firstSpine: tally.firstSpine, firstOffset: tally.firstOffset)
        }
        return Array(entries.sorted { ($0.count, $1.name) > ($1.count, $0.name) }.prefix(limit))
    }

    /// Основы одного имени бывают разной длины: «Асмодей» → «Асмод», «Асмодея» →
    /// «Асмоде». Группа, чья основа продолжает более короткую не больше чем на
    /// две буквы, вливается в неё.
    static func merged(_ tallies: [String: Tally]) -> [String: Tally] {
        var result: [String: Tally] = [:]
        for stem in tallies.keys.sorted(by: { ($0.count, $0) < ($1.count, $1) }) {
            guard let tally = tallies[stem] else { continue }
            let target = result.keys.filter { stem.hasPrefix($0) && stem.count - $0.count <= 2 }.max { $0.count < $1.count }
            guard let target, var into = result[target] else {
                result[stem] = tally
                continue
            }
            for (form, count) in tally.forms { into.forms[form, default: 0] += count }
            into.total += tally.total
            into.midSentence += tally.midSentence
            if (tally.firstSpine, tally.firstOffset) < (into.firstSpine, into.firstOffset) {
                into.firstSpine = tally.firstSpine
                into.firstOffset = tally.firstOffset
            }
            result[target] = into
        }
        return result
    }

    /// Начало предложения: перед словом (через пробелы и кавычки) — точка,
    /// вопрос, восклицание, многоточие, тире реплики, перевод строки или начало текста.
    static func isSentenceStart(_ text: NSString, before location: Int) -> Bool {
        var index = location - 1
        while index >= 0 {
            let unit = text.character(at: index)
            switch unit {
            case 0x20, 0xA0, 0x00AB, 0x201E, 0x201C, 0x22, 0x27, 0x28: // пробелы, кавычки, скобка
                index -= 1
            case 0x2E, 0x21, 0x3F, 0x2026, 0x0A, 0x2028, 0x2014, 0x2013, 0x2D, 0x3A:
                return true
            default:
                return false
            }
        }
        return true
    }
}
