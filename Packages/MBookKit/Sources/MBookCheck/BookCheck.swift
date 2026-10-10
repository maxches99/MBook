import CoreGraphics
import Foundation
import ImageIO
import MBookDomain
import MBookLibrary
import MBookFormatEPUB
import MBookTypeset

/// Проверка книги для прогона корпуса (`scripts/corpus.sh`): открыть, разобрать
/// и сверстать все главы, проверить инварианты. Итог — одна строка JSON.
///
/// Ошибка — книга не открывается или вёрстка нарушает инвариант (дыры между
/// страницами, место чтения не возвращается на свою страницу). Предупреждение —
/// книга читается, но что-то в ней потеряно: сноска не найдена, ссылка ведёт
/// в никуда, картинка не декодируется, текст похож на неверную кодировку.
public struct CheckReport: Codable, Sendable {
    public var file: String
    public var format: String = "?"
    public var status: String = "ok"
    public var error: String?
    public var title: String = ""
    public var sizeKB: Int = 0
    public var chapters = 0
    public var tocEntries = 0
    /// Фиксированная вёрстка: страницы не верстаются, а показываются как есть.
    public var fixedLayout = false
    public var emptyChapters = 0
    public var pages = 0
    public var characters = 0
    public var openMs = 0.0
    public var slowestChapterMs = 0.0
    public var totalMs = 0.0
    public var memoryMB = 0
    public var warnings: [String] = []
    public var failures: [String] = []

    public init(file: String) { self.file = file }

    public mutating func warn(_ text: String) { if !warnings.contains(text) { warnings.append(text) } }
    public mutating func fail(_ text: String) { if !failures.contains(text) { failures.append(text) } }
}

public enum BookCheck {
    public static let column = CGSize(width: 358, height: 760)

    public static func run(_ url: URL) async -> CheckReport {
        var report = CheckReport(file: url.lastPathComponent)
        let started = DispatchTime.now().uptimeNanoseconds
        defer {}
        do {
            let data = try Data(contentsOf: url)
            report.sizeKB = data.count / 1024
            let format = try BookFormatDetector.detect(url: url, data: data)
            report.format = format.rawValue
            let t0 = DispatchTime.now().uptimeNanoseconds
            let document = try await BookOpener.open(data: data, format: format).0
            report.openMs = ms(since: t0)
            report.title = document.metadata.title
            try await check(document, into: &report)
        } catch BookError.drmProtected {
            report.status = "drm"
            report.error = "защищена DRM"
        } catch {
            report.status = "error"
            report.error = String(describing: error)
        }
        report.totalMs = ms(since: started)
        report.memoryMB = Trace.footprintMB()
        if report.status == "ok" {
            if !report.failures.isEmpty { report.status = "fail" } else if !report.warnings.isEmpty { report.status = "warn" }
        }
        return report
    }

    private static func check(_ document: any BookDocument, into report: inout CheckReport) async throws {
        let metadata = document.metadata
        if metadata.isDRMProtected { throw BookError.drmProtected }
        if metadata.title.trimmed.isEmpty || metadata.title == "Без названия" { report.warn("нет названия") }
        report.chapters = document.spine.count
        guard !document.spine.isEmpty else {
            report.fail("пустой spine")
            return
        }

        if document.layout.isFixed {
            checkFixed(document, into: &report)
            return
        }

        let settings = ReaderSettings()
        var anchorsByChapter: [Int: Set<String>] = [:]
        var footnoteIDs: Set<String> = []
        var linkTargets: Set<String> = []
        var images: Set<String> = []
        var textSample = ""

        for item in document.spine {
            let node: DocumentNode
            do {
                node = try await document.content(of: item)
            } catch {
                report.fail("глава \(item.index) не разбирается: \(error)")
                continue
            }
            collect(node, footnotes: &footnoteIDs, links: &linkTargets, images: &images)
            let t0 = DispatchTime.now().uptimeNanoseconds
            let chapter = AttributedBuilder(settings: settings).build(.init(
                node: node, spineIndex: item.index, columnWidth: column.width, columnHeight: column.height,
                bookLanguage: metadata.language
            ))
            let pages = Paginator().paginate(chapter, columnSize: column)
            report.slowestChapterMs = max(report.slowestChapterMs, ms(since: t0))
            anchorsByChapter[item.index] = Set(chapter.anchors.keys)
            report.characters += chapter.plainLength
            report.pages += pages.count
            if textSample.utf16.count < 200_000 { textSample += chapter.plainText(in: NSRange(location: 0, length: chapter.length)) }

            if chapter.plainLength == 0 || chapter.attributed.string.trimmed.isEmpty {
                report.emptyChapters += 1
                continue
            }
            verify(pages: pages, of: chapter, into: &report)
        }

        if report.emptyChapters == report.chapters { report.fail("во всей книге нет текста") }

        // Оглавление: главы и якоря существуют.
        func flatten(_ entries: [TOCEntry]) -> [TOCEntry] { entries.flatMap { [$0] + flatten($0.children) } }
        let toc = flatten(document.toc)
        report.tocEntries = toc.count
        var brokenTOC = 0
        for entry in toc {
            guard document.spine.indices.contains(entry.spineIndex) else { brokenTOC += 1; continue }
            if let anchor = entry.anchor, !(anchorsByChapter[entry.spineIndex]?.contains(anchor) ?? false) {
                brokenTOC += 1
            }
        }
        if brokenTOC > 0 { report.warn("оглавление: \(brokenTOC) из \(toc.count) пунктов без цели") }
        if document.toc.isEmpty, document.spine.count > 3 { report.warn("нет оглавления") }

        var missingNotes = 0
        for id in footnoteIDs where await document.footnote(id) == nil { missingNotes += 1 }
        if missingNotes > 0 { report.warn("сноски: \(missingNotes) из \(footnoteIDs.count) не найдены") }

        var brokenLinks = 0
        for target in linkTargets {
            guard let location = document.resolveLink(target) else { brokenLinks += 1; continue }
            if let anchor = location.anchor, !(anchorsByChapter[location.spineIndex]?.contains(anchor) ?? false) {
                brokenLinks += 1
            }
        }
        if brokenLinks > 0 { report.warn("ссылки: \(brokenLinks) из \(linkTargets.count) ведут в никуда") }

        var brokenImages = 0
        for reference in images {
            guard let data = try? await document.resource(ResourceRef(reference)),
                  let source = CGImageSourceCreateWithData(data as CFData, nil),
                  CGImageSourceGetCount(source) > 0 else { brokenImages += 1; continue }
        }
        if brokenImages > 0 { report.warn("картинки: \(brokenImages) из \(images.count) не открываются") }

        inspectText(textSample, into: &report)
    }

