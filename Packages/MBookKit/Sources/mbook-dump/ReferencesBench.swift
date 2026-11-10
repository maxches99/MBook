import Foundation
import MBookDomain
import MBookFormats
import MBookLibrary
import MBookOCR
import MBookTypeset

/// Список литературы и ссылки на него (ADR-118):
///
///     mbook-dump --references книга [--all] [--style gost2008|gost2018|apa7|bibtex]
///
/// EPUB, FB2 и прочие — по тексту глав, как читалка (`BookSearchService`); PDF и DjVu — по
/// строкам страниц, как лист «Список литературы» просмотрщика (свой слой и распознанное из
/// кэша). Печатает найденный раздел, записи с DOI, arXiv и адресами, ссылки в тексте —
/// сколько их и на сколько нашлись записи — и ссылку на саму книгу в выбранном формате.
enum ReferencesBench {
    static func run(_ arguments: [String]) async throws {
        guard arguments.count >= 2 else {
            print("usage: mbook-dump --references книга [--all] [--style gost2008|gost2018|apa7|bibtex]")
            exit(2)
        }
        let showAll = arguments.contains("--all")
        let style = arguments.firstIndex(of: "--style").flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil }
            .flatMap(CitationStyle.init(rawValue:)) ?? .gost2008
        let url = URL(fileURLWithPath: arguments[1])
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        let format = try BookFormatDetector.detect(url: url, data: data)
        let clock = ContinuousClock()

        var texts: [String] = []
        var paged = false
        var metadata: BookMetadata?
        let readTime = try await clock.measure {
            if format == .pdf || format == .djvu {
                paged = true
                let hash = LibraryStore.contentHash(of: data)
                guard let collected = AutoTOCPages.collect(format: format, data: data, hash: hash) else {
                    print("Файл не открылся")
                    exit(1)
                }
                var byPage = Array(repeating: "", count: collected.pageCount)
                for page in collected.pages where byPage.indices.contains(page.index) {
                    byPage[page.index] = page.lines.map(\.text).joined(separator: "\n")
                }
                texts = byPage
                if format == .pdf, let document = try? PDFBookDocument(data: data, name: url.lastPathComponent) {
                    metadata = document.metadata
                    if let id = document.scholarlyIdentifier(isReferencesHeading: BibliographyParser.isHeading) { print("Идентификатор в файле: \(id)") }
                }
            } else {
                let document = try await BookOpener.open(data: data, format: format, name: url.lastPathComponent).0
                metadata = document.metadata
                let search = BookSearchService(document: document, settings: ReaderSettings())
                for item in document.spine { texts.append(await search.chapterText(at: item.index)) }
                if let doi = document.metadata.doi { print("DOI в метаданных: \(doi)") }
            }
        }
        var bibliography: Bibliography?
        let findTime = clock.measure { bibliography = BibliographyParser.find(in: texts, continues: paged) }
        print("«\(metadata?.title ?? url.lastPathComponent)»: \(paged ? "страниц" : "глав") \(texts.count)")
        print(String(format: "Чтение текста: %.0f мс, поиск списка: %.0f мс", AutoTOCBench.ms(readTime), AutoTOCBench.ms(findTime)))
        guard let bibliography else {
            print("Списка литературы не нашлось.")
            return
        }
        let unit = paged ? "страница" : "глава"
        print("Раздел «\(bibliography.heading)» — \(unit) \(bibliography.startText + 1), "
              + "\(bibliography.style == .numbered ? "нумерованный" : "автор — год"), записей: \(bibliography.entries.count)")
        let withDOI = bibliography.entries.filter { $0.doi != nil }.count
        let withArXiv = bibliography.entries.filter { $0.arxiv != nil }.count
        let withURL = bibliography.entries.filter { $0.url != nil }.count
        print("С DOI: \(withDOI), с arXiv: \(withArXiv), со ссылкой: \(withURL)")
        for entry in showAll ? bibliography.entries : Array(bibliography.entries.prefix(12)) {
            let ids = [entry.doi.map { "doi:\($0)" }, entry.arxiv.map { "arXiv:\($0)" }, entry.url?.absoluteString].compactMap { $0 }
            print("  \(entry.label.isEmpty ? "·" : entry.label) \(entry.text.prefix(160))\(entry.text.count > 160 ? "…" : "")")
            if !ids.isEmpty { print("      → \(ids.joined(separator: ", "))") }
        }
        if !showAll, bibliography.entries.count > 12 { print("  … ещё \(bibliography.entries.count - 12) (--all — все)") }

        // Ссылки в тексте до раздела списка.
        var total = 0
        var resolved = 0
        var unresolved: [String] = []
        let markTime = clock.measure {
            for (index, text) in texts.enumerated() where index < bibliography.startText || (index == bibliography.startText && !paged) {
                let ns = text as NSString
                for marker in CitationMarkers.markers(in: text) {
                    total += 1
                    if bibliography.entries(for: marker).isEmpty {
                        if unresolved.count < 10 { unresolved.append(ns.substring(with: marker.range)) }
                    } else {
                        resolved += 1
                    }
                }
            }
        }
        print(String(format: "Ссылок в тексте: %d, с записями: %d (разбор %.0f мс)", total, resolved, AutoTOCBench.ms(markTime)))
        if !unresolved.isEmpty { print("Без записи: \(unresolved.joined(separator: "  "))") }

        if let metadata {
            let source = CitationSource(kind: .book, title: metadata.title, authors: metadata.authors.map(PersonName.parse),
                                        doi: metadata.doi, language: metadata.language)
            print("Ссылка на книгу (\(style.title)):")
            print(CitationFormatter.reference(source, style: style))
        }
    }
}
