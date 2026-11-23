import CoreGraphics
import Foundation
import MBookDomain
import MBookLibrary

/// Снапшот разбора книги (ROADMAP M1): метаданные, оглавление, дерево каждой главы
/// и тела сносок — стабильный JSON, который удобно читать в диффе. Меняется разбор —
/// меняется снапшот, и ревью видит, что именно сдвинулось.
///
/// Стабильность: ключи отсортированы, у стиля только поля, отличные от умолчаний,
/// числа округлены до тысячных, текст — строки прямо в массиве детей.
public enum DocumentSnapshot {
    public static func json(for url: URL) async -> String {
        let object: [String: Any]
        do {
            let data = try Data(contentsOf: url)
            let format = try BookFormatDetector.detect(url: url, data: data)
            let document = try await BookOpener.open(data: data, format: format).0
            object = try await snapshot(document, format: format.rawValue)
        } catch {
            object = ["error": String(describing: error)]
        }
        let options: JSONSerialization.WritingOptions = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = (try? JSONSerialization.data(withJSONObject: object, options: options)) ?? Data()
        return String(decoding: data, as: UTF8.self) + "\n"
    }

    private static func snapshot(_ document: any BookDocument, format: String) async throws -> [String: Any] {
        var footnoteIDs: Set<String> = []
        var chapters: [[String: Any]] = []
        for item in document.spine {
            let node = try await document.content(of: item)
            collectFootnotes(node, into: &footnoteIDs)
            chapters.append(["id": item.id, "tree": encode(node)])
        }
        var footnotes: [String: Any] = [:]
        for id in footnoteIDs.sorted() {
            footnotes[id] = await document.footnote(id).map(encode) ?? NSNull()
        }
        var result: [String: Any] = [
            "format": format,
            "metadata": metadata(document.metadata),
            "spine": chapters,
        ]
        if !document.toc.isEmpty { result["toc"] = document.toc.map(toc) }
        if !footnotes.isEmpty { result["footnotes"] = footnotes }
        return result
    }

    private static func metadata(_ metadata: BookMetadata) -> [String: Any] {
        var result: [String: Any] = ["title": metadata.title, "authors": metadata.authors]
        if let language = metadata.language { result["language"] = language }
        if let series = metadata.series { result["series"] = series }
        if let index = metadata.seriesIndex { result["seriesIndex"] = round(index) }
        if let annotation = metadata.annotation { result["annotation"] = annotation }
        if metadata.isDRMProtected { result["drm"] = true }
        return result
    }

    private static func toc(_ entry: TOCEntry) -> [String: Any] {
        var result: [String: Any] = ["title": entry.title, "spine": entry.spineIndex]
        if let anchor = entry.anchor { result["anchor"] = anchor }
        if !entry.children.isEmpty { result["children"] = entry.children.map(toc) }
        return result
    }

    // MARK: - Дерево

    private static func encode(_ node: DocumentNode) -> Any {
        switch node {
        case .text(let string):
            return string
        case .rule:
            return ["rule": true]
        case .math(let formula):
            var result: [String: Any] = ["math": mathNodes(formula.root.children)]
            if formula.display { result["display"] = true }
            if let source = formula.source { result["source"] = source }
            result["text"] = formula.text
            return result
        case .image(let reference, let alt, let size):
            var result: [String: Any] = ["image": reference.identifier]
            if let alt { result["alt"] = alt }
            if let size { result["size"] = [round(size.width), round(size.height)] }
            return result
        case .inline(let kind, let children):
            var result = inlineKind(kind)
            if !children.isEmpty { result["children"] = children.map(encode) }
            return result
        case .block(let kind, let attrs, let children):
            var result = blockKind(kind)
            if let id = attrs.id { result["id"] = id }
            if let lang = attrs.lang { result["lang"] = lang }
            let style = style(attrs.style)
            if !style.isEmpty { result["style"] = style }
            result["children"] = children.map(encode)
            return result
        }
    }

    /// Поддерево MathML: лист — `{"mi": "x"}`, элемент — `{"mfrac": [...]}`, атрибуты — рядом.
    private static func mathNodes(_ nodes: [MathNode]) -> [Any] {
        nodes.map { node -> Any in
            var result: [String: Any] = [node.name: node.isToken ? node.text as Any : mathNodes(node.children) as Any]
            if !node.attributes.isEmpty { result["attributes"] = node.attributes }
            return result
        }
    }

