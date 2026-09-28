import Foundation
import MBookDomain
import MBookXML

/// FB2 — один XML-файл. Разбирается целиком при открытии, но в `DocumentNode`
/// превращается по главам, по требованию.
public final class FB2Document: BookDocument {
    public let metadata: BookMetadata
    public let spine: [SpineItem]
    public let toc: [TOCEntry]
    public let footnotes: [String: DocumentNode]

    private let sections: [MarkupElement]
    private let binaries: [String: Data]
    /// id элемента → глава: id в FB2 сквозные по всему файлу, ссылка знает только id.
    private let spineIndexByID: [String: Int]
    public let coverData: Data?

    public init(data: Data) throws {
        let text = FB2Encoding.decode(data)
        let root = XMLReader.parse(text)
        guard let book = root.firstDescendant(named: "fictionbook") else {
            throw BookError.corrupted(String(localized: "нет корневого элемента FictionBook"))
        }

        let bodies = book.children(named: "body")
        guard !bodies.isEmpty else { throw BookError.corrupted(String(localized: "в книге нет <body>")) }

        let mainBodies = bodies.filter { ($0["name"] ?? "") != "notes" }
        let noteBodies = bodies.filter { ($0["name"] ?? "") == "notes" }
        let source = mainBodies.isEmpty ? bodies : mainBodies

        // Главы — секции верхнего уровня; книга без секций читается как одна глава.
        var chapters: [MarkupElement] = []
        for body in source {
            let topSections = body.children(named: "section")
            if topSections.isEmpty {
                chapters.append(body)
            } else {
                // Заголовок тела (например, название части) прицепляем к первой секции.
                chapters.append(contentsOf: topSections)
            }
        }
        sections = chapters

        var byID: [String: Int] = [:]
        func collectIDs(_ element: MarkupElement, into index: Int) {
            if let id = element["id"], byID[id] == nil { byID[id] = index }
            for child in element.elements { collectIDs(child, into: index) }
        }
        for (index, section) in chapters.enumerated() { collectIDs(section, into: index) }
        spineIndexByID = byID

        var binaryTable: [String: Data] = [:]
        for binary in book.children(named: "binary") {
            guard let id = binary["id"] else { continue }
            let encoded = binary.text.filter { !$0.isWhitespace }
            if let decoded = Data(base64Encoded: encoded) { binaryTable[id] = decoded }
        }
        binaries = binaryTable

        let description = book.firstChild(named: "description")
        let titleInfo = description?.firstChild(named: "title-info")
        var parsed = FB2Metadata.parse(titleInfo: titleInfo)
        if let isbn = description?.firstChild(named: "publish-info")?.firstChild(named: "isbn")?.text
            .filter({ $0.isNumber || $0 == "X" || $0 == "x" }), isbn.count == 10 || isbn.count == 13 {
            parsed.isbn = isbn.uppercased()
        }
        metadata = parsed
        coverData = FB2Metadata.coverReference(in: titleInfo).flatMap { binaryTable[$0] }

        var notes: [String: DocumentNode] = [:]
        for body in noteBodies {
            for section in body.descendants(named: "section") {
                guard let id = section["id"] else { continue }
                notes[id] = FB2NodeBuilder.build(section, depth: 0)
            }
        }
        footnotes = notes

        spine = sections.enumerated().map { index, section in
            SpineItem(
                id: section["id"] ?? "section-\(index)",
                index: index,
                // Вес главы для прогресса, а не точная длина: нормализация всей
                // книги ради весов стоила половину времени открытия FB2.
                characterCount: section.textLength
            )
        }

        toc = sections.enumerated().map { index, section in
            TOCEntry(
                title: FB2NodeBuilder.sectionTitle(section) ?? String(localized: "Глава \(index + 1)"),
                spineIndex: index,
                anchor: section["id"]
            )
        }
    }

    public func content(of item: SpineItem) async throws -> DocumentNode {
        guard sections.indices.contains(item.index) else {
            throw BookError.corrupted(String(localized: "глава \(item.index) отсутствует"))
        }
        return FB2NodeBuilder.build(sections[item.index], depth: 0)
    }

    public func resolveLink(_ target: String) -> LinkLocation? {
        let id = target.hasPrefix("#") ? String(target.dropFirst()) : target
        guard let index = spineIndexByID[id] else { return nil }
        // Ссылка на саму главу — это её начало, якорь не нужен.
        return LinkLocation(spineIndex: index, anchor: sections[index]["id"] == id ? nil : id)
    }

    public func resource(_ ref: ResourceRef) async throws -> Data {
        let key = ref.identifier.hasPrefix("#") ? String(ref.identifier.dropFirst()) : ref.identifier
        guard let data = binaries[key] else { throw BookError.resourceMissing(ref.identifier) }
        return data
    }
}

enum FB2Metadata {
    static func parse(titleInfo: MarkupElement?) -> BookMetadata {
        let title = titleInfo?.firstChild(named: "book-title")?.text.trimmed ?? String(localized: "Без названия")
        let authors = (titleInfo?.children(named: "author") ?? []).map(personName).filter { !$0.isEmpty }
        let sequence = titleInfo?.firstChild(named: "sequence")
        let annotation = titleInfo?.firstChild(named: "annotation")?.text.trimmed
        return BookMetadata(
            title: title.isEmpty ? String(localized: "Без названия") : title,
            authors: authors,
            series: sequence?["name"],
            seriesIndex: sequence?["number"].flatMap(Double.init),
            language: titleInfo?.firstChild(named: "lang")?.text.trimmed,
            annotation: annotation?.isEmpty == true ? nil : annotation
        )
    }

    static func personName(_ element: MarkupElement) -> String {
        let parts = ["first-name", "middle-name", "last-name"].compactMap {
            element.firstChild(named: $0)?.text.trimmed
        }
        let name = parts.filter { !$0.isEmpty }.joined(separator: " ")
        return name.isEmpty ? (element.firstChild(named: "nickname")?.text.trimmed ?? "") : name
    }

    static func coverReference(in titleInfo: MarkupElement?) -> String? {
        guard let image = titleInfo?.firstDescendant(named: "image") else { return nil }
        let href = image["href"] ?? image["xlink:href"] ?? image["l:href"]
        return href.map { $0.hasPrefix("#") ? String($0.dropFirst()) : $0 }
    }
}
