import CoreGraphics
import Foundation
import ImageIO

/// Текст снимка бумажной страницы для «Бумага ↔ экран» (ADR-097): тот же Vision на
/// устройстве и та же сборка строк, что у сканов (порядок чтения, абзацы, склейка
/// переносов). Снимок никуда не уходит.
public enum PaperPageText {
    /// Длинная сторона снимка, до которой он уменьшается: камера даёт 12–48 Мп, а
    /// для страницы книги хватает и 3000 точек.
    public static let maxSide = 3000

    public static func recognize(
        _ image: CGImage, languages: [String], recognizer: any PageRecognizer = VisionPageRecognizer()
    ) throws -> String {
        let aspect = Double(image.width) / Double(max(image.height, 1))
        let lines = try recognizer.recognize(image, languages: languages)
        return OCRTextAssembler.assemble(lines, aspect: aspect, languages: languages).text
    }

    /// Снимок из файла или «Фото» → картинка не больше `maxSide`, с учётом поворота из EXIF.
    public static func image(from data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxSide,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}
