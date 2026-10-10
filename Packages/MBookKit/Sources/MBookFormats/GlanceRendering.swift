import CoreGraphics
import CoreText
import Foundation
import ImageIO
import MBookDomain

/// Картинки для миниатюр Quick Look (ADR-070): обложка, уменьшенная при раскодировании,
/// и обложка из названия — для книг без своей, как на полке приложения.
public enum GlanceCover {
    /// Обложка не больше `maxPixelSize` по длинной стороне. ImageIO уменьшает JPEG прямо
    /// при раскодировании — обложка 3000×4500 не разворачивается в 54 МБ пикселей.
    /// Меньше запрошенного картинка не растягивается.
    public static func image(_ data: Data, maxPixelSize: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary)
        else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, maxPixelSize),
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    /// JPEG — для предпросмотра, который отдаёт обложку вложением к HTML.
    public static func jpeg(_ image: CGImage, quality: CGFloat = 0.85) -> Data? {
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? output as Data : nil
    }

    /// Обложка из названия: градиент индиго → бирюза и белый текст, как `BookCoverView`
    /// на полке. Пропорции книги 2:3, высота — `maxPixelSize`.
    public static func titleCover(title: String, author: String?, maxPixelSize: Int) -> CGImage? {
        let height = max(maxPixelSize, 24)
        let width = height * 2 / 3
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let colors = [CGColor(red: 0.33, green: 0.32, blue: 0.80, alpha: 1), CGColor(red: 0.25, green: 0.63, blue: 0.72, alpha: 1)]
        if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors as CFArray, locations: [0, 1]) {
            // Ось y у CGContext — вверх: верхний левый угол — (0, height).
            context.drawLinearGradient(gradient, start: CGPoint(x: 0, y: CGFloat(height)), end: CGPoint(x: CGFloat(width), y: 0),
                                       options: [])
        }

        let text = NSMutableAttributedString()
        let style = paragraphStyle()
        let white = CGColor(red: 1, green: 1, blue: 1, alpha: 1)
        let titleFont = CTFontCreateUIFontForLanguage(.emphasizedSystem, CGFloat(width) * 0.095, nil)
            ?? CTFontCreateWithName("Helvetica-Bold" as CFString, CGFloat(width) * 0.095, nil)
        text.append(NSAttributedString(string: String(title.prefix(160)), attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): titleFont,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): white,
            NSAttributedString.Key(kCTParagraphStyleAttributeName as String): style,
        ]))
        if let author, !author.isEmpty {
            let authorFont = CTFontCreateUIFontForLanguage(.system, CGFloat(width) * 0.065, nil)
                ?? CTFontCreateWithName("Helvetica" as CFString, CGFloat(width) * 0.065, nil)
            text.append(NSAttributedString(string: "\n\n" + String(author.prefix(120)), attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): authorFont,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(red: 1, green: 1, blue: 1, alpha: 0.85),
                NSAttributedString.Key(kCTParagraphStyleAttributeName as String): style,
            ]))
        }
        let framesetter = CTFramesetterCreateWithAttributedString(text)
        let inset = CGFloat(width) * 0.1
        let box = CGRect(x: inset, y: inset, width: CGFloat(width) - 2 * inset, height: CGFloat(height) - 2 * inset)
        let fitted = CTFramesetterSuggestFrameSizeWithConstraints(framesetter, CFRange(), nil, box.size, nil)
        // По вертикали — по центру; не влезло — сверху, хвост обрежется.
        let used = min(fitted.height.rounded(.up), box.height)
        let frameRect = CGRect(x: box.minX, y: box.minY + (box.height - used) / 2, width: box.width, height: used)
        let frame = CTFramesetterCreateFrame(framesetter, CFRange(), CGPath(rect: frameRect, transform: nil), nil)
        CTFrameDraw(frame, context)
        return context.makeImage()
    }

    private static func paragraphStyle() -> CTParagraphStyle {
        var alignment = CTTextAlignment.center
        var breaking = CTLineBreakMode.byWordWrapping
        return withUnsafeBytes(of: &alignment) { alignmentBytes in
            withUnsafeBytes(of: &breaking) { breakingBytes in
                let settings = [
                    CTParagraphStyleSetting(spec: .alignment, valueSize: MemoryLayout<CTTextAlignment>.size,
                                            value: alignmentBytes.baseAddress!),
                    CTParagraphStyleSetting(spec: .lineBreakMode, valueSize: MemoryLayout<CTLineBreakMode>.size,
                                            value: breakingBytes.baseAddress!),
                ]
                return CTParagraphStyleCreate(settings, settings.count)
            }
        }
    }
}

