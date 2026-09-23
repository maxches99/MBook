import Foundation

/// Контракт нормализации текста (ARCHITECTURE §5): смещения локаторов считаются
/// по нормализованному тексту, поэтому правила фиксированы и меняются только
/// вместе с `ReadingLocator.normalizerVersion`.
public enum TextNormalizer {
    /// Схлопывание пробелов, `\r\n` → `\n`, NFC. Неразрывный пробел сохраняется.
    /// Крайние пробелы схлопываются, но не выбрасываются: между `текст с ` и
    /// `<em>курсивом</em>` пробел смысловой, и терять его нельзя.
    public static func normalize(_ raw: String) -> String {
        var result = ""
        result.reserveCapacity(raw.utf8.count)
        var pendingSpace = false
        for scalar in raw.precomposedStringWithCanonicalMapping.unicodeScalars {
            switch scalar {
            case " ", "\t", "\n", "\r", "\u{000B}", "\u{000C}":
                pendingSpace = true
            default:
                if pendingSpace {
                    result.unicodeScalars.append(" ")
                    pendingSpace = false
                }
                result.unicodeScalars.append(scalar)
            }
        }
        if pendingSpace { result.unicodeScalars.append(" ") }
        return result
    }

    /// Пусто ли содержимое: одни пробелы считаются пустотой.
    public static func isBlank(_ raw: String) -> Bool {
        normalize(raw).trimmed.isEmpty
    }
}

extension StringProtocol {
    public var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}
