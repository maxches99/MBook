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
    public let spineVersion: Int
    /// Главы прежней нарезки (только секции верхнего уровня) → номера глав в
    /// нынешней, по порядку текста. Нужны, чтобы перенести сохранённые места (ADR-061).
    public let legacyChapters: [Range<Int>]

    /// Больше этого (знаков текста) секцию с вложенными секциями режем на них:
    /// том «Войны и мира» одной главой — это секунды вёрстки при открытии и
    /// растр страницы из строки в 700 тыс. знаков (ADR-061).
    public static let splitThreshold = 50_000
    /// Секцию без вложенных секций больше этого режем по абзацам на куски около
    /// `splitThreshold` (FORMATS §2.2): комментарии в конце тома, книга одним
    /// куском. Цена — неполная страница на месте разреза.
    public static let chunkThreshold = 100_000

    private let sections: [Piece]
    /// Картинки в base64 как есть: раскодируются, когда их просят, — обложка
    /// или иллюстрация на 1 МБ стоила 80 мс открытия книги (ADR-061).
    private let binaries: [String: String]
    /// id элемента → глава: id в FB2 сквозные по всему файлу, ссылка знает только id.
    private let spineIndexByID: [String: Int]
    public let coverData: Data?

    /// Кусок книги, ставший главой: секция целиком или «шапка» разрезанной секции —
    /// её заголовок и эпиграф до первой вложенной секции. `depth` — вложенность
    /// в исходном файле: от неё зависят уровень и размер заголовков.
    private struct Piece {
        let element: MarkupElement
        let depth: Int
        let length: Int
    }

    /// Длины секции и вложенных секций, за один проход по дереву: подсчёт заново на
    /// каждом уровне вложенности — это ещё несколько проходов по тексту всей книги.
    private struct Measure {
        var length = 0
        var sections: [Measure] = []

        init(_ element: MarkupElement) {
            for content in element.children {
                switch content {
                case .text(let string): length += MarkupElement.utf16Count(string)
                case .element(let child) where child.name == "section":
                    let nested = Measure(child)
                    sections.append(nested)
                    length += nested.length
                case .element(let child): length += child.textLength
                }
            }
        }
    }

    /// - Parameter legacySpine: резать только по секциям верхнего уровня, как до
    ///   ADR-061, — чтобы пересчитать места, сохранённые в той нарезке.
    public init(data: Data, legacySpine: Bool = false) throws {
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
        // Большая секция с вложенными режется на них (рекурсивно): шапка — своя глава.
        var chapters: [Piece] = []
        var legacy: [Range<Int>] = []
        var byID: [String: Int] = [:]
        var toc: [TOCEntry] = []
        func collectIDs(_ element: MarkupElement, into index: Int) {
            if !element.attributes.isEmpty, let id = element["id"], byID[id] == nil { byID[id] = index }
            for case .element(let child) in element.children { collectIDs(child, into: index) }
        }
        /// Оглавление внутри неразрезанного куска: вложенные секции с заголовком и id.
        func innerTOC(_ element: MarkupElement, spineIndex: Int, level: Int) -> [TOCEntry] {
            element.children(named: "section").flatMap { section -> [TOCEntry] in
                let nested = innerTOC(section, spineIndex: spineIndex, level: level + 1)
                guard let id = section["id"], section.firstChild(named: "title") != nil,
                      let title = FB2NodeBuilder.sectionTitle(section) else { return nested }
                return [TOCEntry(title: title, spineIndex: spineIndex, anchor: id, level: level, children: nested)]
            }
        }
        /// Куски примерно поровну, разрез — перед абзацем и не сразу после заголовка.
        func chunk(_ section: MarkupElement, depth: Int, length: Int) {
            let target = length / ((length + Self.splitThreshold - 1) / Self.splitThreshold)
            var pending: [MarkupContent] = []
            var size = 0
            var previous = ""
            var isFirst = true
            func flush() {
                // Первый кусок — с id секции: ссылки и оглавление ведут в её начало.
                let element = MarkupElement(name: "section", attributes: isFirst ? section.attributes : [:], children: pending)
                collectIDs(element, into: chapters.count)
                chapters.append(Piece(element: element, depth: depth, length: size))
                isFirst = false
                pending.removeAll()
                size = 0
            }
            for child in section.children {
                if case .element(let element) = child, element.name == "p", size >= target,
                   !["title", "subtitle", "epigraph"].contains(previous) {
                    flush()
                }
                pending.append(child)
                switch child {
                case .text(let string): size += MarkupElement.utf16Count(string)
                case .element(let element):
                    size += element.textLength
                    previous = element.name
                }
            }
            flush()
        }
        func split(_ section: MarkupElement, depth: Int, measure: Measure) -> [TOCEntry] {
            let first = chapters.count
            guard !legacySpine, !measure.sections.isEmpty, measure.length > Self.splitThreshold else {
                if !legacySpine, measure.sections.isEmpty, measure.length > Self.chunkThreshold {
                    chunk(section, depth: depth, length: measure.length)
                } else {
                    chapters.append(Piece(element: section, depth: depth, length: measure.length))
                    collectIDs(section, into: first)
                }
                let inner = innerTOC(section, spineIndex: first, level: depth + 1)
                // Вложенная секция без заголовка в оглавление не идёт, верхнего уровня — идёт всегда.
                let title = depth == 0 || section.firstChild(named: "title") != nil ? FB2NodeBuilder.sectionTitle(section) : nil
                guard let title = title ?? (depth == 0 ? String(localized: "Глава \(first + 1)") : nil) else { return inner }
                return [TOCEntry(title: title, spineIndex: first, anchor: section["id"], level: depth, children: inner)]
            }
            // Содержимое между вложенными секциями (шапка, редкий «хвост») — свои куски.
            var pending: [MarkupContent] = []
            var children: [TOCEntry] = []
            func flush(head: Bool) {
                defer { pending.removeAll() }
                let loose = MarkupElement(name: "section", children: pending)
                guard loose.elements.contains(where: { $0.name != "empty-line" }) else { return }
                var element = loose
                if head { element.attributes = section.attributes }
                collectIDs(element, into: chapters.count)
                chapters.append(Piece(element: element, depth: depth, length: element.textLength))
            }
            var nested = measure.sections.makeIterator()
            var seenSection = false
            for child in section.children {
                if case .element(let element) = child, element.name == "section", let size = nested.next() {
                    flush(head: !seenSection)
                    seenSection = true
                    children += split(element, depth: depth + 1, measure: size)
                } else {
                    pending.append(child)
                }
            }
            flush(head: false)
            // Ссылка на разрезанную секцию ведёт в начало её первого куска.
            if let id = section["id"] { byID[id] = first }
            let title = FB2NodeBuilder.sectionTitle(section) ?? String(localized: "Глава \(first + 1)")
            return [TOCEntry(title: title, spineIndex: first, anchor: nil, level: depth, children: children)]
        }
        for body in source {
            let topSections = body.children(named: "section")
            if topSections.isEmpty {
                legacy.append(chapters.count..<chapters.count + 1)
                collectIDs(body, into: chapters.count)
                chapters.append(Piece(element: body, depth: 0, length: body.textLength))
                toc.append(TOCEntry(title: FB2NodeBuilder.sectionTitle(body) ?? String(localized: "Глава \(chapters.count)"),
                                    spineIndex: chapters.count - 1))
            } else {
                // Заголовок тела (например, название части) прицепляем к первой секции.
                for section in topSections {
                    let first = chapters.count
                    toc += split(section, depth: 0, measure: Measure(section))
                    legacy.append(first..<chapters.count)
                }
            }
        }
        sections = chapters
        legacyChapters = legacy
        spineVersion = chapters.count == legacy.count ? 1 : 2
        spineIndexByID = byID
        self.toc = toc

        var binaryTable: [String: String] = [:]
        for binary in book.children(named: "binary") {
            guard let id = binary["id"] else { continue }
            binaryTable[id] = binary.text
        }
        binaries = binaryTable

        let description = book.firstChild(named: "description")
        let titleInfo = description?.firstChild(named: "title-info")
        metadata = FB2Metadata.parse(description: description)
        coverData = FB2Metadata.coverReference(in: titleInfo).flatMap { binaryTable[$0] }.flatMap(Self.decode)

        var notes: [String: DocumentNode] = [:]
        for body in noteBodies {
            for section in body.descendants(named: "section") {
                guard let id = section["id"] else { continue }
                notes[id] = FB2NodeBuilder.build(section, depth: 0)
            }
        }
        footnotes = notes

        spine = sections.enumerated().map { index, piece in
            SpineItem(
                id: piece.element["id"] ?? "section-\(index)",
                index: index,
                // Вес главы для прогресса, а не точная длина: нормализация всей
                // книги ради весов стоила половину времени открытия FB2.
                characterCount: piece.length
            )
        }
    }

    /// base64 с переводами строк и пробелами внутри — как их пишут в FB2.
    private static func decode(_ encoded: String) -> Data? {
        Data(base64Encoded: encoded, options: .ignoreUnknownCharacters)
    }

    public func content(of item: SpineItem) async throws -> DocumentNode {
        guard sections.indices.contains(item.index) else {
            throw BookError.corrupted(String(localized: "глава \(item.index) отсутствует"))
        }
        let piece = sections[item.index]
        return FB2NodeBuilder.build(piece.element, depth: piece.depth)
    }

    public func resolveLink(_ target: String) -> LinkLocation? {
        let id = target.hasPrefix("#") ? String(target.dropFirst()) : target
        guard let index = spineIndexByID[id] else { return nil }
        // Ссылка на саму главу — это её начало, якорь не нужен.
        return LinkLocation(spineIndex: index, anchor: sections[index].element["id"] == id ? nil : id)
    }

    public func resource(_ ref: ResourceRef) async throws -> Data {
        let key = ref.identifier.hasPrefix("#") ? String(ref.identifier.dropFirst()) : ref.identifier
        guard let data = binaries[key].flatMap(Self.decode) else { throw BookError.resourceMissing(ref.identifier) }
        return data
    }
}

enum FB2Metadata {
    /// Сведения из `<description>`: `title-info` и ISBN из `publish-info`.
    static func parse(description: MarkupElement?) -> BookMetadata {
        var parsed = parse(titleInfo: description?.firstChild(named: "title-info"))
        if let isbn = description?.firstChild(named: "publish-info")?.firstChild(named: "isbn")?.text
            .filter({ $0.isNumber || $0 == "X" || $0 == "x" }), isbn.count == 10 || isbn.count == 13 {
            parsed.isbn = isbn.uppercased()
        }
        if let id = description?.firstChild(named: "document-info")?.firstChild(named: "id")?.text.trimmed, !id.isEmpty {
            parsed.identifier = id
        }
        return parsed
    }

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