    private static func blockKind(_ kind: BlockKind) -> [String: Any] {
        switch kind {
        case .paragraph: ["block": "paragraph"]
        case .heading(let level): ["block": "heading", "level": level]
        case .blockquote: ["block": "blockquote"]
        case .epigraph: ["block": "epigraph"]
        case .poem: ["block": "poem"]
        case .verse: ["block": "verse"]
        case .list(let ordered): ["block": ordered ? "orderedList" : "list"]
        case .listItem: ["block": "listItem"]
        case .codeBlock: ["block": "code"]
        case .figure: ["block": "figure"]
        case .table: ["block": "table"]
        case .tableRow: ["block": "row"]
        case .tableCell(let header): header ? ["block": "cell", "header": true] : ["block": "cell"]
        case .section(let id): id.map { ["block": "section", "sectionID": $0] } ?? ["block": "section"]
        }
    }

    private static func inlineKind(_ kind: InlineKind) -> [String: Any] {
        switch kind {
        case .emphasis: ["inline": "emphasis"]
        case .strong: ["inline": "strong"]
        case .strikethrough: ["inline": "strikethrough"]
        case .underline: ["inline": "underline"]
        case .code: ["inline": "code"]
        case .subscriptText: ["inline": "subscript"]
        case .superscriptText: ["inline": "superscript"]
        case .smallCaps(let all): ["inline": all ? "allSmallCaps" : "smallCaps"]
        case .fontScale(let scale): ["inline": "fontScale", "scale": scale]
        case .link(.internalAnchor(let target)): ["link": target]
        case .link(.external(let url)): ["link": url.absoluteString, "external": true]
        case .footnote(let id): ["footnote": id]
        case .anchor(let id): ["anchor": id]
        }
    }

    /// Только то, что отличается от умолчаний, — иначе каждый абзац тащит десяток нулей.
    private static func style(_ style: ComputedStyle) -> [String: Any] {
        var result: [String: Any] = [:]
        if style.fontScale != 1 { result["fontScale"] = round(style.fontScale) }
        if style.weight == .bold { result["bold"] = true }
        if style.italic { result["italic"] = true }
        if style.alignment != .inherited { result["align"] = "\(style.alignment)" }
        if let indent = style.firstLineIndent { result["indent"] = round(indent) }
        if style.spaceBefore != 0 { result["spaceBefore"] = round(style.spaceBefore) }
        if style.spaceAfter != 0 { result["spaceAfter"] = round(style.spaceAfter) }
        if style.marginLeading != 0 { result["marginLeading"] = round(style.marginLeading) }
        if style.marginTrailing != 0 { result["marginTrailing"] = round(style.marginTrailing) }
        if style.monospaced { result["monospaced"] = true }
        if style.keepWithNext { result["keepWithNext"] = true }
        if style.underline { result["underline"] = true }
        if style.strikethrough { result["strikethrough"] = true }
        switch style.fontFamily {
        case .serif?: result["font"] = "serif"
        case .sansSerif?: result["font"] = "sans-serif"
        case .monospace?: result["font"] = "monospace"
        case .embedded(let faces)?: result["font"] = "embedded:\(faces.count)"
        case .reader?: result["font"] = "reader"
        case nil: break
        }
        return result
    }

    /// Десятичное число: `JSONSerialization` печатает `Double` как 0.80000000000000004.
    private static func round(_ value: Double) -> NSDecimalNumber {
        NSDecimalNumber(string: "\((value * 1000).rounded() / 1000)")
    }
    private static func round(_ value: CGFloat) -> NSDecimalNumber { round(Double(value)) }

    private static func collectFootnotes(_ node: DocumentNode, into ids: inout Set<String>) {
        switch node {
        case .inline(.footnote(let id), let children):
            ids.insert(id)
            children.forEach { collectFootnotes($0, into: &ids) }
        case .inline(_, let children), .block(_, _, let children):
            children.forEach { collectFootnotes($0, into: &ids) }
        case .text, .image, .rule, .math:
            break
        }
    }
}
