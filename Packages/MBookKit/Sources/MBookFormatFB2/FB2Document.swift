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
    public let coverData: Data?

    public init(data: Data) throws {
        let text = FB2Encoding.decode(data)
        let root = XMLReader.parse(text)
        guard let book = root.firstDescendant(named: "fictionbook") else {
            throw BookError.corrupted("нет корневого элемента FictionBook")
        }

        let bodies = book.children(named: "body")
        guard !bodies.isEmpty else { throw BookError.corrupted("в книге нет <body>") }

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

        var binaryTable: [String: Data] = [:]
        for binary in book.children(named: "binary") {
            guard let id = binary["id"] else { continue }
            let encoded = binary.text.filter { !$0.isWhitespace }
            if let decoded = Data(base64Encoded: encoded) { binaryTable[id] = decoded }
        }
        binaries = binaryTable

        let description = book.firstChild(named: "description")
        let titleInfo = description?.firstChild(named: "title-info")
        metadata = FB2Metadata.parse(titleInfo: titleInfo)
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
                characterCount: TextNormalizer.normalize(section.text).count
            )
        }

        toc = sections.enumerated().map { index, section in
            TOCEntry(
                title: FB2NodeBuilder.sectionTitle(section) ?? "Глава \(index + 1)",
                spineIndex: index,
                anchor: section["id"]
            )
        }
    }

    public func content(of item: SpineItem) async throws -> DocumentNode {
        guard sections.indices.contains(item.index) else {
            throw BookError.corrupted("глава \(item.index) отсутствует")
        }
        return FB2NodeBuilder.build(sections[item.index], depth: 0)
    }

    public func resource(_ ref: ResourceRef) async throws -> Data {
        let key = ref.identifier.hasPrefix("#") ? String(ref.identifier.dropFirst()) : ref.identifier
        guard let data = binaries[key] else { throw BookError.resourceMissing(ref.identifier) }
        return data
    }
}

enum FB2Metadata {
    static func parse(titleInfo: MarkupElement?) -> BookMetadata {
        let title = titleInfo?.firstChild(named: "book-title")?.text.trimmed ?? "Без названия"
        let authors = (titleInfo?.children(named: "author") ?? []).map(personName).filter { !$0.isEmpty }
        let sequence = titleInfo?.firstChild(named: "sequence")
        let annotation = titleInfo?.firstChild(named: "annotation")?.text.trimmed
        return BookMetadata(
            title: title.isEmpty ? "Без названия" : title,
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
