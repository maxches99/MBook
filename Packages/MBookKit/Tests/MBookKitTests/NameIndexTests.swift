import Foundation
import MBookLibrary
import Testing
@testable import MBookTypeset

@Suite("Имена в книге")
struct NameIndexTests {
    @Test("Имена по частоте, падежи вместе, обычные слова в начале фраз — нет")
    func names() {
        let text = """
        Наташа вошла в комнату. Там сидел Пьер и читал письмо от Андрея. — Здравствуй, Наташа, — сказал Пьер.
        Утром Наташу разбудил Пьер. Потом пришёл Андрей. Москва горела. Утром все уехали из Москвы.
        Он смотрел на Наташу и думал о Москве. Вечером Пьер ушёл. Потом был ужин, потом снова разговоры.
        Он говорил с Андреем о Наташе. ВНИМАНИЕ. ВНИМАНИЕ. ВНИМАНИЕ.
        """
        let entries = NameIndex.names(in: [(spine: 0, text: text)])
        let names = entries.map(\.name)
        #expect(names.prefix(2).contains("Пьер"))
        #expect(names.contains("Наташу") || names.contains("Наташа"), "падежи Наташи — одно имя")
        #expect(entries.first { $0.stem.hasPrefix("Наташ") }?.count == 5)
        #expect(names.contains { $0.hasPrefix("Андре") })
        #expect(names.contains { $0.hasPrefix("Москв") })
        #expect(!names.contains("Потом"), "«Потом» пишется с заглавной только в начале фразы")
        #expect(!names.contains("Утром"))
        #expect(!names.contains("ВНИМАНИЕ"))
        let pierre = entries.first { $0.name == "Пьер" }
        #expect(pierre?.firstOffset == (text as NSString).range(of: "Пьер").location)
    }

    @Test("Прогон на книге из переменной MBOOK_NAMES_BOOK", .enabled(if: ProcessInfo.processInfo.environment["MBOOK_NAMES_BOOK"] != nil))
    func realBook() async throws {
        let url = URL(fileURLWithPath: ProcessInfo.processInfo.environment["MBOOK_NAMES_BOOK"]!)
        let data = try Data(contentsOf: url)
        let (document, _) = try await BookOpener.open(data: data, format: try BookFormatDetector.detect(url: url, data: data))
        let service = BookSearchService(document: document, settings: ReaderSettings())
        let start = Date()
        let names = await service.names()
        print("ИМЕНА (\(Int(Date().timeIntervalSince(start) * 1000)) мс):", names.prefix(40).map { "\($0.name) \($0.count)" }.joined(separator: ", "))
    }
}
