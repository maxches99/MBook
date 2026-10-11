import CoreGraphics
import Foundation
import NaturalLanguage
import Vision

/// Распознаватель текста страницы комикса (ADR-091). Подменяется в тестах.
public protocol ComicTextRecognizer: Sendable {
    /// Строки страницы; `languages` — коды Vision в порядке предпочтения, пусто —
    /// распознаватель определит язык сам.
    func recognize(_ image: CGImage, languages: [String]) async throws -> [ComicTextLine]
}

/// Vision на устройстве. С iOS 18 и macOS 15 — новый `RecognizeTextRequest`: он читает
/// и вертикальный японский столбцами (старый `VNRecognizeTextRequest` на той же странице
/// столбцы пропускал — проверено на синтетической странице), до них — старый запрос.
public struct VisionComicRecognizer: ComicTextRecognizer {
    public init() {}

    public func recognize(_ image: CGImage, languages: [String]) async throws -> [ComicTextLine] {
        if #available(iOS 18.0, macOS 15.0, *) {
            var request = RecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = true
            if languages.isEmpty {
                request.automaticallyDetectsLanguage = true
            } else {
                request.recognitionLanguages = languages.map { Locale.Language(identifier: $0) }
            }
            let observations = try await request.perform(on: image)
            return observations.compactMap { observation in
                guard let candidate = observation.topCandidates(1).first else { return nil }
                return ComicTextLine(text: candidate.string, rect: Self.topLeft(observation.boundingBox.cgRect),
                                     confidence: candidate.confidence)
            }
        }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        if VNRecognizeTextRequest.supportedRevisions.contains(VNRecognizeTextRequestRevision3) {
            request.revision = VNRecognizeTextRequestRevision3
        }
        if languages.isEmpty {
            request.automaticallyDetectsLanguage = true
        } else {
            request.recognitionLanguages = languages
        }
        try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        return (request.results ?? []).compactMap { observation in
            guard let candidate = observation.topCandidates(1).first else { return nil }
            return ComicTextLine(text: candidate.string, rect: Self.topLeft(observation.boundingBox), confidence: candidate.confidence)
        }
    }

    /// Рамка Vision (начало внизу слева) → доли с началом вверху слева.
    static func topLeft(_ rect: CGRect) -> CGRect {
        CGRect(x: rect.minX, y: 1 - rect.maxY, width: rect.width, height: rect.height)
    }
}

/// Страница → распознанные реплики с фоном: раскодировать, распознать, сгруппировать,
/// взять цвет вокруг строк, определить язык, если он неизвестен.
public enum ComicPageReader {
    /// Длинная сторона для распознавания: мелкий текст в облачках ещё читается, а
    /// раскодированная страница — не больше ~27 МБ.
    public static let recognitionSide: CGFloat = 2600

    public static func read(data: Data, source: String?, rightToLeft: Bool,
                            recognizer: any ComicTextRecognizer) async -> ComicPageText? {
        guard let image = ComicImageIO.decode(data, maxSide: recognitionSide) else { return nil }
        return await read(image: image, source: source, rightToLeft: rightToLeft, recognizer: recognizer)
    }

    public static func read(image: CGImage, source: String?, rightToLeft: Bool,
                            recognizer: any ComicTextRecognizer) async -> ComicPageText? {
        let languages = ComicTranslationLanguages.recognition(for: source)
        guard let lines = try? await recognizer.recognize(image, languages: languages) else { return nil }
        let size = CGSize(width: image.width, height: image.height)
        let aspect = size.height > 0 ? size.width / size.height : 0.7
        var blocks = ComicBubbleGrouper.group(lines, aspect: aspect, rightToLeft: rightToLeft)
        if !blocks.isEmpty {
            let pixels = ComicBubblePainter.Pixels(image)
            for index in blocks.indices {
                let (color, uniform) = ComicBubblePainter.paint(blocks[index], aspect: aspect, pixels: pixels)
                blocks[index].background = color
                blocks[index].uniform = uniform
                if uniform {
                    blocks[index].area = ComicBubblePainter.area(of: blocks[index], background: color, aspect: aspect, pixels: pixels)
                }
            }
        }
        let language = source == nil ? detectLanguage(blocks.map(\.text).joined(separator: "\n")) : nil
        return ComicPageText(imageSize: size, blocks: blocks, language: language)
    }

    /// Язык по тексту страницы; меньше пяти знаков — не гадаем.
    public static func detectLanguage(_ text: String) -> String? {
        guard text.count >= 5 else { return nil }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        guard let language = recognizer.dominantLanguage, language != .undetermined else { return nil }
        return language.rawValue
    }
}
