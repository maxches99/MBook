import Foundation
import MBookDomain
import Testing
@testable import MBookFormats
@testable import MBookLibrary

/// Старый Word: составной файл и документ собираем прямо в тесте — крошечным
/// писателем CFB и Word 97 (только то, что читает разборщик).
@Suite("Старый Word (DOC)")
struct DOCTests {
    // MARK: - Писатель CFB

    /// Составной файл версии 3 (сектор 512): потоки меньше 4096 байт — в мини-потоке.
    static func compoundFile(_ streams: [(name: String, data: [UInt8])]) -> Data {
        let sectorSize = 512, miniSize = 64
        var sectors: [[UInt8]] = []
        var fat: [UInt32] = []
        let end: UInt32 = 0xFFFF_FFFE, free: UInt32 = 0xFFFF_FFFF

        func chain(_ data: [UInt8], unit: Int, into store: inout [[UInt8]], table: inout [UInt32]) -> UInt32 {
            guard !data.isEmpty else { return end }
            let first = store.count
            for start in stride(from: 0, to: data.count, by: unit) {
                var chunk = Array(data[start..<min(start + unit, data.count)])
                chunk += [UInt8](repeating: 0, count: unit - chunk.count)
                store.append(chunk)
                table.append(UInt32(store.count))
            }
            table[table.count - 1] = end
            return UInt32(first)
        }

        var miniSectors: [[UInt8]] = []
        var miniFAT: [UInt32] = []
        var starts: [UInt32] = []
        for stream in streams {
            if stream.data.count < 4096 {
                starts.append(chain(stream.data, unit: miniSize, into: &miniSectors, table: &miniFAT))
            } else {
                starts.append(chain(stream.data, unit: sectorSize, into: &sectors, table: &fat))
            }
        }
        let miniStream = miniSectors.flatMap { $0 }
        let miniStart = chain(miniStream, unit: sectorSize, into: &sectors, table: &fat)
        let miniFATStart = chain(miniFAT.flatMap(Self.le32), unit: sectorSize, into: &sectors, table: &fat)
        let miniFATCount = (miniFAT.count * 4 + sectorSize - 1) / sectorSize

        func entry(_ name: String, type: UInt8, child: UInt32, right: UInt32, start: UInt32, size: Int) -> [UInt8] {
            var bytes = [UInt8](repeating: 0, count: 128)
            let units = Array(name.utf16)
            for (index, unit) in units.enumerated() { bytes[index * 2] = UInt8(unit & 0xFF); bytes[index * 2 + 1] = UInt8(unit >> 8) }
            bytes.replaceSubrange(0x40..<0x42, with: le16((units.count + 1) * 2))
            bytes[0x42] = type
            bytes[0x43] = 1
            bytes.replaceSubrange(0x44..<0x48, with: le32(free))
            bytes.replaceSubrange(0x48..<0x4C, with: le32(right))
            bytes.replaceSubrange(0x4C..<0x50, with: le32(child))
            bytes.replaceSubrange(0x74..<0x78, with: le32(start))
            bytes.replaceSubrange(0x78..<0x7C, with: le32(UInt32(size)))
            return bytes
        }
        // Дерево каталога — вырожденное: все потоки цепочкой правых соседей.
        var directory = entry("Root Entry", type: 5, child: streams.isEmpty ? free : 1, right: free, start: miniStart, size: miniStream.count)
        for (index, stream) in streams.enumerated() {
            let right = index + 1 < streams.count ? UInt32(index + 2) : free
            directory += entry(stream.name, type: 2, child: free, right: right, start: starts[index], size: stream.data.count)
        }
        let directoryStart = chain(directory, unit: sectorSize, into: &sectors, table: &fat)

        // Секторы самой FAT — в конец; помечаем их FATSECT.
        var fatCount = 1
        while (sectors.count + fatCount) > fatCount * (sectorSize / 4) { fatCount += 1 }
        let fatStart = sectors.count
        for _ in 0..<fatCount { fat.append(0xFFFF_FFFD) }
        fat += [UInt32](repeating: free, count: fatCount * (sectorSize / 4) - fat.count)
        for index in 0..<fatCount {
            sectors.append(fat[(index * 128)..<((index + 1) * 128)].flatMap(Self.le32))
        }

        var header = [UInt8](repeating: 0, count: 512)
        header.replaceSubrange(0..<8, with: CompoundFile.signature)
        header.replaceSubrange(0x18..<0x1A, with: le16(0x3E))
        header.replaceSubrange(0x1A..<0x1C, with: le16(3))
        header.replaceSubrange(0x1C..<0x1E, with: le16(0xFFFE))
        header.replaceSubrange(0x1E..<0x20, with: le16(9))
        header.replaceSubrange(0x20..<0x22, with: le16(6))
        header.replaceSubrange(0x2C..<0x30, with: le32(UInt32(fatCount)))
        header.replaceSubrange(0x30..<0x34, with: le32(directoryStart))
        header.replaceSubrange(0x38..<0x3C, with: le32(4096))
        header.replaceSubrange(0x3C..<0x40, with: le32(miniFATStart))
        header.replaceSubrange(0x40..<0x44, with: le32(UInt32(miniFATCount)))
        header.replaceSubrange(0x44..<0x48, with: le32(end))
        for index in 0..<109 {
            header.replaceSubrange((0x4C + index * 4)..<(0x50 + index * 4), with: le32(index < fatCount ? UInt32(fatStart + index) : free))
        }
        return Data(header + sectors.flatMap { $0 })
    }

