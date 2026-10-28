import CoreGraphics
import Foundation
import PDFKit
#if canImport(UIKit)
import UIKit
private typealias PlatformFont = UIFont
#else
import AppKit
private typealias PlatformFont = NSFont
#endif

/// Текстовый слой PDF → страницы для вёрстки (ADR-109): строки PDFKit
/// (`selectionsByLine`) с рамками и шрифтом каждого куска, картинки — разбором
/// содержимого страницы (`CGPDFScanner`, оператор `Do` у картинок). PDFKit сам режет
/// строки по колонкам; порядок чтения и всё остальное — `ReflowAssembler`.
public enum PDFTextExtractor {
    /// Страница своим текстовым слоем; nil — слоя нет (скан). `images: false` — без разбора
    /// картинок (оглавлению, ADR-113, они не нужны).
    public static func page(_ page: PDFPage, index: Int, images includeImages: Bool = true) -> ReflowPage? {
        let box = page.bounds(for: .cropBox)
        guard hasText(page.string),
              let selection = page.selection(for: box) else { return nil }
        var lines: [ReflowLine] = []
        for lineSelection in selection.selectionsByLine() {
            let bounds = lineSelection.bounds(for: page)
            guard bounds.width > 0, bounds.height > 0 else { continue }
            let runs = Self.runs(of: lineSelection)
            guard runs.contains(where: { !$0.text.trimmingCharacters(in: .whitespaces).isEmpty }) else { continue }
            let rect = CGRect(x: bounds.minX - box.minX, y: box.maxY - bounds.maxY, width: bounds.width, height: bounds.height)
            lines.append(ReflowLine(runs: runs, rect: rect))
        }
        let images = (includeImages ? imageRects(page) : []).map { rect in
            CGRect(x: rect.minX - box.minX, y: box.maxY - rect.maxY, width: rect.width, height: rect.height)
        }
        return ReflowPage(index: index, size: box.size, lines: lines, images: images)
    }

    /// Свой текстовый слой — не меньше трёх значащих знаков (как `NativeText` у OCR, ADR-062).
    public static func hasText(_ text: String?) -> Bool {
        guard let text else { return false }
        return text.unicodeScalars.lazy.filter { !CharacterSet.whitespacesAndNewlines.contains($0) }.prefix(3).count >= 3
    }

    static func runs(of selection: PDFSelection) -> [ReflowRun] {
        guard let attributed = selection.attributedString, attributed.length > 0 else {
            let text = selection.string ?? ""
            return text.isEmpty ? [] : [ReflowRun(text: text, size: Double(selection.bounds(for: selection.pages.first ?? PDFPage()).height))]
        }
        var result: [ReflowRun] = []
        attributed.enumerateAttribute(.font, in: NSRange(location: 0, length: attributed.length)) { value, range, _ in
            var text = (attributed.string as NSString).substring(with: range).replacingOccurrences(of: "\n", with: " ")
            // Своя строка Swift вместо моста к NSString: перебор знаков по мосту в разы медленнее
            // (оглавление, ADR-113, перебирает строки всей книги).
            text.makeContiguousUTF8()
            guard !text.isEmpty else { return }
            let font = value as? PlatformFont
            let name = font?.fontName.lowercased() ?? ""
            let size = Double(font?.pointSize ?? 0)
            let bold = name.contains("bold") || name.contains("black") || name.contains("heavy") || name.contains("semibold")
                || name.contains("demi")
            let italic = name.contains("italic") || name.contains("oblique")
            if let last = result.last, last.size == size, last.bold == bold, last.italic == italic {
                result[result.count - 1].text += text
            } else {
                result.append(ReflowRun(text: text, size: size, bold: bold, italic: italic))
            }
        }
        return result
    }

    /// Есть ли у PDF метки страниц (`/PageLabels` каталога): «xiv», «120» вместо номера листа.
    /// Без них `PDFPage.label` отдаёт просто номер по порядку — это не печатный номер.
    public static func hasPageLabels(_ document: PDFDocument) -> Bool {
        guard let catalog = document.documentRef?.catalog else { return false }
        var labels: CGPDFDictionaryRef?
        return CGPDFDictionaryGetDictionary(catalog, "PageLabels", &labels)
    }

