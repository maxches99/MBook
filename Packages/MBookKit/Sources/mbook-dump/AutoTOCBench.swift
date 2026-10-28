import Foundation
import MBookDomain
import MBookFormats
import MBookLibrary
import MBookOCR

/// Оглавление PDF или DjVu по тексту страниц (ADR-113):
///
///     mbook-dump --autotoc книга.pdf [хеш]
///
/// Текст — свой слой файла и распознанное приложением из кэша `Caches/MBook/OCR` (по хешу
/// файла; на Mac — кэш песочницы не виден, поэтому у скана будут только страницы со своим
/// слоем). Печатает найденное содержание, пункты, отображение печатных номеров и время.
enum AutoTOCBench {
    static func run(path: String, hash given: String?) throws {
        let url = URL(fileURLWithPath: path)
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        let format: BookFormat = url.pathExtension.lowercased() == "djvu" ? .djvu : .pdf
        let hash = given ?? LibraryStore.contentHash(of: data)
        let clock = ContinuousClock()
        var collected: AutoTOCPages.Collected?
        let readTime = clock.measure { collected = AutoTOCPages.collect(format: format, data: data, hash: hash) }
        guard let collected else {
            print("Файл не открылся")
            exit(1)
        }
        var toc: AutoTOC?
        let buildTime = clock.measure { toc = AutoTOCPages.build(collected, recognized: OCRPageStore.shared.doneCount(hash: hash)) }
        guard let toc else { return }
        // Части сборки по отдельности — где время.
        let folios = clock.measure { for page in collected.pages { _ = FolioDetector.label(on: page, pageCount: collected.pageCount) } }
        let contents = clock.measure { _ = ContentsPageParser.find(pages: collected.pages, pageCount: collected.pageCount) }
        let headings = clock.measure { _ = HeadingDetector.candidates(pages: collected.pages) }
        let rows = clock.measure { for page in collected.pages { _ = TOCText.rows(page.lines, width: page.size.width) } }
        print(String(format: "  из них сведение строк %.0f мс", ms(rows)))
        print(String(format: "  колонтитулы %.0f мс, содержание %.0f мс, заголовки %.0f мс", ms(folios), ms(contents), ms(headings)))
        print("Страниц: \(collected.pageCount), с текстом: \(collected.pages.count) (свой слой: \(collected.native.count)), без текста: \(collected.missing.count)")
        print("Метки страниц PDF: \(collected.labels.count)")
        print(String(format: "Чтение строк: %.0f мс (%.1f мс на страницу), сборка: %.0f мс",
                     ms(readTime), ms(readTime) / Double(max(collected.pageCount, 1)), ms(buildTime)))
        print("Источник: \(toc.source.rawValue), содержание на страницах: \(toc.contentsPages.map { String($0 + 1) }.joined(separator: ", "))")
        print("Печатные номера (смещение «файл − номер»):")
        for segment in toc.map.segments {
            print("  \(segment.roman ? "римские" : "арабские") файл \(segment.firstPage + 1)–\(segment.lastPage + 1): смещение \(segment.offset), наблюдений \(segment.support)")
        }
        print("Пунктов: \(toc.entries.count), сверено с заголовком: \(toc.entries.filter(\.verified).count)")
        for entry in toc.entries {
            let printed = entry.printed.map { "стр. \($0)" } ?? "—"
            print("\(String(repeating: "  ", count: entry.level))\(entry.verified ? "✓" : "·") \(entry.title)  [\(printed) → файл \(entry.page + 1)]")
        }
    }

    static func ms(_ duration: Duration) -> Double {
        Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
    }
}
