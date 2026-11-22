import Foundation
import MBookDomain
import MBookFormats
import MBookLibrary

/// HTML-версия статьи arXiv (ADR-123):
///
///     mbook-dump --arxiv-html страница.html [номер] [--epub файл.epub]
///
/// Без сети: страница сохранена заранее (`curl https://arxiv.org/html/2401.04088v1`). Печатает,
/// что вынулось — название, авторы, главы, формулы, картинки, ошибки LaTeXML — и годится ли
/// страница вместо PDF. `--epub` — записать книгу (без картинок) и проверить её разбором
/// EPUB, как при импорте.
enum ArXivHTMLDump {
    static func run(_ arguments: [String]) async throws {
        guard arguments.count >= 2 else {
            print("usage: mbook-dump --arxiv-html страница.html [номер arXiv] [--epub файл.epub]")
            exit(2)
        }
        let file = URL(fileURLWithPath: arguments[1])
        let html = Readability.decode(try Data(contentsOf: file))
        let id = arguments.dropFirst(2).first { !$0.hasPrefix("--") && ArXivID.parse($0) != nil }.flatMap(ArXivID.parse)
            ?? ArXivID(id: "0000.00000")
        let clock = ContinuousClock()
        var parsed: ArXivHTML.Paper?
        let time = clock.measure { parsed = ArXivHTML.parse(html: html, url: ArXivHTML.url(id)) }
        guard let paper = parsed else {
            print("Не страница LaTeXML — импорт возьмёт PDF.")
            exit(1)
        }
        print("Название: \(paper.title)")
        print("Авторы: \(paper.authors.joined(separator: "; "))")
        print("Аннотация: \(paper.abstract.map { String($0.prefix(160)) + ($0.count > 160 ? "…" : "") } ?? "—")")
        print("Главы (\(paper.chapters.count)):")
        for chapter in paper.chapters { print("  · \(chapter.title)") }
        print("Формул: \(paper.formulas), картинок: \(paper.images.count), ошибок LaTeXML: \(paper.errors), текста: \(paper.textLength) зн.")
        print("Список литературы: \(paper.hasBibliography ? "есть" : "нет")")
        print("Годится вместо PDF: \(paper.isUsable ? "да" : "нет")")
        print("Разбор: \(time)")
        if let index = arguments.firstIndex(of: "--epub"), arguments.indices.contains(index + 1) {
            let data = ArXivHTML.epub(paper, metadata: .init(id: id), images: [:])
            let out = URL(fileURLWithPath: arguments[index + 1])
            try data.write(to: out)
            let (document, _) = try await BookOpener.open(data: data, format: .epub)
            print("EPUB: \(data.count / 1024) КБ, глав в книге: \(document.spine.count) → \(out.path)")
        }
    }
}
