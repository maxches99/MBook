import Foundation

/// Языки распознавания по метаданным книги (ADR-062). Vision принимает список в порядке
/// предпочтения; книга без языка или на незнакомом — русский, английский, украинский.
public enum OCRLanguages {
    /// Когда язык книги неизвестен.
    public static let defaults = ["ru-RU", "en-US", "uk-UA"]

    /// Двухбуквенный код языка книги → код Vision.
    static let visionCodes: [String: String] = [
        "ru": "ru-RU", "uk": "uk-UA", "en": "en-US", "de": "de-DE", "fr": "fr-FR", "it": "it-IT", "es": "es-ES", "pt": "pt-BR",
    ]
    static let threeLetter: [String: String] = [
        "rus": "ru", "ukr": "uk", "eng": "en", "deu": "de", "ger": "de", "fra": "fr", "fre": "fr", "ita": "it", "spa": "es", "por": "pt",
    ]

    /// Двухбуквенный код языка книги («ru», «ru-RU», «rus», «en_GB»), если он среди поддерживаемых.
    public static func primary(of language: String?) -> String? {
        guard let raw = language?.lowercased().trimmingCharacters(in: .whitespaces), !raw.isEmpty else { return nil }
        let head = String(raw.split(whereSeparator: { $0 == "-" || $0 == "_" }).first ?? "")
        let code = threeLetter[head] ?? head
        return visionCodes[code] == nil ? nil : code
    }

    /// Список для запроса. Язык книги — первым, английский — следом (цитаты, названия);
    /// `supported` — то, что умеет распознаватель на этом устройстве: остальное отбрасывается.
    public static func languages(forBookLanguage language: String?, supported: [String]? = nil) -> [String] {
        var result: [String]
        if let code = primary(of: language), let vision = visionCodes[code] {
            result = code == "en" ? [vision] : [vision, "en-US"]
        } else {
            result = defaults
        }
        if let supported {
            let known = Set(supported.map { $0.lowercased() })
            result = result.filter { known.contains($0.lowercased()) }
        }
        return result
    }
}
