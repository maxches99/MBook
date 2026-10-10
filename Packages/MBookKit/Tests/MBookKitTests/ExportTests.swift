import Foundation
import Testing
@testable import MBookExport
@testable import MBookLibrary

/// Сервер Notion для теста: запоминает запросы, на всё отвечает страницей.
final class NotionStub: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var requests: [(method: String, path: String, body: [String: Any])] = []

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        var body: [String: Any] = [:]
        if let stream = request.httpBodyStream {
            stream.open()
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 65536)
            while stream.hasBytesAvailable {
                let read = stream.read(&buffer, maxLength: buffer.count)
                if read <= 0 { break }
                data.append(buffer, count: read)
            }
            stream.close()
            body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        } else if let data = request.httpBody {
            body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        }
        Self.requests.append((request.httpMethod ?? "", request.url?.path ?? "", body))
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"id":"page-1"}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@Suite("Экспорт заметок", .serialized)
struct ExportTests {
    static func document(quotes: Int = 2, longText: Bool = false) -> NotesDocument {
        var record = ShelfTests.book("Мастер и Маргарита: роман", "Михаил Булгаков", progress: 0.5, added: 1, series: "Собрание", index: 3)
        record.rating = 5
        record.review = "Перечитать."
        let highlights = (0..<quotes).map { index in
            Highlight(spineIndex: index % 3, startOffset: index * 10, endOffset: index * 10 + 5,
                      text: longText && index == 0 ? String(repeating: "а", count: 4500) : "Цитата \(index)",
                      color: .green, note: index == 0 ? "мысль" : nil)
        }
        return NotesDocument(
            record: record,
            annotations: BookAnnotations(bookmarks: [Bookmark(spineIndex: 1, characterOffset: 0, preview: "Начало")], highlights: highlights),
            chapterTitles: [0: "Глава 1", 1: "Глава 2"]
        )
    }

    @Test("Obsidian: свойства, цитаты-выноски по главам, заметка, якорь, закладки")
    func obsidian() {
        let text = ObsidianExporter.markdown(Self.document(), exportedAt: Date(timeIntervalSince1970: 1_790_000_000))
        #expect(text.hasPrefix("---\ntitle: \"Мастер и Маргарита: роман\"\nauthor: [\"Михаил Булгаков\"]"))
        #expect(text.contains("series_index: 3"))
        #expect(text.contains("rating: 5"))
        #expect(text.contains("## Глава 1\n\n> [!quote]\n> Цитата 0\n>\n> **Заметка:** мысль\n^mbook-"))
        #expect(text.contains("## Глава 2"))
        #expect(text.contains("## Закладки\n\n- **Глава 2** — Начало"))
        #expect(ObsidianExporter.fileName(for: Self.document().record) == "Мастер и Маргарита роман.md")
    }

    @Test("Obsidian: файл пишется в папку, без изменений не перезаписывается")
    func obsidianWrite() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("vault-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let document = Self.document()
        let url = try ObsidianExporter.write(document, to: folder)
        let first = try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date
        Thread.sleep(forTimeInterval: 1.1)
        try ObsidianExporter.write(document, to: folder)
        let second = try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date
        #expect(first == second)
        #expect(document.fingerprint == NotesDocument(record: document.record, annotations: document.annotations,
                                                        chapterTitles: document.chapterTitles).fingerprint)
    }

    @Test("Notion: id страницы из ссылки")
    func pageID() {
        #expect(NotionExporter.pageID(from: "https://www.notion.so/me/Knigi-1a2b3c4d5e6f47a8b9c0d1e2f3a4b5c6")
            == "1a2b3c4d-5e6f-47a8-b9c0-d1e2f3a4b5c6")
        #expect(NotionExporter.pageID(from: "1a2b3c4d-5e6f-47a8-b9c0-d1e2f3a4b5c6") == "1a2b3c4d-5e6f-47a8-b9c0-d1e2f3a4b5c6")
        #expect(NotionExporter.pageID(from: "https://www.notion.so/me") == nil)
    }

    @Test("Notion: длинный текст кусками по 2000, блоки пачками по 100, прошлая страница — в архив")
    func notion() async throws {
        let blocks = NotionExporter.blocks(Self.document(quotes: 1, longText: true))
        let quote = try #require(blocks.first { $0["type"] as? String == "quote" })
        let rich = (quote["quote"] as? [String: Any])?["rich_text"] as? [[String: Any]]
        #expect(rich?.count == 3)
        #expect((quote["quote"] as? [String: Any])?["color"] as? String == "green_background")

        NotionStub.requests = []
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [NotionStub.self]
        let exporter = NotionExporter(token: "secret_test", session: URLSession(configuration: configuration))
        let id = try await exporter.export(Self.document(quotes: 250), parentID: "parent", replacing: "old-page")
        #expect(id == "page-1")
        let calls = NotionStub.requests.map { "\($0.method) \($0.path)" }
        // Ссылка проверяется на базу данных: заглушка отвечает не базой — значит, обычная страница.
        #expect(calls == ["PATCH /v1/pages/old-page", "GET /v1/databases/parent", "POST /v1/pages", "PATCH /v1/blocks/page-1/children", "PATCH /v1/blocks/page-1/children"])
        #expect((NotionStub.requests[2].body["children"] as? [Any])?.count == 100)
    }
}
