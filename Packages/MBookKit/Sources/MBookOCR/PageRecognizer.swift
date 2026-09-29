import CoreGraphics
import Foundation
import Vision

/// Распознаватель одной страницы. Синхронный: вызывается внутри `autoreleasepool`
/// вместе с рисованием страницы, чтобы картинка и всё, что на неё нагенерировал
/// Vision, освободились до следующей страницы.
public protocol PageRecognizer: Sendable {
    func recognize(_ image: CGImage, languages: [String]) throws -> [RecognizedLine]
}

/// Vision, на устройстве: страница никуда не уходит.
public struct VisionPageRecognizer: PageRecognizer {
    public init() {}

    public func recognize(_ image: CGImage, languages: [String]) throws -> [RecognizedLine] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        if VNRecognizeTextRequest.supportedRevisions.contains(VNRecognizeTextRequestRevision3) {
            // Третья ревизия знает русский и украинский.
            request.revision = VNRecognizeTextRequestRevision3
        }
        if !languages.isEmpty { request.recognitionLanguages = languages }
        try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        return (request.results ?? []).compactMap { observation in
            guard let candidate = observation.topCandidates(1).first else { return nil }
            return RecognizedLine(text: candidate.string, box: observation.boundingBox)
        }
    }

    /// Языки, которые Vision распознаёт на этом устройстве («ru-RU», «en-US», …).
    public static func supportedLanguages() -> [String] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        if VNRecognizeTextRequest.supportedRevisions.contains(VNRecognizeTextRequestRevision3) {
            request.revision = VNRecognizeTextRequestRevision3
        }
        return (try? request.supportedRecognitionLanguages()) ?? []
    }
}