/// Страница предпросмотра Quick Look (ADR-070): обложка, название, авторы, серия, сведения
/// и аннотация — HTML без скриптов и внешних ресурсов, обложка — вложением `cid:`.
public enum GlancePage {
    /// - Parameter coverName: имя вложения с обложкой; nil — без картинки.
    public static func html(_ glance: BookGlance, coverName: String?, locale: Locale = .current) -> String {
        let metadata = glance.metadata
        var facts: [(String, String)] = [(String(localized: "Формат"), glance.format.title)]
        if let language = metadata.language, !language.isEmpty {
            let name = locale.localizedString(forLanguageCode: language) ?? language
            facts.append((String(localized: "Язык"), name.prefix(1).uppercased() + name.dropFirst()))
        }
        if let chapters = glance.chapterCount { facts.append((String(localized: "Глав"), String(chapters))) }
        if let pages = glance.pageCount { facts.append((String(localized: "Страниц"), String(pages))) }
        if let isbn = metadata.isbn { facts.append(("ISBN", isbn)) }

        var body = ""
        if let coverName {
            body += "<img class=\"cover\" src=\"cid:\(escape(coverName))\" alt=\"\">\n"
        }
        body += "<div class=\"info\">\n<h1>\(escape(metadata.title))</h1>\n"
        if !metadata.authors.isEmpty {
            body += "<p class=\"authors\">\(escape(metadata.authors.joined(separator: ", ")))</p>\n"
        }
        if let series = seriesLine(metadata) {
            body += "<p class=\"series\">\(escape(series))</p>\n"
        }
        body += "<dl>\n" + facts.map { "<dt>\(escape($0.0))</dt><dd>\(escape($0.1))</dd>" }.joined(separator: "\n") + "\n</dl>\n"
        if metadata.isDRMProtected {
            body += "<p class=\"drm\">\(escape(String(localized: "Книга защищена DRM — MBook её не откроет.")))</p>\n"
        }
        if let annotation = metadata.annotation?.trimmingCharacters(in: .whitespacesAndNewlines), !annotation.isEmpty {
            let paragraphs = annotation.components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            body += "<div class=\"annotation\">\n" + paragraphs.map { "<p>\(escape($0))</p>" }.joined(separator: "\n") + "\n</div>\n"
        }
        body += "</div>"
        return """
        <!DOCTYPE html>
        <html lang="\(escape(metadata.language ?? ""))"><head><meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <style>\(style)</style></head>
        <body><main>
        \(body)
        </main></body></html>
        """
    }

    /// «Дюна, книга 2» — номер без «.0»; без номера — только серия.
    static func seriesLine(_ metadata: BookMetadata) -> String? {
        guard let series = metadata.series?.trimmingCharacters(in: .whitespaces), !series.isEmpty else { return nil }
        guard let index = metadata.seriesIndex else { return series }
        let number = index.rounded() == index ? String(Int(index)) : String(index)
        return String(localized: "\(series), книга \(number)")
    }

    static func escape(_ text: String) -> String {
        var result = ""
        result.reserveCapacity(text.count)
        for character in text {
            switch character {
            case "&": result += "&amp;"
            case "<": result += "&lt;"
            case ">": result += "&gt;"
            case "\"": result += "&quot;"
            case "'": result += "&#39;"
            default: result.append(character)
            }
        }
        return result
    }

    private static let style = """
    :root { color-scheme: light dark; }
    body { margin: 0; font: -apple-system-body; font-family: -apple-system, system-ui, sans-serif;
           background: Canvas; color: CanvasText; }
    main { display: flex; gap: 24px; padding: 24px; align-items: flex-start; }
    .cover { width: 34%; max-width: 260px; height: auto; border-radius: 6px;
             box-shadow: 0 2px 12px rgba(0,0,0,.25); flex-shrink: 0; }
    .info { flex: 1; min-width: 0; }
    h1 { font-size: 1.5em; margin: 0 0 .3em; line-height: 1.2; }
    .authors { font-size: 1.1em; margin: 0 0 .3em; }
    .series { margin: 0 0 .8em; opacity: .75; font-style: italic; }
    dl { display: grid; grid-template-columns: max-content 1fr; gap: .25em 1em; margin: .8em 0; font-size: .9em; }
    dt { opacity: .6; }
    dd { margin: 0; }
    .drm { color: #c0392b; font-size: .9em; }
    .annotation { margin-top: 1em; line-height: 1.45; }
    .annotation p { margin: 0 0 .6em; }
    @media (max-width: 480px) {
      main { flex-direction: column; align-items: center; }
      .cover { width: 55%; }
      .info { width: 100%; }
    }
    """
}