    static func le16(_ value: Int) -> [UInt8] { [UInt8(value & 0xFF), UInt8((value >> 8) & 0xFF)] }
    static func le32(_ value: UInt32) -> [UInt8] { (0..<4).map { UInt8((value >> ($0 * 8)) & 0xFF) } }

    // MARK: - Писатель Word 97

    /// Абзац: куски текста (сжатые cp1252 или UTF-16), стиль, свойства и жирные места.
    struct Paragraph {
        var text: String
        var compressed = false
        var istd = 0
        var grpprl: [UInt8] = []
        /// Диапазоны знаков (в UTF-16 внутри абзаца), набранные жирным.
        var bold: [Range<Int>] = []
    }

    struct Style {
        var sti: Int
        var name: String
        var outline: Int?
    }

    static let styles = [
        Style(sti: 0, name: "Normal"),
        Style(sti: 1, name: "heading 1"),
        Style(sti: 4094, name: "Заголовок 2"),
        Style(sti: 4094, name: "Мой стиль", outline: 2),
    ]

    static let inTable: [UInt8] = [0x16, 0x24, 1]
    static let rowEnd: [UInt8] = [0x16, 0x24, 1, 0x17, 0x24, 1]

    /// Документ: абзацы основного текста и сносок; каждый абзац — свой кусок.
    static func word(
        _ main: [Paragraph], footnotes: [Paragraph] = [], footnoteAt: [Int] = [],
        nFib: Int = 0xC1, flags: Int = 0x0200, title: String? = nil, author: String? = nil
    ) -> Data {
        var stream = [UInt8](repeating: 0, count: 1024)
        var table: [UInt8] = []
        var cps: [Int] = [0]
        var pieces: [(fc: Int, compressed: Bool)] = []
        var paragraphFCs: [(start: Int, end: Int, istd: Int, grpprl: [UInt8])] = []
        var boldFCs: [Range<Int>] = []
        let cp1252 = String.Encoding.windowsCP1252

        for paragraph in main + footnotes {
            let start = stream.count
            let units = Array(paragraph.text.utf16)
            if paragraph.compressed {
                stream += [UInt8](paragraph.text.data(using: cp1252)!)
            } else {
                for unit in units { stream += le16(Int(unit)) }
            }
            let width = paragraph.compressed ? 1 : 2
            pieces.append((start, paragraph.compressed))
            cps.append(cps.last! + units.count)
            paragraphFCs.append((start, stream.count, paragraph.istd, paragraph.grpprl))
            for range in paragraph.bold { boldFCs.append((start + range.lowerBound * width)..<(start + range.upperBound * width)) }
        }
        let ccpText = main.reduce(0) { $0 + $1.text.utf16.count }
        let ccpFtn = footnotes.reduce(0) { $0 + $1.text.utf16.count }
        let textEnd = stream.count

        // FKP абзацев.
        func page() {
            if stream.count % 512 != 0 { stream += [UInt8](repeating: 0, count: 512 - stream.count % 512) }
        }
        page()
        let papxPage = stream.count / 512
        var fkp = [UInt8](repeating: 0, count: 512)
        let crun = paragraphFCs.count
        var tail = 511
        for (index, run) in paragraphFCs.enumerated() {
            fkp.replaceSubrange((index * 4)..<(index * 4 + 4), with: le32(UInt32(run.start)))
            var body = le16(run.istd) + run.grpprl
            let prefix: [UInt8] = body.count % 2 == 1 ? [UInt8((body.count + 1) / 2)] : [0, UInt8(body.count / 2)]
            body = prefix + body
            tail -= body.count
            tail -= tail % 2
            fkp.replaceSubrange(tail..<(tail + body.count), with: body)
            fkp[(crun + 1) * 4 + index * 13] = UInt8(tail / 2)
        }
        fkp.replaceSubrange((crun * 4)..<(crun * 4 + 4), with: le32(UInt32(textEnd)))
        fkp[511] = UInt8(crun)
        stream += fkp

        // FKP знаков: прогоны «обычный / жирный» по всему тексту.
        let chpxPage = stream.count / 512
        var bounds = Set([1024, textEnd])
        for range in boldFCs { bounds.insert(range.lowerBound); bounds.insert(range.upperBound) }
        let edges = bounds.sorted()
        var chp = [UInt8](repeating: 0, count: 512)
        let chRuns = edges.count - 1
        let boldOffset = 500
        chp.replaceSubrange(boldOffset..<(boldOffset + 4), with: [3, 0x35, 0x08, 1])
        for index in 0..<edges.count { chp.replaceSubrange((index * 4)..<(index * 4 + 4), with: le32(UInt32(edges[index]))) }
        for index in 0..<chRuns where boldFCs.contains(where: { $0.lowerBound == edges[index] }) {
            chp[(chRuns + 1) * 4 + index] = UInt8(boldOffset / 2)
        }
        chp[511] = UInt8(chRuns)
        stream += chp
        if stream.count < 4200 { stream += [UInt8](repeating: 0, count: 4200 - stream.count) } // пусть идёт через обычную FAT

        // Таблица: STSH, CLX, PlcBte, сноски.
        func put(_ index: Int, _ bytes: [UInt8]) {
            let offset = 154 + index * 8
            stream.replaceSubrange(offset..<(offset + 8), with: le32(UInt32(table.count)) + le32(UInt32(bytes.count)))
            table += bytes
        }
        var stsh: [UInt8] = le16(18) + le16(styles.count) + le16(10) + [UInt8](repeating: 0, count: 14)
        for (istd, style) in styles.enumerated() {
            var std: [UInt8] = le16(style.sti) + le16(1 | (0x0FFF << 4)) + le16((style.outline == nil ? 0 : 2) | (istd << 4)) + le16(0) + le16(0)
            std += le16(style.name.utf16.count)
            for unit in style.name.utf16 { std += le16(Int(unit)) }
            std += le16(0)
            if let outline = style.outline {
                let papx = le16(istd) + [0x40, 0x26, UInt8(outline)]
                std += le16(papx.count) + papx + [0] + le16(0)
            }
            stsh += le16(std.count) + std
        }
        put(1, stsh)
        if !footnotes.isEmpty {
            var refs: [UInt8] = []
            for cp in footnoteAt { refs += le32(UInt32(cp)) }
            refs += le32(UInt32(ccpText))
            for _ in footnoteAt { refs += le16(1) }
            put(2, refs)
            var texts: [UInt8] = []
            var position = 0
            for note in footnotes {
                texts += le32(UInt32(position))
                position += note.text.utf16.count
            }
            texts += le32(UInt32(position)) + le32(UInt32(position + 1))
            put(3, texts)
        }
        var plc: [UInt8] = []
        for cp in cps { plc += le32(UInt32(cp)) }
        for piece in pieces {
            let raw = piece.compressed ? UInt32(piece.fc * 2) | 0x4000_0000 : UInt32(piece.fc)
            plc += [0, 0] + le32(raw) + [0, 0]
        }
        put(33, [0x02] + le32(UInt32(plc.count)) + plc)
        put(13, le32(1024) + le32(UInt32(textEnd)) + le32(UInt32(papxPage)))
        put(12, le32(1024) + le32(UInt32(textEnd)) + le32(UInt32(chpxPage)))

        stream.replaceSubrange(0..<2, with: le16(0xA5EC))
        stream.replaceSubrange(2..<4, with: le16(nFib))
        stream.replaceSubrange(0x0A..<0x0C, with: le16(flags))
        stream.replaceSubrange(0x4C..<0x50, with: le32(UInt32(ccpText)))
        stream.replaceSubrange(0x50..<0x54, with: le32(UInt32(ccpFtn)))

        var files: [(String, [UInt8])] = [("WordDocument", stream), (flags & 0x0200 != 0 ? "1Table" : "0Table", table)]
        if title != nil || author != nil { files.append(("\u{5}SummaryInformation", summary(title: title, author: author))) }
        return compoundFile(files)
    }

