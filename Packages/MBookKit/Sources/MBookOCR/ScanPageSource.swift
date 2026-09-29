import CoreGraphics
import Foundation
import MBookDjVu
import MBookDomain
import PDFKit

/// Страницы скана для распознавания. Страница рисуется по требованию и отдаётся
/// картинкой, которую владелец не удерживает: сразу после распознавания она уходит.
public protocol ScanPageSource: Sendable {
    var pageCount: Int { get }
    /// У страницы есть свой текстовый слой — распознавать её не нужно.
    func hasNativeText(page: Int) -> Bool
    /// Страница картинкой: длинная сторона не больше `maxSide` пикселей. nil — не нарисовалась.
    func renderPage(_ index: Int, maxSide: Int) -> CGImage?
}

/// Меньше этого числа значащих знаков — текстового слоя у страницы всё равно что нет
/// (номер страницы, колонтитул, мусор сканера).
let nativeTextThreshold = 3

/// PDF: страницы — из PDFKit. Одним источником пользуется один поток — `PDFDocument`
/// не рассчитан на параллельные обращения.
public final class PDFScanSource: ScanPageSource, @unchecked Sendable {
    private let document: PDFDocument

    public init?(data: Data) {
        guard let document = PDFDocument(data: data), !(document.isEncrypted && document.isLocked) else { return nil }
        self.document = document
    }

    public var pageCount: Int { document.pageCount }

    public func hasNativeText(page: Int) -> Bool {
        guard let string = document.page(at: page)?.string else { return false }
        return string.unicodeScalars.lazy.filter { !CharacterSet.whitespacesAndNewlines.contains($0) }.prefix(nativeTextThreshold).count
            >= nativeTextThreshold
    }

    public func renderPage(_ index: Int, maxSide: Int) -> CGImage? {
        guard let page = document.page(at: index), let cgPage = page.pageRef else { return nil }
        // Рисуем через CGPDFPage: преобразование учитывает поворот страницы в файле.
        let box = cgPage.getBoxRect(.cropBox)
        let turned = cgPage.rotationAngle % 180 != 0
        let natural = turned ? CGSize(width: box.height, height: box.width) : box.size
        guard natural.width > 1, natural.height > 1 else { return nil }
        let scale = Double(maxSide) / Double(max(natural.width, natural.height))
        let width = max(Int((Double(natural.width) * scale).rounded()), 1)
        let height = max(Int((Double(natural.height) * scale).rounded()), 1)
        // Оттенки серого: байт на пиксель вместо четырёх — распознаванию цвет не нужен.
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else { return nil }
        context.setFillColor(gray: 1, alpha: 1)
        let target = CGRect(x: 0, y: 0, width: width, height: height)
        context.fill(target)
        context.concatenate(cgPage.getDrawingTransform(.cropBox, rect: target, rotate: 0, preserveAspectRatio: true))
        context.drawPDFPage(cgPage)
        return context.makeImage()
    }
}

/// DjVu: декодер свой; текстовый слой — скрытый текст файла.
public final class DjVuScanSource: ScanPageSource, @unchecked Sendable {
    private let document: DjVuDocument

    public init(document: DjVuDocument) {
        self.document = document
    }

    public convenience init?(data: Data) {
        guard let document = try? DjVuDocument(data: data) else { return nil }
        self.init(document: document)
    }

    public var pageCount: Int { document.pageCount }

    public func hasNativeText(page: Int) -> Bool {
        guard page >= 0, page < document.pageCount, document.hasText(page: page),
              let text = document.text(ofPage: page)?.text else { return false }
        return text.unicodeScalars.lazy.filter { !CharacterSet.whitespacesAndNewlines.contains($0) }.prefix(nativeTextThreshold).count
            >= nativeTextThreshold
    }

    public func renderPage(_ index: Int, maxSide: Int) -> CGImage? {
        guard index >= 0, index < document.pageCount else { return nil }
        let info = document.info(ofPage: index)
        let size = info.displaySize
        guard size.width > 0, size.height > 0 else { return nil }
        // Шире исходной картинки не рисуем: больше пикселей — не больше букв.
        let long = min(maxSide, Int(max(size.width, size.height)))
        let width = size.width >= size.height ? long : Int(Double(long) * Double(size.width / size.height))
        return try? document.render(page: index, width: max(width, 1))
    }
}

/// Книги, у которых бывают сканы: PDF и DjVu.
public enum ScanSources {
    public static func supports(_ format: BookFormat) -> Bool {
        format == .pdf || format == .djvu
    }

    public static func make(format: BookFormat, data: Data) -> (any ScanPageSource)? {
        switch format {
        case .pdf: PDFScanSource(data: data)
        case .djvu: DjVuScanSource(data: data)
        default: nil
        }
    }
}
