import Foundation
import MBookCheck
import MBookDomain
import MBookLibrary
import MBookTypeset
import Testing

/// Корпус проблемных книг (ARCHITECTURE §11): синтетические копии бед, найденных
/// в реальных файлах, — `scripts/make-corpus-fixtures.py`. Каждая книга проходит
/// ту же проверку, что `scripts/corpus.sh` на настоящей библиотеке.
@Suite("Корпус проблемных книг")
struct CorpusTests {
    struct Expectation: Decodable {
        let status: String
        let warnings: [String]
        let chapters: Int?
        let toc: Int?
        let contains: String?
        let minPages: Int?
        let minParagraphs: Int?
        let fixed: Bool?
    }

    static let directory = Bundle.module.resourceURL!.appendingPathComponent("Fixtures/Corpus")

    static let expectations: [String: Expectation] = {
        let data = try! Data(contentsOf: directory.appendingPathComponent("expected.json"))
        return try! JSONDecoder().decode([String: Expectation].self, from: data)
    }()

    static var books: [String] { expectations.keys.sorted() }

    @Test("Книга из корпуса проходит проверку как ожидается", arguments: books)
    func book(_ name: String) async throws {
        let expected = try #require(Self.expectations[name])
        let url = Self.directory.appendingPathComponent(name)
        let report = await BookCheck.run(url)
        let summary = "\(report.status) \(report.error ?? "") \(report.failures) \(report.warnings)"

        if expected.status == "any" {
            #expect(report.status != "fail", "инварианты вёрстки нарушены: \(summary)")
        } else {
            #expect(report.status == expected.status, "\(summary)")
        }
        for warning in expected.warnings {
            #expect(report.warnings.contains { $0.hasPrefix(warning) }, "нет предупреждения «\(warning)»: \(summary)")
        }
        if let chapters = expected.chapters { #expect(report.chapters == chapters, "\(summary)") }
        if let toc = expected.toc { #expect(report.tocEntries == toc, "\(summary)") }
        if let minPages = expected.minPages { #expect(report.pages >= minPages) }
        #expect(report.fixedLayout == (expected.fixed ?? false), "фиксированная вёрстка: \(report.fixedLayout)")

        guard expected.contains != nil || expected.minParagraphs != nil else { return }
        let data = try Data(contentsOf: url)
        let document = try await BookOpener.open(data: data, format: BookFormatDetector.detect(url: url, data: data)).0
        var text = ""
        var paragraphs = 0
        for item in document.spine {
            let node = try await document.content(of: item)
            let chapter = AttributedBuilder(settings: ReaderSettings()).build(.init(
                node: node, spineIndex: item.index, columnWidth: 358, columnHeight: 760
            ))
            text += chapter.plainText(in: NSRange(location: 0, length: chapter.length))
            paragraphs += chapter.breaks.count
        }
        if let snippet = expected.contains {
            #expect(TextNormalizer.normalize(text).contains(snippet), "нет «\(snippet)» в тексте")
        }
        if let minParagraphs = expected.minParagraphs { #expect(paragraphs >= minParagraphs) }
    }
}
