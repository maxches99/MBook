import CoreGraphics
import Foundation
import ImageIO
import MBookLibrary
import Vision

/// Снимок шкафа и штрихкод ISBN (ADR-119): Vision на устройстве, снимок никуда не уходит.
///
/// Корешки стоят боком, а Vision читает строки только в положении снимка. Поэтому
/// снимок распознаётся трижды — как есть, повёрнутым по часовой (так горизонтальны
/// надписи снизу вверх) и против (сверху вниз), — и рамки строк поворачиваются обратно
/// в координаты исходного снимка. Дальше — геометрия `ShelfSpines`.
public enum ShelfPhotoReader {
    /// Длинная сторона снимка: на корешках буквы мелкие, 12 Мп камеры оставляем почти целиком.
    public static let maxSide = 4032

    /// Снимок из файла или «Фото» — с поворотом из EXIF.
    public static func image(from data: Data, maxSide: Int = maxSide) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxSide,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    /// Языки распознавания: русский, английский, украинский — что из них есть на устройстве.
    public static func languages() -> [String] {
        OCRLanguages.languages(forBookLanguage: nil, supported: VisionPageRecognizer.supportedLanguages())
    }

    /// Строки во всех трёх положениях — в долях исходного снимка, начало слева сверху.
    public static func lines(in image: CGImage, languages: [String]) throws -> [ShelfTextLine] {
        var result: [ShelfTextLine] = []
        for orientation in [ShelfTextLine.Orientation.horizontal, .up, .down] {
            try autoreleasepool {
                guard let turned = rotated(image, for: orientation) else { return }
                for line in try recognize(turned, languages: languages) {
                    result.append(ShelfTextLine(text: line.text, box: mapBack(line.box, from: orientation),
                                                orientation: orientation, confidence: line.confidence))
                }
            }
        }
        return result
    }

    /// Корешки снимка в порядке на полке.
    public static func spines(in image: CGImage, languages: [String]) throws -> [ShelfSpine] {
        let lines = try lines(in: image, languages: languages)
        return ShelfSpines.group(lines, imageSize: CGSize(width: image.width, height: image.height))
    }

    // MARK: Поворот

    /// Снимок в положении, где строки этого направления горизонтальны: снизу вверх —
    /// поворот по часовой, сверху вниз — против.
    static func rotated(_ image: CGImage, for orientation: ShelfTextLine.Orientation) -> CGImage? {
        guard orientation != .horizontal else { return image }
        let width = image.width, height = image.height
        guard let context = CGContext(
            data: nil, width: height, height: width, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        let w = CGFloat(width), h = CGFloat(height)
        // В координатах CoreGraphics (y вверх): по часовой — (x, y) → (y, W − x), против — (H − y, x).
        let transform = orientation == .up
            ? CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: w)
            : CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: h, ty: 0)
        context.concatenate(transform)
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return context.makeImage()
    }

    /// Рамка Vision (доли повёрнутого снимка, начало слева снизу) → доли исходного снимка,
    /// начало слева сверху.
    static func mapBack(_ box: CGRect, from orientation: ShelfTextLine.Orientation) -> CGRect {
        // Сначала — начало слева сверху в повёрнутом снимке.
        let u0 = box.minX, u1 = box.maxX
        let v0 = 1 - box.maxY, v1 = 1 - box.minY
        switch orientation {
        case .horizontal:
            return CGRect(x: u0, y: v0, width: u1 - u0, height: v1 - v0)
        case .up:
            // По часовой: u′ = 1 − v, v′ = u → u = v′, v = 1 − u′.
            return CGRect(x: v0, y: 1 - u1, width: v1 - v0, height: u1 - u0)
        case .down:
            // Против часовой: u′ = v, v′ = 1 − u → u = 1 − v′, v = u′.
            return CGRect(x: 1 - v1, y: u0, width: v1 - v0, height: u1 - u0)
        }
    }

    struct Line {
        var text: String
        var box: CGRect
        var confidence: Double
    }

    static func recognize(_ image: CGImage, languages: [String]) throws -> [Line] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        if VNRecognizeTextRequest.supportedRevisions.contains(VNRecognizeTextRequestRevision3) {
            request.revision = VNRecognizeTextRequestRevision3
        }
        // Мелкие надписи на корешках: по умолчанию Vision пропускает строки ниже 1/32 высоты.
        request.minimumTextHeight = 0.008
        if !languages.isEmpty { request.recognitionLanguages = languages }
        try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        return (request.results ?? []).compactMap { observation in
            guard let candidate = observation.topCandidates(1).first else { return nil }
            return Line(text: candidate.string, box: observation.boundingBox, confidence: Double(candidate.confidence))
        }
    }

    // MARK: Штрихкод

    /// ISBN на снимке: штрихкод EAN-13 (978/979) и, если его нет или он не прочитался, —
    /// строка «ISBN …» в тексте (оборот титула, задняя обложка). Без повторов.
    public static func isbns(in image: CGImage, languages: [String] = []) throws -> [String] {
        let request = VNDetectBarcodesRequest()
        request.symbologies = [.ean13]
        try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        var result: [String] = []
        for observation in request.results ?? [] {
            if let isbn = observation.payloadStringValue.flatMap(ISBN.fromBarcode), !result.contains(isbn) { result.append(isbn) }
        }
        guard result.isEmpty else { return result }
        let text = try recognize(image, languages: languages).map(\.text).joined(separator: "\n")
        return ISBN.find(in: text)
    }
}
