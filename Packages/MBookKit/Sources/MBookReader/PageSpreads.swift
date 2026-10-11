import CoreGraphics
import Foundation

/// Экраны книги-макета (комикс, EPUB с фиксированной вёрсткой): какие страницы
/// показываются вместе. Общее для iOS и Mac.
public enum PageSpreads {
    /// Без разворота — по странице на экран. С разворотом: обложка одна, дальше
    /// парами по порядку (2–3, 4–5… как в бумажной книге); широкая страница — это
    /// уже готовый разворот, она всегда одна, и пара перед ней тогда неполная; после
    /// неё пары начинаются заново. `leadingSingles` — сколько страниц в начале идут по
    /// одной: обложка (1), без неё (0) или со сдвигом пар на страницу (ADR-076).
    public static func screens(sizes: [CGSize?], spread: Bool, leadingSingles: Int = 1) -> [[Int]] {
        guard spread else { return sizes.indices.map { [$0] } }
        var screens: [[Int]] = []
        var index = 0
        while index < sizes.count {
            if index < leadingSingles || isWide(sizes[index]) || index + 1 >= sizes.count || isWide(sizes[index + 1]) {
                screens.append([index])
                index += 1
            } else {
                screens.append([index, index + 1])
                index += 2
            }
        }
        return screens
    }

    /// Шире, чем выше (с запасом на поля сканов), — страница-разворот.
    public static func isWide(_ size: CGSize?) -> Bool {
        guard let size, size.height > 0 else { return false }
        return size.width > size.height * 1.1
    }

    /// Номер экрана, на котором страница.
    public static func screen(containing page: Int, in screens: [[Int]]) -> Int {
        screens.firstIndex { $0.contains(page) } ?? max(0, min(page, screens.count - 1))
    }

    /// Разворот — когда окно лежит на боку и достаточно широкое (как у текста, ADR-021).
    public static func wantsSpread(in size: CGSize) -> Bool {
        size.width > size.height && size.width >= 900
    }
}
