import Foundation
import NaturalLanguage

/// Языки словаря — двухбуквенные коды («en», «ru»): из заголовка DSL, из `lang=`
/// и названия StarDict («En-Ru», «англо-русский»), иначе — догадка по словам.
enum DictionaryLanguages {
    /// Имя языка в Lingvo («English», «GermanNewSpelling», «SpanishModernSort») → код.
    static func code(lingvoName name: String?) -> String? {
        guard let name = name?.trimmingCharacters(in: .whitespaces), !name.isEmpty else { return nil }
        let lower = name.lowercased()
        if lower.count <= 3, Locale.LanguageCode(lower).isISOLanguage { return String(lower.prefix(2)) }
        let english = Locale(identifier: "en")
        var best: (code: String, length: Int)?
        for code in Locale.LanguageCode.isoLanguageCodes where code.identifier.count == 2 {
            guard let title = english.localizedString(forLanguageCode: code.identifier)?.lowercased(),
                  lower.hasPrefix(title.replacingOccurrences(of: " ", with: "")) || lower.hasPrefix(title) else { continue }
            if best == nil || title.count > best!.length { best = (code.identifier, title.count) }
        }
        return best?.code
    }

    /// Пара языков по названию: «En-Ru», «eng-rus», «English-Russian», «англо-русский».
    static func pair(fromName name: String) -> (String, String)? {
        let russian: [String: String] = [
            "англо": "en", "английский": "en", "русско": "ru", "русский": "ru", "немецко": "de", "немецкий": "de",
            "французско": "fr", "французский": "fr", "испанско": "es", "испанский": "es", "итальяно": "it",
            "итальянский": "it", "украинско": "uk", "украинский": "uk", "латинско": "la", "польско": "pl",
            "польский": "pl", "китайско": "zh", "китайский": "zh", "японско": "ja", "японский": "ja",
        ]
        let words = name.lowercased().split { !$0.isLetter }.map(String.init)
        for (index, word) in words.enumerated() where index + 1 < words.count {
            let first = russian[word] ?? short(word)
            let second = russian[words[index + 1]] ?? short(words[index + 1])
            if let first, let second, first != second { return (first, second) }
        }
        return nil
    }

    private static func short(_ word: String) -> String? {
        let table: [String: String] = [
            "en": "en", "eng": "en", "english": "en", "ru": "ru", "rus": "ru", "russian": "ru",
            "de": "de", "ger": "de", "deu": "de", "german": "de", "fr": "fr", "fra": "fr", "fre": "fr", "french": "fr",
            "es": "es", "spa": "es", "spanish": "es", "it": "it", "ita": "it", "italian": "it",
            "uk": "uk", "ukr": "uk", "ukrainian": "uk", "la": "la", "lat": "la", "latin": "la",
            "pl": "pl", "pol": "pl", "polish": "pl", "zh": "zh", "chi": "zh", "chinese": "zh", "ja": "ja", "jpn": "ja", "japanese": "ja",
        ]
        return table[word]
    }

    /// Язык по образцу текста (заголовки слов, тексты статей).
    static func guess(_ sample: [String]) -> String? {
        let text = sample.joined(separator: " ")
        guard !text.isEmpty else { return nil }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        guard let language = recognizer.dominantLanguage, language != .undetermined else { return nil }
        return String(language.rawValue.prefix(2))
    }

    /// Двухбуквенный код из кода книги: «ru-RU», «rus», «en_GB» → «ru», «en».
    static func normalize(_ code: String?) -> String? {
        guard let code = code?.trimmingCharacters(in: .whitespaces).lowercased(), !code.isEmpty else { return nil }
        let base = String(code.split { $0 == "-" || $0 == "_" }.first ?? "")
        if base.count == 2 { return base }
        return short(base) ?? (base.count >= 2 ? String(base.prefix(2)) : nil)
    }
}
