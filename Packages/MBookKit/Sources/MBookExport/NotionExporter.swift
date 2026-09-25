import Foundation
import MBookLibrary

/// Экспорт в Notion через API: страница книги внутри выбранной страницы.
/// Нужен токен внутренней интеграции (notion.so/my-integrations), и к странице-
/// родителю эту интеграцию нужно подключить — иначе API её «не видит».
public struct NotionExporter: Sendable {
    public enum NotionError: LocalizedError {
        case badParent
        case api(Int, String)

        public var errorDescription: String? {
            switch self {
            case .badParent: String(localized: "Не видно id страницы Notion — вставьте ссылку на страницу целиком.")
            case .api(let code, let message): String(localized: "Notion ответил \(code): \(message)")
            }
        }
    }

    public static let version = "2022-06-28"
    static let endpoint = URL(string: "https://api.notion.com/v1/")!
    /// Столько блоков Notion принимает за один запрос.
    static let batch = 100
    /// Столько символов — в одном куске текста.
    static let textLimit = 2000

    private let token: String
    private let session: URLSession

    public init(token: String, session: URLSession = .shared) {
        self.token = token
        self.session = session
    }

    /// id страницы из ссылки: 32 шестнадцатеричных знака в конце адреса
    /// («…/Книги-1a2b…») или сам id с дефисами.
    public static func pageID(from text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let path = URL(string: trimmed)?.path ?? trimmed
        let candidate = path.replacingOccurrences(of: "-", with: "")
        guard let range = candidate.range(of: #"[0-9a-fA-F]{32}$"#, options: .regularExpression) else { return nil }
        let hex = candidate[range].lowercased()
        let parts = [hex.prefix(8), hex.dropFirst(8).prefix(4), hex.dropFirst(12).prefix(4), hex.dropFirst(16).prefix(4), hex.dropFirst(20)]
        return parts.map(String.init).joined(separator: "-")
    }

    /// Создать страницу книги. Прошлую — если была — в архив: заметки
    /// пересобираются целиком, как и в Obsidian. Возвращает id новой страницы.
    public func export(_ document: NotesDocument, parentID: String, replacing previous: String?) async throws -> String {
        if let previous {
            // Страницу могли уже удалить руками — это не ошибка.
            _ = try? await request("pages/\(previous)", method: "PATCH", body: ["archived": true])
        }
        let blocks = Self.blocks(document)
        let first = Array(blocks.prefix(Self.batch))
        let page = try await request("pages", method: "POST", body: Self.pageBody(document, parentID: parentID, children: first))
        guard let id = page["id"] as? String else { throw NotionError.api(0, String(localized: "нет id страницы в ответе")) }
        var rest = blocks.dropFirst(Self.batch)
        while !rest.isEmpty {
            let chunk = Array(rest.prefix(Self.batch))
            rest = rest.dropFirst(Self.batch)
            _ = try await request("blocks/\(id)/children", method: "PATCH", body: ["children": chunk])
        }
        return id
    }

    // MARK: - Тело запросов

    static func pageBody(_ document: NotesDocument, parentID: String, children: [[String: Any]]) -> [String: Any] {
        [
            "parent": ["page_id": parentID],
            "icon": ["type": "emoji", "emoji": "📖"],
            "properties": ["title": ["title": text(document.record.title)]],
            "children": children,
        ]
    }

    static func blocks(_ document: NotesDocument) -> [[String: Any]] {
        let record = document.record
        var blocks: [[String: Any]] = []
        var header = record.authorLine
        if let rating = record.rating { header += " · " + String(repeating: "★", count: rating) + String(repeating: "☆", count: 5 - rating) }
        blocks.append(block("paragraph", text(header, italic: true)))
        if let review = record.review { blocks.append(block("paragraph", text(review))) }
        for chapter in document.chapters {
            blocks.append(block("heading_2", text(chapter.title)))
            for highlight in chapter.highlights {
                blocks.append(block("quote", text(highlight.text.replacingOccurrences(of: "\u{2028}", with: "\n")),
                                    color: color(highlight.color)))
                if let note = highlight.note?.trimmingCharacters(in: .whitespacesAndNewlines), !note.isEmpty {
                    blocks.append(block("paragraph", text(String(localized: "Заметка: ") + note, italic: true)))
                }
            }
        }
        let bookmarks = document.annotations.sortedBookmarks
        if !bookmarks.isEmpty {
            blocks.append(block("heading_2", text(String(localized: "Закладки"))))
            for bookmark in bookmarks {
                var line = "\(document.chapterTitle(bookmark.spineIndex)) — \(bookmark.preview)"
                if let note = bookmark.note, !note.isEmpty { line += " (\(note))" }
                blocks.append(block("bulleted_list_item", text(line)))
            }
        }
        return blocks
    }

    static func block(_ type: String, _ richText: [[String: Any]], color: String? = nil) -> [String: Any] {
        var content: [String: Any] = ["rich_text": richText]
        if let color { content["color"] = color }
        return ["object": "block", "type": type, type: content]
    }

    /// Текст куском не длиннее 2000 символов — ограничение Notion.
    static func text(_ string: String, italic: Bool = false) -> [[String: Any]] {
        var chunks: [[String: Any]] = []
        var rest = Substring(string)
        repeat {
            let piece = rest.prefix(textLimit)
            rest = rest.dropFirst(piece.count)
            var item: [String: Any] = ["type": "text", "text": ["content": String(piece)]]
            if italic { item["annotations"] = ["italic": true] }
            chunks.append(item)
        } while !rest.isEmpty
        return chunks
    }

    static func color(_ color: HighlightColor) -> String {
        switch color {
        case .yellow: "yellow_background"
        case .green: "green_background"
        case .blue: "blue_background"
        case .pink: "pink_background"
        }
    }

    // MARK: - Сеть

    private func request(_ path: String, method: String, body: [String: Any]) async throws -> [String: Any] {
        var request = URLRequest(url: Self.endpoint.appendingPathComponent(path))
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue(Self.version, forHTTPHeaderField: "Notion-Version")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await session.data(for: request)
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw NotionError.api(http.statusCode, json["message"] as? String ?? "")
        }
        return json
    }
}
