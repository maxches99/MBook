import CoreGraphics
import Foundation
import MBookDomain
import MBookXML

/// Фиксированная вёрстка EPUB: признаки в OPF и у Apple, размер страницы-макета.
enum FixedLayout {
    /// `rendition:layout` в метаданных OPF (EPUB 3) или `fixed-layout` в файле
    /// настроек iBooks (EPUB 2 от Apple и конвертеров под него).
    static func detect(metadata: MarkupElement?, archive: ZIPArchive) -> Bool {
        let metas = metadata?.children(named: "meta") ?? []
        let properties = EPUBMetadata.properties(metadata)
        if properties.contains(where: { $0.name == "rendition:layout" && $0.value.lowercased() == "pre-paginated" }) {
            return true
        }
        if metas.contains(where: { $0["name"] == "fixed-layout" && $0["content"]?.lowercased() == "true" }) { return true }
        let apple = "META-INF/com.apple.ibooks.display-options.xml"
        if archive.contains(apple), let data = try? archive.data(for: apple) {
            let xml = XMLReader.parse(String(decoding: data, as: UTF8.self))
            return xml.descendants(named: "option").contains {
                $0["name"] == "fixed-layout" && $0.text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "true"
            }
        }
        return false
    }

    /// Развороты: `rendition:spread` не `none` — страницы задуманы парами.
    static func spread(metadata: MarkupElement?) -> Bool {
        let value = EPUBMetadata.properties(metadata).first { $0.name == "rendition:spread" }?.value.lowercased()
        return value != "none"
    }

    /// Размер страницы из `<meta name="viewport" content="width=600, height=800">`.
    static func viewport(in document: MarkupElement) -> CGSize? {
        guard let meta = document.descendants(named: "meta").first(where: { ($0["name"] ?? "").lowercased() == "viewport" }),
              let content = meta["content"] else { return nil }
        return viewport(content)
    }

    static func viewport(_ content: String) -> CGSize? {
        var width: Double?
        var height: Double?
        for part in content.split(whereSeparator: { $0 == "," || $0 == ";" }) {
            let pair = part.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            guard pair.count == 2 else { continue }
            if pair[0] == "width" { width = Double(pair[1].filter { $0.isNumber || $0 == "." }) }
            if pair[0] == "height" { height = Double(pair[1].filter { $0.isNumber || $0 == "." }) }
        }
        guard let width, let height, width > 0, height > 0 else { return nil }
        return CGSize(width: width, height: height)
    }
}
