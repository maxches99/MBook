import CoreGraphics
import Foundation
import MBookDjVu
import MBookDomain
import MBookFormats
import PDFKit

/// Строки страниц книги для оглавления (ADR-113): у PDF — свой текстовый слой (кегль и
/// жирность из шрифтов), у DjVu — скрытый текст (слова, сведённые в строки), а у страниц
/// без слоя — уже распознанный текст из кэша (ADR-062). Нераспознанные страницы просто
/// пропускаются: распознавание здесь не запускается.
public enum AutoTOCPages {
    public struct Collected: Sendable {
        public var pages: [ReflowPage]
        /// Метки страниц самого PDF (`/PageLabels`).
        public var labels: [Int: PrintedLabel]
        public var pageCount: Int
        /// Страницы со своим текстовым слоем.
        public var native: Set<Int>
        /// Страницы без текста вовсе (ни слоя, ни распознанного).
        public var missing: [Int]
    }

    public static func collect(format: BookFormat, data: Data, hash: String, store: OCRPageStore = .shared) -> Collected? {
        switch format {
        case .pdf: pdf(data: data, hash: hash, store: store)
        case .djvu: djvu(data: data, hash: hash, store: store)
        default: nil
        }
    }

    static func pdf(data: Data, hash: String, store: OCRPageStore) -> Collected? {
        guard let document = PDFDocument(data: data) else { return nil }
        let labelled = PDFTextExtractor.hasPageLabels(document)
        var result = Collected(pages: [], labels: [:], pageCount: document.pageCount, native: [], missing: [])
        for index in 0..<document.pageCount {
            if Task.isCancelled { return nil }
            autoreleasepool {
                guard let page = document.page(at: index) else { return }
                if labelled, let label = page.label.flatMap(PrintedLabel.parse) { result.labels[index] = label }
                if let native = PDFTextExtractor.page(page, index: index, images: false), !native.lines.isEmpty {
                    result.pages.append(native)
                    result.native.insert(index)
                } else if let recognized = store.page(hash: hash, index: index),
                          let scanned = OCRReflow.page(recognized, index: index, size: page.bounds(for: .cropBox).size) {
                    result.pages.append(scanned)
                } else {
                    result.missing.append(index)
                }
            }
        }
        return result
    }

    static func djvu(data: Data, hash: String, store: OCRPageStore) -> Collected? {
        guard let document = try? DjVuDocument(data: data) else { return nil }
        var result = Collected(pages: [], labels: [:], pageCount: document.pageCount, native: [], missing: [])
        for index in 0..<document.pageCount {
            if Task.isCancelled { return nil }
            let info = document.info(ofPage: index)
            let display = info.displaySize
            let dpi = CGFloat(max(info.dpi, 1))
            let size = CGSize(width: display.width * 72 / dpi, height: display.height * 72 / dpi)
            if document.hasText(page: index), let text = document.text(ofPage: index), NativeText.isUsable(text.text) {
                let bytes = Array(text.text.utf8)
                let words: [(text: String, rect: CGRect)] = text.words.compactMap { zone in
                    guard zone.range.lowerBound >= 0, zone.range.upperBound <= bytes.count else { return nil }
                    return (String(decoding: bytes[zone.range], as: UTF8.self), rotate(zone.rect, by: info.rotation))
                }
                let lines = TOCText.lines(words: words, pageSize: size)
                if !lines.isEmpty {
                    result.pages.append(ReflowPage(index: index, size: size, lines: lines))
                    result.native.insert(index)
                    continue
                }
            }
            if let recognized = store.page(hash: hash, index: index), let scanned = OCRReflow.page(recognized, index: index, size: size) {
                result.pages.append(scanned)
            } else {
                result.missing.append(index)
            }
        }
        return result
    }

    /// Рамка слова DjVu (до поворота страницы) → в координатах показанной страницы.
    static func rotate(_ rect: CGRect, by degrees: Int) -> CGRect {
        switch degrees {
        case 90: CGRect(x: 1 - rect.maxY, y: rect.minX, width: rect.height, height: rect.width)
        case 180: CGRect(x: 1 - rect.maxX, y: 1 - rect.maxY, width: rect.width, height: rect.height)
        case 270: CGRect(x: rect.minY, y: 1 - rect.maxX, width: rect.height, height: rect.width)
        default: rect
        }
    }

    /// Собрать оглавление по тому, что есть.
    public static func build(_ collected: Collected, recognized: Int, now: Date = Date()) -> AutoTOC {
        var toc = AutoTOCBuilder.build(pages: collected.pages, pageCount: collected.pageCount, pageLabels: collected.labels, now: now)
        toc.recognizedPages = recognized
        return toc
    }

    /// Какие страницы распознать по кнопке «Собрать оглавление»: начало и конец книги — там
    /// стоит «Содержание» (в русских книгах часто в конце).
    public static func probePages(pageCount: Int, missing: [Int], front: Int = 24, back: Int = 12) -> [Int] {
        let wanted = Set(0..<min(front, pageCount)).union(max(0, pageCount - back)..<pageCount)
        return missing.filter { wanted.contains($0) }
    }
}
