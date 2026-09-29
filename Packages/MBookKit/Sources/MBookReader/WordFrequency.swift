import Foundation

// MARK: - Частотные списки слов (ADR-065)

/// Ранги слов языка по частоте: чем меньше номер, тем чаще слово. Список — первые
/// 10 000 форм слов из субтитров (`scripts/build-word-frequency.sh`), по одному в
/// строке файла: номер строки и есть ранг. Слова вне списка — редкие: ранга у них нет.
public struct WordFrequency: Sendable {
    /// Сколько слов в файле каждого языка.
    public static let listSize = 10_000

    private let ranks: [String: Int]
    public let count: Int

    /// Список из слов по убыванию частоты (в тестах и для своих словарей).
    public init(words: [String]) {
        var ranks: [String: Int] = [:]
        ranks.reserveCapacity(words.count)
        for (index, word) in words.enumerated() where ranks[word] == nil { ranks[word] = index + 1 }
        self.ranks = ranks
        count = words.count
    }

    /// Ранг слова, начиная с 1; nil — слова нет в списке. Слово — без учёта регистра
    /// и «ё» — как оно стоит в тексте.
    public func rank(of word: String) -> Int? {
        let key = Self.normalize(word)
        return ranks[key] ?? ranks[key.replacingOccurrences(of: "\u{2019}", with: "'")]
    }

    static func normalize(_ word: String) -> String {
        word.precomposedStringWithCanonicalMapping.lowercased()
    }

    // MARK: Языки и загрузка

    /// Язык без региона: «en-GB» и «pt_BR» — «en» и «pt».
    public static func baseLanguage(_ code: String?) -> String? {
        guard let code, !code.isEmpty else { return nil }
        let identifier = code.replacingOccurrences(of: "_", with: "-")
        let base = Locale(identifier: identifier).language.languageCode?.identifier
            ?? String(identifier.split(separator: "-").first ?? "")
        return base.isEmpty ? nil : base.lowercased()
    }

    /// Языки, для которых в приложении есть список.
    public static let supportedLanguages: [String] = ["en", "de", "fr", "es", "it", "pt", "ru"]

    public static func isSupported(_ language: String?) -> Bool {
        baseLanguage(language).map(supportedLanguages.contains) ?? false
    }

    private final class Store: @unchecked Sendable {
        let lock = NSLock()
        var loaded: [String: WordFrequency?] = [:]
    }

    private static let store = Store()

    /// Встроенный список языка; читается с диска один раз за запуск.
    public static func bundled(for language: String?) -> WordFrequency? {
        guard let code = baseLanguage(language), supportedLanguages.contains(code) else { return nil }
        store.lock.lock()
        defer { store.lock.unlock() }
        if let cached = store.loaded[code] { return cached }
        let list = load(code)
        store.loaded[code] = .some(list)
        return list
    }

    private static func load(_ code: String) -> WordFrequency? {
        guard let url = Bundle.module.url(forResource: code, withExtension: "txt", subdirectory: "WordFrequency"),
              let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let words = text.split(whereSeparator: \.isNewline).map(String.init)
        return words.isEmpty ? nil : WordFrequency(words: words)
    }
}
