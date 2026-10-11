import Foundation

/// Ключ поиска в словаре: без регистра, «ё» = «е», без знака ударения, мягких
/// переносов и лишних пробелов. «Ёлка», «ёлка» и «елка» — один ключ; «й» остаётся
/// «й» (снимать все диакритики нельзя: «й» стало бы «и»).
public enum DictionaryKey {
    public static func fold(_ text: String) -> String {
        var result = String.UnicodeScalarView()
        var pendingSpace = false
        for scalar in text.lowercased().unicodeScalars {
            switch scalar.value {
            case 0x0301, 0x0300, 0x00AD, 0x200B, 0x200C, 0x200D, 0xFEFF:
                continue  // ударение, мягкий перенос, невидимые
            case 0x0308 where result.last == "е":
                continue  // «ё» в разложенном виде: «е» + диерезис
            default:
                break
            }
            if scalar.properties.isWhitespace {
                pendingSpace = !result.isEmpty
                continue
            }
            if pendingSpace {
                result.append(" ")
                pendingSpace = false
            }
            result.append(scalar.value == 0x0451 ? "е" : scalar)
        }
        return String(result)
    }

    /// Ключ — байты UTF-8: индекс сравнивает их как есть, без разбора строк.
    public static func bytes(_ text: String) -> [UInt8] { Array(fold(text).utf8) }
}
