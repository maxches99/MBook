import CoreGraphics
import Foundation
import MBookFormats
import MBookLibrary

/// Распознанная страница скана → страница для вёрстки PDF (ADR-109). Кегля у Vision нет —
/// вместо него высота строки в пунктах; переносы слов OCR уже склеил при сборке текста
/// (`OCRTextAssembler`), и такая строка помечается `joinsNext`: между ней и следующей
/// пробел не ставится.
public enum OCRReflow {
    public static func page(_ recognized: OCRPage, index: Int, size: CGSize) -> ReflowPage? {
        guard !recognized.isEmpty, !recognized.lines.isEmpty else { return nil }
        let text = recognized.text as NSString
        var lines: [ReflowLine] = []
        for line in recognized.lines {
            guard line.start >= 0, line.start + line.length <= text.length else { continue }
            let string = text.substring(with: NSRange(location: line.start, length: line.length))
            guard !string.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
            let end = line.start + line.length
            // За строкой сразу буква — OCR склеил перенос «ули-/це».
            let joins = end < text.length && !(CharacterSet.whitespacesAndNewlines.contains(UnicodeScalar(text.character(at: end)) ?? " "))
            let rect = CGRect(x: line.x * size.width, y: line.y * size.height, width: line.width * size.width, height: line.height * size.height)
            // Высота строки у Vision — примерно кегль с выносными; пусть кегль — 0,8 высоты.
            let points = (rect.height * 0.8 * 2).rounded() / 2
            lines.append(ReflowLine(runs: [ReflowRun(text: string, size: points)], rect: rect, joinsNext: joins))
        }
        return lines.isEmpty ? nil : ReflowPage(index: index, size: size, lines: lines)
    }

    /// Подключить кэш распознанного к вёрстке PDF в библиотеке.
    public static func register(store: OCRPageStore = .shared) {
        ScanTextHook.shared.register(
            page: { hash, index, size in
                store.page(hash: hash, index: index).flatMap { page(OCRPage(text: $0.text, lines: $0.lines), index: index, size: size) }
            },
            text: { hash, index in store.text(hash: hash, index: index) },
            count: { hash in store.doneCount(hash: hash) }
        )
    }
}