    /// Книга-макет: у каждой страницы должен быть файл и размер макета.
    private static func checkFixed(_ document: any BookDocument, into report: inout CheckReport) {
        report.fixedLayout = true
        report.pages = document.spine.count
        guard let epub = document as? EPUBDocument else { return }
        let fallback: CGSize? = if case .fixed(let size, _) = document.layout { size } else { nil }
        var missing = 0, unsized = 0
        for item in document.spine {
            guard let href = epub.href(of: item), epub.file(at: href) != nil else { missing += 1; continue }
            if epub.pageSize(of: item) == nil, fallback == nil { unsized += 1 }
        }
        if missing > 0 { report.fail("страниц без файла: \(missing)") }
        if unsized > 0 { report.warn("размер страницы: у \(unsized) из \(document.spine.count) не задан viewport") }
    }

    /// Инварианты вёрстки главы: страницы покрывают её без дыр и нахлёстов, и
    /// место чтения, сохранённое на странице, открывает ту же страницу.
    private static func verify(pages: [PageBox], of chapter: TypesetChapter, into report: inout CheckReport) {
        guard !pages.isEmpty else {
            report.fail("глава \(chapter.spineIndex): текст есть, страниц нет")
            return
        }
        var expected = 0
        for page in pages {
            if page.range.location != expected {
                report.fail("глава \(chapter.spineIndex): дыра или нахлёст на \(expected)")
                return
            }
            if page.range.length == 0 { report.fail("глава \(chapter.spineIndex): пустая страница") }
            expected = page.range.location + page.range.length
        }
        if expected != chapter.length { report.fail("глава \(chapter.spineIndex): страницы кончаются на \(expected) из \(chapter.length)") }
        for (index, page) in pages.enumerated() {
            let restored = chapter.index(forPlainOffset: chapter.plainOffset(for: page.range.location))
            if Paginator.pageIndex(for: restored, in: pages) != index {
                report.fail("глава \(chapter.spineIndex): страница \(index) не восстанавливается по смещению")
                return
            }
        }
    }

    private static func collect(
        _ node: DocumentNode, footnotes: inout Set<String>, links: inout Set<String>, images: inout Set<String>
    ) {
        switch node {
        case .inline(let kind, let children):
            switch kind {
            case .footnote(let id): footnotes.insert(id)
            case .link(let target): if case .internalAnchor(let value) = target { links.insert(value) }
            default: break
            }
            for child in children { collect(child, footnotes: &footnotes, links: &links, images: &images) }
        case .block(_, _, let children):
            for child in children { collect(child, footnotes: &footnotes, links: &links, images: &images) }
        case .image(let reference, _, _):
            images.insert(reference.identifier)
        case .text, .rule, .math:
            break
        }
    }

    /// Признаки потерь в тексте: символы замены, неразобранная разметка и
    /// «кракозябры» — UTF-8, прочитанный как cp1251, или cp1251 как Latin-1.
    private static func inspectText(_ text: String, into report: inout CheckReport) {
        let scalars = Array(text.unicodeScalars)
        let replacement = scalars.filter { $0 == "\u{FFFD}" }.count
        if replacement > 3 { report.warn("символы замены U+FFFD: \(replacement)") }

        let cp1251Tail: Set<Unicode.Scalar> = Set("ЂЃ‚ѓ„…†‡€‰Љ‹ЊЌЋЏђ‘’“”•–—™љ›њќћџЎўЈ¤Ґ¦§©Є¬®Ї°±Ііґµ¶·№є»јЅѕї".unicodeScalars)
        var utf8AsCP1251 = 0, cp1251AsLatin1 = 0
        for (first, second) in zip(scalars, scalars.dropFirst()) {
            if (first == "Р" || first == "С"), cp1251Tail.contains(second) { utf8AsCP1251 += 1 }
            if (first == "Ð" || first == "Ñ"), (0x80...0xBF).contains(second.value) { cp1251AsLatin1 += 1 }
        }
        if utf8AsCP1251 > 20 || cp1251AsLatin1 > 20 { report.warn("похоже на неверную кодировку") }

        for leftover in ["&nbsp;", "&amp;", "&#", "</p>", "<p>", "<br"] where text.contains(leftover) {
            report.warn("в тексте разметка: \(leftover)")
        }
    }

    private static func ms(since start: UInt64) -> Double {
        Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
    }
}