    /// Сводка OLE: строки в cp1251 — как у русского Word.
    static func summary(title: String?, author: String?) -> [UInt8] {
        let cp1251 = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.windowsCyrillic.rawValue)))
        var properties: [(UInt32, [UInt8])] = [(1, le32(2) + le16(1251) + [0, 0])]
        for (id, value) in [(UInt32(2), title), (4, author)] {
            guard let value else { continue }
            let bytes = [UInt8](value.data(using: cp1251)!) + [0]
            var body = le32(30) + le32(UInt32(bytes.count)) + bytes
            body += [UInt8](repeating: 0, count: (4 - body.count % 4) % 4)
            properties.append((id, body))
        }
        var section: [UInt8] = []
        var offset = 8 + properties.count * 8
        var index: [UInt8] = []
        for (id, body) in properties {
            index += le32(id) + le32(UInt32(offset))
            offset += body.count
        }
        section = le32(UInt32(offset)) + le32(UInt32(properties.count)) + index + properties.flatMap(\.1)
        var header = le16(0xFFFE) + le16(0) + le32(0) + [UInt8](repeating: 0, count: 16) + le32(1)
        header += [UInt8](repeating: 0x11, count: 16) + le32(48)
        return header + section
    }

    static func open(_ data: Data, name: String = "Документ.doc") async throws -> (BookFormat, any BookDocument) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        let format = try BookFormatDetector.detect(url: url, data: data)
        return (format, try await BookOpener.open(data: data, format: format, name: name).0)
    }

    static func text(_ document: any BookDocument) async throws -> String {
        var parts: [String] = []
        for item in document.spine { parts.append(try await document.content(of: item).plainText) }
        return parts.joined(separator: "\n")
    }

    static func sample() -> Data {
        let link = "\u{13}HYPERLINK \"https://example.org\"\u{14}ссылка\u{15}"
        let main = [
                Paragraph(text: "Глава 1\r", istd: 1),
                Paragraph(text: "Caf\u{E9} \u{2013} \u{201C}na\u{EF}ve\u{201D}\r", compressed: true),
                Paragraph(text: "Привет, мир!\r", bold: [8..<11]),
                Paragraph(text: "Вот \(link) в тексте.\r"),
                Paragraph(text: "Раздел\r", istd: 2),
                Paragraph(text: "По уровню структуры\r", istd: 3),
                Paragraph(text: "A1\u{7}", grpprl: inTable),
                Paragraph(text: "Б1\u{7}", grpprl: inTable),
                Paragraph(text: "\u{7}", grpprl: rowEnd),
                Paragraph(text: "Глава 2\r", istd: 1),
                Paragraph(text: "Текст со сноской\u{2}.\r"),
        ]
        let mark = main.dropLast().reduce(0) { $0 + $1.text.utf16.count } + "Текст со сноской".utf16.count
        return word(
            main,
            footnotes: [Paragraph(text: "\u{2} Примечание к тексту.\r"), Paragraph(text: "\r")],
            footnoteAt: [mark],
            title: "Повесть о Word", author: "Иван Петров"
        )
    }

    // MARK: - Тесты

    @Test("Составной файл: потоки из мини-потока и из обычной FAT")
    func compound() throws {
        let big = (0..<5000).map { UInt8($0 % 251) }
        let data = Self.compoundFile([("Small", [1, 2, 3]), ("Big", big)])
        let file = try CompoundFile(data: data)
        #expect(try file.stream("Small") == [1, 2, 3])
        #expect(try file.stream("Big") == big)
        #expect(!file.contains("WordDocument"))
    }

    @Test("DOC: главы по стилям, кодировки, жирный, поля, таблица, сноска, сводка")
    func document() async throws {
        let data = Self.sample()
        let (format, document) = try await Self.open(data)
        #expect(format == .doc)
        #expect(document.metadata.title == "Повесть о Word")
        #expect(document.metadata.authors == ["Иван Петров"])
        #expect(document.metadata.language == "ru")
        #expect(document.toc.map(\.title) == ["Глава 1", "Глава 2"])

        let first = try await document.content(of: document.spine[0])
        let text = first.plainText
        #expect(text.contains("Café – “naïve”"))
        #expect(text.contains("Привет, мир!"))
        #expect(text.contains("Вот ссылка в тексте."))
        #expect(!text.contains("HYPERLINK"))
        #expect(first.containsInline(.strong))
        #expect(first.headingLevels == [1, 2, 3])
        #expect(first.contains { if case .block(.table, _, let rows) = $0 { return rows.count == 1 } else { return false } })

        let second = try await document.content(of: document.spine[1])
        #expect(second.contains { if case .inline(.footnote(id: "note-1"), _) = $0 { return true } else { return false } })
        #expect(document.footnotes["note-1"]?.plainText.contains("Примечание к тексту.") == true)
    }

    @Test("DOC: зашифрованный и Word 6/95 — понятная ошибка")
    func refusals() async throws {
        let paragraphs = [Paragraph(text: "Секрет\r")]
        do {
            _ = try await Self.open(Self.word(paragraphs, flags: 0x0300))
            Issue.record("зашифрованный открылся")
        } catch let error as BookError {
            #expect(error.localizedDescription.contains("паролем"))
        }
        do {
            _ = try await Self.open(Self.word(paragraphs, nFib: 0x68))
            Issue.record("Word 95 открылся")
        } catch let error as BookError {
            #expect(error.localizedDescription.contains("слишком старый"))
        }
    }

    @Test("Составной файл без WordDocument не принимается за Word")
    func notWord() throws {
        let data = Self.compoundFile([("Workbook", [1, 2, 3])])
        #expect(!DOCDocument.isWordDocument(data))
        #expect(throws: BookError.self) { _ = try BookFormatDetector.detect(url: URL(fileURLWithPath: "/tmp/table.xls"), data: data) }
        #expect(throws: BookError.self) { _ = try DOCDocument.open(data: data, name: "a.doc") }
        // «.doc», сохранённый как HTML или RTF, — в свой разбор.
        let doc = URL(fileURLWithPath: "/tmp/page.doc")
        #expect(try BookFormatDetector.detect(url: doc, data: Data("<html><body>Текст</body></html>".utf8)) == .html)
        #expect(try BookFormatDetector.detect(url: doc, data: Data("{\\rtf1 Текст}".utf8)) == .rtf)
    }

    /// Честный образец: .doc пишет системный textutil (Cocoa). Стилей заголовков
    /// он не ставит — заголовки узнаются по кеглю.
    @Test("DOC из textutil: текст, кириллица, заголовки по кеглю, таблица")
    func textutil() async throws {
        let tool = URL(fileURLWithPath: "/usr/bin/textutil")
        guard FileManager.default.isExecutableFile(atPath: tool.path) else { return }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("doc-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let html = """
        <html><head><meta charset="utf-8"><meta name="author" content="Анна Каренина"></head><body>
        <h1>Первая глава</h1><p>Абзац с <b>жирным</b> и <i>курсивом</i>. Café.</p><p>Второй абзац.</p>
        <h1>Вторая глава</h1><p>Ещё текст.</p><table><tr><td>А1</td><td>Б1</td></tr></table>
        </body></html>
        """
        let source = folder.appendingPathComponent("source.html")
        try Data(html.utf8).write(to: source)
        let output = folder.appendingPathComponent("sample.doc")
        let process = Process()
        process.executableURL = tool
        process.arguments = ["-convert", "doc", source.path, "-output", output.path]
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return }

        let (format, document) = try await Self.open(try Data(contentsOf: output), name: "sample.doc")
        #expect(format == .doc)
        #expect(document.metadata.authors == ["Анна Каренина"])
        #expect(document.toc.map(\.title) == ["Первая глава", "Вторая глава"])
        let text = try await Self.text(document)
        #expect(text.contains("Абзац с жирным и курсивом. Café."))
        #expect(text.contains("А1"))
        let first = try await document.content(of: document.spine[0])
        #expect(first.containsInline(.strong))
        #expect(first.containsInline(.emphasis))
    }
}

private extension DocumentNode {
    func contains(_ predicate: (DocumentNode) -> Bool) -> Bool {
        if predicate(self) { return true }
        switch self {
        case .block(_, _, let children), .inline(_, let children): return children.contains { $0.contains(predicate) }
        default: return false
        }
    }

    var headingLevels: [Int] {
        switch self {
        case .block(.heading(let level), _, _): [level]
        case .block(_, _, let children): children.flatMap(\.headingLevels)
        default: []
        }
    }
}
