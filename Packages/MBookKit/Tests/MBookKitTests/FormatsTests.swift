import AppKit
import CoreGraphics
import Foundation
import MBookDomain
import Testing
@testable import MBookFormats
@testable import MBookLibrary

@Suite("Форматы", .serialized)
struct FormatsTests {
    static let root: URL = {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("formats-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    /// Открыть как это сделает библиотека: формат по содержимому и имени.
    static func open(_ data: Data, name: String) async throws -> (BookFormat, any BookDocument) {
        let url = root.appendingPathComponent(name)
        try data.write(to: url)
        let format = try BookFormatDetector.detect(url: url, data: data)
        return (format, try await BookOpener.open(data: data, format: format, name: name).0)
    }

    static func text(_ document: any BookDocument) async throws -> String {
        var parts: [String] = []
        for item in document.spine {
            let node: DocumentNode = try await document.content(of: item)
            parts.append(node.plainText)
        }
        return parts.joined(separator: "\n")
    }

    /// ZIP системной утилитой — у пакета писателя ZIP нет.
    static func zip(_ files: [String: Data], name: String) throws -> Data {
        let folder = root.appendingPathComponent(UUID().uuidString)
        for (path, data) in files {
            let url = folder.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url)
        }
        let archive = root.appendingPathComponent(name)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        process.currentDirectoryURL = folder
        process.arguments = ["-q", "-X", "-r", archive.path] + files.keys.sorted()
        try process.run()
        process.waitUntilExit()
        return try Data(contentsOf: archive)
    }

    @Test("TXT в cp1251: кодировка, главы по «Главам», абзацы по пустым строкам")
    func txt() async throws {
        let source = "Глава 1\n\nПервый абзац,\nпродолжение строки.\n\nВторой абзац.\n\nГлава 2\n\nТретий абзац."
        let cp1251 = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.windowsCyrillic.rawValue)))
        let (format, document) = try await Self.open(source.data(using: cp1251)!, name: "Повесть.txt")
        #expect(format == .txt)
        #expect(document.metadata.title == "Повесть")
        #expect(document.metadata.language == "ru")
        #expect(document.spine.count == 2)
        #expect(document.toc.map(\.title) == ["Глава 1", "Глава 2"])
        #expect(try await Self.text(document).contains("Первый абзац, продолжение строки."))
    }

    @Test("Markdown: заголовки, жирный, списки")
    func markdown() async throws {
        let source = "# Книга\n\nВступление с **жирным** и *курсивом*.\n\n## Часть первая\n\n- раз\n- два\n\n## Часть вторая\n\nКонец."
        let (format, document) = try await Self.open(Data(source.utf8), name: "notes.md")
        #expect(format == .md)
        #expect(document.metadata.title == "Книга")
        let text = try await Self.text(document)
        #expect(text.contains("Вступление с жирным и курсивом."))
        #expect(text.contains("раз"))
        #expect(document.spine.count >= 2)
    }

    @Test("HTML: заголовок страницы, главы по h1")
    func html() async throws {
        let source = "<html><head><meta charset=\"utf-8\"><title>Сказки</title></head><body><h1>Первая</h1><p>Жили-были.</p><h1>Вторая</h1><p>И жили.</p></body></html>"
        let (format, document) = try await Self.open(Data(source.utf8), name: "tales.html")
        #expect(format == .html)
        #expect(document.metadata.title == "Сказки")
        #expect(document.toc.map(\.title) == ["Первая", "Вторая"])
    }

    @Test("RTF: крупный шрифт — глава, жирный сохраняется")
    func rtf() async throws {
        let attributed = NSMutableAttributedString()
        attributed.append(NSAttributedString(string: "Глава первая\n", attributes: [.font: NSFont.systemFont(ofSize: 24)]))
        attributed.append(NSAttributedString(string: "Обычный текст ", attributes: [.font: NSFont.systemFont(ofSize: 12)]))
        attributed.append(NSAttributedString(string: "жирный", attributes: [.font: NSFont.boldSystemFont(ofSize: 12)]))
        attributed.append(NSAttributedString(string: ".\n", attributes: [.font: NSFont.systemFont(ofSize: 12)]))
        let data = try attributed.data(from: NSRange(location: 0, length: attributed.length), documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf])
        let (format, document) = try await Self.open(data, name: "doc.rtf")
        #expect(format == .rtf)
        #expect(document.toc.first?.title == "Глава первая")
        let node = try await document.content(of: document.spine[0])
        #expect(node.containsInline(.strong))
    }

    @Test("DOCX: стили заголовков — главы, жирный и курсив, автор из core.xml")
    func docx() async throws {
        let body = """
        <?xml version="1.0"?><w:document xmlns:w="w"><w:body>
        <w:p><w:pPr><w:pStyle w:val="Heading1"/></w:pPr><w:r><w:t>Начало</w:t></w:r></w:p>
        <w:p><w:r><w:t xml:space="preserve">Текст и </w:t></w:r><w:r><w:rPr><w:b/></w:rPr><w:t>жирное</w:t></w:r></w:p>
        <w:p><w:pPr><w:pStyle w:val="Heading1"/></w:pPr><w:r><w:t>Продолжение</w:t></w:r></w:p>
        <w:p><w:r><w:rPr><w:i/></w:rPr><w:t>Курсив</w:t></w:r></w:p>
        </w:body></w:document>
        """
        let core = "<?xml version=\"1.0\"?><cp:coreProperties><dc:title>Рукопись</dc:title><dc:creator>Иван Петров</dc:creator></cp:coreProperties>"
        let data = try Self.zip(["word/document.xml": Data(body.utf8), "docProps/core.xml": Data(core.utf8), "[Content_Types].xml": Data("<Types/>".utf8)], name: "a.docx")
        let (format, document) = try await Self.open(data, name: "a.docx")
        #expect(format == .docx)
        #expect(document.metadata.title == "Рукопись")
        #expect(document.metadata.authors == ["Иван Петров"])
        #expect(document.toc.map(\.title) == ["Начало", "Продолжение"])
        #expect(try await document.content(of: document.spine[0]).containsInline(.strong))
    }

    @Test("ODT: text:h и text:p")
    func odt() async throws {
        let content = "<?xml version=\"1.0\"?><office:document-content><office:body><office:text><text:h text:outline-level=\"1\">Глава</text:h><text:p>Абзац один.</text:p><text:h text:outline-level=\"1\">Другая</text:h><text:p>Абзац два.</text:p></office:text></office:body></office:document-content>"
        let data = try Self.zip(["mimetype": Data("application/vnd.oasis.opendocument.text".utf8), "content.xml": Data(content.utf8)], name: "b.odt")
        let (format, document) = try await Self.open(data, name: "b.odt")
        #expect(format == .odt)
        #expect(document.toc.map(\.title) == ["Глава", "Другая"])
        #expect(try await Self.text(document).contains("Абзац два."))
    }

    @Test("PalmDOC: литералы, повтор, пробел с буквой")
    func palmDOC() {
        // «abc» литералами, повтор на 3 назад длиной 3, « d».
        let compressed: [UInt8] = [0x61, 0x62, 0x63, 0x80, 0x18, 0xE4]
        #expect(String(decoding: MOBIDocument.palmDOC(compressed), as: UTF8.self) == "abcabc d")
        // Хвост записи: байт многобайтового символа.
        #expect(MOBIDocument.trailingSize([0x41, 0x42, 0x00], flags: 1) == 1)
    }

    /// Минимальный MOBI без сжатия: заголовки PalmDB, PalmDOC, MOBI и одна запись текста.
    static func mobi(html: String, title: String) -> Data {
        func u16(_ value: Int) -> [UInt8] { [UInt8(value >> 8 & 0xFF), UInt8(value & 0xFF)] }
        func u32(_ value: Int) -> [UInt8] { (0..<4).map { UInt8(value >> (24 - $0 * 8) & 0xFF) } }
        let text = Array(html.utf8)
        let titleBytes = Array(title.utf8)
        var record0 = u16(1) + u16(0) + u32(text.count) + u16(1) + u16(4096) + u16(0) + u16(0)
        var mobi = Array("MOBI".utf8) + u32(0xE8) + u32(2) + u32(65001)
        mobi += [UInt8](repeating: 0, count: 0xE8 - mobi.count)
        record0 += mobi
        let nameOffset = record0.count
        record0 += titleBytes
        // Смещение и длина полного названия — в заголовке MOBI (0x54, 0x58 от начала записи).
        record0.replaceSubrange(0x54..<0x58, with: u32(nameOffset))
        record0.replaceSubrange(0x58..<0x5C, with: u32(titleBytes.count))
        var header = [UInt8](repeating: 0, count: 78)
        header.replaceSubrange(60..<68, with: Array("BOOKMOBI".utf8))
        header.replaceSubrange(76..<78, with: u16(2))
        let start = 78 + 16 + 2
        let table = u32(start) + u32(0) + u32(start + record0.count) + u32(0)
        return Data(header + table + [0, 0] + record0 + text)
    }

    @Test("MOBI: главы по mbp:pagebreak, название из заголовка")
    func mobi() async throws {
        let html = "<html><body><h1>Глава 1</h1><p>Первая.</p><mbp:pagebreak/><h1>Глава 2</h1><p>Вторая.</p></body></html>"
        let (format, document) = try await Self.open(Self.mobi(html: html, title: "Kindle-книга"), name: "k.azw3")
        #expect(format == .mobi)
        #expect(document.metadata.title == "Kindle-книга")
        #expect(document.spine.count == 2)
        #expect(try await Self.text(document).contains("Вторая."))
    }

    @Test("CBZ: страница-картинка на главу, по порядку имён, обложка — первая")
    func cbz() async throws {
        func png(_ gray: CGFloat) -> Data {
            let context = CGContext(data: nil, width: 20, height: 30, bitsPerComponent: 8, bytesPerRow: 0,
                                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            context.setFillColor(CGColor(gray: gray, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: 20, height: 30))
            return NSBitmapImageRep(cgImage: context.makeImage()!).representation(using: .png, properties: [:])!
        }
        let data = try Self.zip(["page10.png": png(0.2), "page2.png": png(0.5), "page1.png": png(0.8)], name: "c.cbz")
        let (format, document) = try await Self.open(data, name: "c.cbz")
        #expect(format == .cbz)
        #expect(document.spine.count == 3)
        guard case .block(_, _, let children) = try await document.content(of: document.spine[1]),
              case .image(let ref, _, let size)? = children.first else {
            Issue.record("вторая страница — не картинка")
            return
        }
        #expect(ref.identifier == "page2.png", "естественный порядок: 1, 2, 10")
        #expect(size == CGSize(width: 20, height: 30))
        #expect(try await document.resource(ref).count > 0)
    }

    @Test("PDF: страницы — главы, название из свойств, обложка")
    func pdf() async throws {
        let url = Self.root.appendingPathComponent("p.pdf")
        var box = CGRect(x: 0, y: 0, width: 200, height: 300)
        let context = CGContext(url as CFURL, mediaBox: &box, [kCGPDFContextTitle: "Отчёт"] as CFDictionary)!
        for _ in 0..<3 {
            context.beginPDFPage(nil)
            context.fill(CGRect(x: 20, y: 20, width: 50, height: 50))
            context.endPDFPage()
        }
        context.closePDF()
        let (format, document) = try await Self.open(try Data(contentsOf: url), name: "p.pdf")
        #expect(format == .pdf)
        #expect(document.metadata.title == "Отчёт")
        #expect(document.spine.count == 3)
        #expect(document.layout.isFixed)
        #expect((document as? PDFBookDocument)?.coverData != nil)
    }

    @Test("Импорт в библиотеку: TXT получает название из имени файла")
    func libraryImport() async throws {
        let store = LibraryStore(root: Self.root.appendingPathComponent("lib-\(UUID().uuidString)"))
        let url = Self.root.appendingPathComponent("Мой рассказ.txt")
        try Data("Короткий рассказ.\nВторая строка.".utf8).write(to: url)
        guard case .imported(let record) = try await store.importBook(from: url) else {
            Issue.record("не импортировался")
            return
        }
        #expect(record.format == .txt)
        #expect(record.title == "Мой рассказ")
        #expect(try await store.open(record).spine.count == 1)
    }
}

extension DocumentNode {
    func containsInline(_ kind: InlineKind) -> Bool {
        switch self {
        case .inline(let inner, let children):
            if case .strong = kind, case .strong = inner { return true }
            if case .emphasis = kind, case .emphasis = inner { return true }
            return children.contains { $0.containsInline(kind) }
        case .block(_, _, let children): return children.contains { $0.containsInline(kind) }
        default: return false
        }
    }
}