    /// Оглавление PDF верхнего уровня: название и страница.
    public static func outline(_ document: PDFDocument) -> [ReflowAssembler.OutlineEntry] {
        guard let root = document.outlineRoot else { return [] }
        return (0..<root.numberOfChildren).compactMap { index in
            guard let child = root.child(at: index), let page = child.destination?.page else { return nil }
            let title = child.label?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return title.isEmpty ? nil : ReflowAssembler.OutlineEntry(title: title, page: document.index(for: page))
        }
    }

    // MARK: - Картинки

    private final class ScanState {
        var stack: [CGAffineTransform] = []
        var ctm = CGAffineTransform.identity
        var rects: [CGRect] = []
        var xobjects: CGPDFDictionaryRef?
    }

    /// Где на странице картинки: по операторам `cm`, `q`, `Q` и `Do` содержимого.
    /// Картинки внутри форм (`Form XObject`) и встроенные (`BI … EI`) не ищутся.
    static func imageRects(_ page: PDFPage) -> [CGRect] {
        guard let cgPage = page.pageRef, let dictionary = cgPage.dictionary else { return [] }
        let state = ScanState()
        var resources: CGPDFDictionaryRef?
        if CGPDFDictionaryGetDictionary(dictionary, "Resources", &resources), let resources {
            var xobjects: CGPDFDictionaryRef?
            if CGPDFDictionaryGetDictionary(resources, "XObject", &xobjects) { state.xobjects = xobjects }
        }
        guard state.xobjects != nil, let table = CGPDFOperatorTableCreate() else { return [] }
        CGPDFOperatorTableSetCallback(table, "q") { _, info in
            guard let info else { return }
            let state = Unmanaged<ScanState>.fromOpaque(info).takeUnretainedValue()
            state.stack.append(state.ctm)
        }
        CGPDFOperatorTableSetCallback(table, "Q") { _, info in
            guard let info else { return }
            let state = Unmanaged<ScanState>.fromOpaque(info).takeUnretainedValue()
            if let last = state.stack.popLast() { state.ctm = last }
        }
        CGPDFOperatorTableSetCallback(table, "cm") { scanner, info in
            guard let info else { return }
            let state = Unmanaged<ScanState>.fromOpaque(info).takeUnretainedValue()
            var values = [CGPDFReal](repeating: 0, count: 6)
            for index in (0..<6).reversed() {
                var value: CGPDFReal = 0
                guard CGPDFScannerPopNumber(scanner, &value) else { return }
                values[index] = value
            }
            let transform = CGAffineTransform(a: values[0], b: values[1], c: values[2], d: values[3], tx: values[4], ty: values[5])
            state.ctm = transform.concatenating(state.ctm)
        }
        CGPDFOperatorTableSetCallback(table, "Do") { scanner, info in
            guard let info else { return }
            let state = Unmanaged<ScanState>.fromOpaque(info).takeUnretainedValue()
            var name: UnsafePointer<CChar>?
            guard CGPDFScannerPopName(scanner, &name), let name, let xobjects = state.xobjects else { return }
            var stream: CGPDFStreamRef?
            guard CGPDFDictionaryGetStream(xobjects, name, &stream), let stream, let streamDictionary = CGPDFStreamGetDictionary(stream) else { return }
            var subtype: UnsafePointer<CChar>?
            guard CGPDFDictionaryGetName(streamDictionary, "Subtype", &subtype), let subtype, String(cString: subtype) == "Image" else { return }
            state.rects.append(CGRect(x: 0, y: 0, width: 1, height: 1).applying(state.ctm))
        }
        let content = CGPDFContentStreamCreateWithPage(cgPage)
        let scanner = CGPDFScannerCreate(content, table, Unmanaged.passUnretained(state).toOpaque())
        CGPDFScannerScan(scanner)
        CGPDFScannerRelease(scanner)
        CGPDFContentStreamRelease(content)
        CGPDFOperatorTableRelease(table)
        return state.rects.filter { $0.width > 1 && $0.height > 1 }
    }
}
