import Foundation
import MBookDomain
import Testing
@testable import MBookFormats

/// MOBI и AZW3: сжатие HUFF/CDIC и сборка KF8 из скелетов и фрагментов.
/// Файлы собираются здесь же, байт за байтом.
@Suite("MOBI и KF8", .serialized)
struct MOBITests {
    // MARK: - Байты

    static func u16(_ value: Int) -> [UInt8] { [UInt8(value >> 8 & 0xFF), UInt8(value & 0xFF)] }
    static func u32(_ value: Int) -> [UInt8] { (0..<4).map { UInt8(value >> (24 - $0 * 8) & 0xFF) } }
    static let null = 0xFFFF_FFFF

    /// Число переменной длины, как в индексах KF8: старший бит — у последнего байта.
    static func forwardInt(_ value: Int) -> [UInt8] {
        var bytes = [UInt8(value & 0x7F)]
        var rest = value >> 7
        while rest > 0 {
            bytes.insert(UInt8(rest & 0x7F), at: 0)
            rest >>= 7
        }
        bytes[bytes.count - 1] |= 0x80
        return bytes
    }

    static func palmDB(_ records: [[UInt8]]) -> Data {
        var header = [UInt8](repeating: 0, count: 78)
        header.replaceSubrange(60..<68, with: Array("BOOKMOBI".utf8))
        header.replaceSubrange(76..<78, with: u16(records.count))
        var offset = 78 + records.count * 8 + 2
        var table: [UInt8] = []
        for record in records {
            table += u32(offset) + u32(0)
            offset += record.count
        }
        return Data(header + table + [0, 0] + records.flatMap { $0 })
    }

    /// Запись 0: PalmDOC + MOBI (длина 0x108, как у KF8) + EXTH + полное название.
    static func record0(
        compression: Int, textLength: Int, textRecords: Int, version: Int,
        fields: [Int: Int] = [:], exth: [(type: Int, value: [UInt8])] = [], title: String = "Книга"
    ) -> [UInt8] {
        var record = [UInt8](repeating: 0, count: 16 + 0x108)
        func set(_ offset: Int, _ bytes: [UInt8]) { record.replaceSubrange(offset..<offset + bytes.count, with: bytes) }
        set(0, u16(compression))
        set(4, u32(textLength))
        set(8, u16(textRecords))
        set(10, u16(4096))
        set(16, Array("MOBI".utf8))
        set(20, u32(0x108))
        set(24, u32(2))
        set(28, u32(65001))
        set(0x24, u32(version))
        for offset in [0x6C, 0xC0, 0xF4, 0xF8, 0xFC] { set(offset, u32(null)) }
        for (offset, value) in fields { set(offset, u32(value)) }
        if !exth.isEmpty {
            set(0x80, u32(0x40))
            let entries = exth.flatMap { u32($0.type) + u32(8 + $0.value.count) + $0.value }
            record += Array("EXTH".utf8) + u32(12 + entries.count) + u32(exth.count) + entries
        }
        let titleBytes = Array(title.utf8)
        set(0x54, u32(record.count))
        set(0x58, u32(titleBytes.count))
        return record + titleBytes + [0, 0]
    }

    // MARK: - HUFF/CDIC

    /// Словарь: фразы 0…255 — сами байты, дальше — слова, сжатые тем же кодом
    /// (одно ссылается на другое — проверка рекурсии). Коды: индексы < 128 —
    /// один байт `0xFF - i` (конечные по dict1), остальные — два байта
    /// `0x7FFF - i`: первый байт < 0x80 не конечный, длину 16 даёт dict2.
    struct HuffEncoder {
        let words: [[UInt8]] = ["Глава ", "текст", "в тексте "].map { Array($0.utf8) }

        func code(_ index: Int) -> [UInt8] {
            index < 128 ? [UInt8(0xFF - index)] : MOBITests.u16(0x7FFF - index)
        }

        /// Жадно: самое длинное слово, иначе байт.
        func encode(_ text: [UInt8], words usable: Int? = nil) -> [UInt8] {
            let limit = usable ?? words.count
            var result: [UInt8] = []
            var position = 0
            while position < text.count {
                let match = (0..<limit)
                    .filter { text[position...].starts(with: words[$0]) }
                    .max { words[$0].count < words[$1].count }
                if let match {
                    result += code(256 + match)
                    position += words[match].count
                } else {
                    result += code(Int(text[position]))
                    position += 1
                }
            }
            return result
        }

        var huff: [UInt8] {
            var record = Array("HUFF".utf8) + MOBITests.u32(24) + MOBITests.u32(24) + MOBITests.u32(24 + 1024) + [UInt8](repeating: 0, count: 8)
            for byte in 0..<256 {
                record += MOBITests.u32(byte >= 0x80 ? 0xFF << 8 | 0x80 | 8 : 16)
            }
            for length in 1...32 {
                record += MOBITests.u32(0) + MOBITests.u32(length == 16 ? 0x7FFF : 0)
            }
            return record
        }

        /// Фразы по 128 на запись CDIC (bits = 7) — три записи.
        var cdics: [[UInt8]] {
            var phrases: [(bytes: [UInt8], literal: Bool)] = (0..<256).map { ([UInt8($0)], true) }
            // Слово 2 («в тексте ») сжато со ссылкой на слово 1 («текст»), тоже сжатое.
            for (index, word) in words.enumerated() { phrases.append((encode(word, words: index), false)) }
            return stride(from: 0, to: phrases.count, by: 128).map { start in
                let chunk = phrases[start..<min(start + 128, phrases.count)]
                var offsets: [UInt8] = []
                var body: [UInt8] = []
                for phrase in chunk {
                    offsets += MOBITests.u16(chunk.count * 2 + body.count)
                    body += MOBITests.u16(phrase.bytes.count | (phrase.literal ? 0x8000 : 0)) + phrase.bytes
                }
                return Array("CDIC".utf8) + MOBITests.u32(16) + MOBITests.u32(phrases.count) + MOBITests.u32(7) + offsets + body
            }
        }
    }

    @Test("HUFF/CDIC: словарь с рекурсивными фразами, несколько записей текста")
    func huffCDIC() async throws {
        let html = "<html><body><h1>Глава 1</h1><p>Это текст первой главы.</p><mbp:pagebreak/>"
            + "<h1>Глава 2</h1><p>В тексте второй главы тоже текст, и в тексте третьей.</p></body></html>"
        let bytes = Array(html.utf8)
        let encoder = HuffEncoder()
        #expect(encoder.encode(Array("в тексте ".utf8)) == encoder.code(258), "слова идут словарными фразами")
        // Две записи текста, у каждой хвост «многобайтный символ» (флаг 1) — один байт.
        let middle = bytes.firstIndex(of: UInt8(ascii: "<"))! + 60
        let records = [bytes[..<middle], bytes[middle...]].map { encoder.encode(Array($0)) + [0x00] }
        let cdics = encoder.cdics
        #expect(cdics.count == 3)
        var header = Self.record0(compression: 17480, textLength: bytes.count, textRecords: 2, version: 6,
                                  fields: [0x70: 3, 0x74: 1 + cdics.count], title: "Сжатая книга")
        header.replaceSubrange(0xF2..<0xF4, with: Self.u16(1))
        let data = Self.palmDB([header] + records + [encoder.huff] + cdics)

        let (format, document) = try await FormatsTests.open(data, name: "huff.mobi")
        #expect(format == .mobi)
        #expect(document.metadata.title == "Сжатая книга")
        #expect(document.spine.count == 2)
        #expect(document.toc.map(\.title) == ["Глава 1", "Глава 2"])
        let text = try await FormatsTests.text(document)
        #expect(text.contains("Это текст первой главы."))
        #expect(text.contains("В тексте второй главы тоже текст, и в тексте третьей."))
    }

    @Test("HUFF/CDIC: битый словарь — понятная ошибка, а не пустая книга")
    func huffBroken() {
        let header = Self.record0(compression: 17480, textLength: 10, textRecords: 1, version: 6, fields: [0x70: 2, 0x74: 2])
        let data = Self.palmDB([header, [1, 2, 3], Array("NOTHUFF!".utf8), []])
        #expect(throws: BookError.self) { try MOBIDocument.open(data: data, name: "x.mobi") }
    }

    // MARK: - KF8

    /// Индекс KF8: главная запись (TAGX), запись с элементами (IDXT) и CNCX.
    /// Маски тегов — по одному биту: значит, одна группа значений.
    static func index(
        tags: [(tag: UInt8, values: UInt8)], entries: [(name: String, tags: [UInt8: [Int]])], cncx: [UInt8]? = nil
    ) -> [[UInt8]] {
        func header() -> [UInt8] {
            var record = [UInt8](repeating: 0, count: 0xC0)
            record.replaceSubrange(0..<4, with: Array("INDX".utf8))
            record.replaceSubrange(4..<8, with: u32(0xC0))
            return record
        }
        var main = header()
        main.replaceSubrange(24..<28, with: u32(1))
        main.replaceSubrange(28..<32, with: u32(65001))
        main.replaceSubrange(52..<56, with: u32(cncx == nil ? 0 : 1))
        main.replaceSubrange(180..<184, with: u32(0xC0))
        let masks = tags.indices.map { UInt8(1 << $0) }
        main += Array("TAGX".utf8) + u32(12 + 4 * (tags.count + 1)) + u32(1)
        main += zip(tags, masks).flatMap { [$0.tag, $0.values, $1, 0] } + [0, 0, 0, 1]

        var data = header()
        var starts: [Int] = []
        for entry in entries {
            starts.append(data.count)
            data += [UInt8(entry.name.utf8.count)] + Array(entry.name.utf8)
            data.append(zip(tags, masks).reduce(0) { entry.tags[$1.0.tag] == nil ? $0 : $0 | $1.1 })
            for tag in tags { data += (entry.tags[tag.tag] ?? []).flatMap(forwardInt) }
        }
        data.replaceSubrange(20..<24, with: u32(data.count))
        data.replaceSubrange(24..<28, with: u32(entries.count))
        data += Array("IDXT".utf8) + starts.flatMap(u16)
        return [main, data] + (cncx.map { [$0] } ?? [])
    }

    /// Строки CNCX: смещение каждой — её адрес в записи.
    static func cncx(_ labels: [String]) -> (record: [UInt8], offsets: [Int]) {
        var record: [UInt8] = []
        var offsets: [Int] = []
        for label in labels {
            offsets.append(record.count)
            record += forwardInt(label.utf8.count) + Array(label.utf8)
        }
        return (record, offsets)
    }

    /// Книга KF8 из трёх файлов: первый из двух фрагментов, во втором — ссылка
    /// `kindle:pos` на третий и якорь для подраздела оглавления.
    /// Индексы записей — от записи заголовка KF8 (`base`).
    static func kf8Records(brokenSkeleton: Bool = false) -> [[UInt8]] {
        let skeleton = Array("<html><head><title>t</title></head><body aid=\"0\"></body></html>".utf8)
        let bodyEnd = String(decoding: skeleton, as: UTF8.self).utf8.count - "</body></html>".utf8.count
        let second = "<h1>Глава 2</h1><p>Вторая. <a href=\"kindle:pos:fid:0003:off:0000000000\">Дальше</a></p><p id=\"s21\">Раздел два-один.</p>"
        let files: [[String]] = [
            ["<h1>Глава 1</h1>", "<p>Первая глава.</p>"],
            [second],
            ["<div id=\"c3\"><h1>Глава 3</h1><p>Третья.</p></div>"],
        ]
        var raw: [UInt8] = []
        var skeletons: [(name: String, tags: [UInt8: [Int]])] = []
        var fragments: [(name: String, tags: [UInt8: [Int]])] = []
        for (number, file) in files.enumerated() {
            let start = raw.count
            raw += skeleton
            skeletons.append((String(format: "SKEL%010d", number), [1: [file.count], 6: [start, skeleton.count]]))
            var insert = start + bodyEnd
            for fragment in file {
                let bytes = Array(fragment.utf8)
                fragments.append((String(format: "%010d", insert), [3: [number], 4: [fragments.count], 6: [raw.count - start, bytes.count]]))
                raw += bytes
                insert += bytes.count
            }
        }
        let css = Array("p { margin: 0 }".utf8)
        let section = second.utf8.count - second.components(separatedBy: "<p id=").last!.utf8.count - "<p id=".utf8.count
        let labels = cncx(["Глава 1", "Глава 2", "Раздел 2.1", "Глава 3"])
        let ncx: [(name: String, tags: [UInt8: [Int]])] = [
            ("0", [3: [labels.offsets[0]], 4: [0], 6: [0, 0]]),
            ("1", [3: [labels.offsets[1]], 4: [0], 6: [2, 0]]),
            ("2", [3: [labels.offsets[2]], 4: [1], 6: [2, section]]),
            ("3", [3: [labels.offsets[3]], 4: [0], 6: [3, 0]]),
        ]
        let text = raw + css
        let fdst = Array("FDST".utf8) + u32(12) + u32(2) + u32(0) + u32(raw.count) + u32(raw.count) + u32(text.count)
        // Записи: 0 — заголовок, 1 — текст, 2–3 — SKEL, 4–5 — FRAG, 6–8 — NCX, 9 — FDST.
        let header = record0(compression: 1, textLength: text.count, textRecords: 1, version: 8, fields: [
            0xFC: brokenSkeleton ? 9 : 2, 0xF8: 4, 0xF4: 6, 0xC0: 9,
        ])
        return [header, text]
            + index(tags: [(1, 1), (6, 2)], entries: skeletons)
            + index(tags: [(3, 1), (4, 1), (6, 2)], entries: fragments)
            + index(tags: [(3, 1), (4, 1), (6, 2)], entries: ncx, cncx: labels.record)
            + [fdst]
    }

    static func links(_ node: DocumentNode) -> [LinkTarget] {
        switch node {
        case .inline(.link(let target), let children): return [target] + children.flatMap(links)
        case .block(_, _, let children), .inline(_, let children): return children.flatMap(links)
        default: return []
        }
    }

    @Test("KF8: фрагменты по местам, файлы — главы, оглавление из NCX, ссылки kindle:pos")
    func kf8() async throws {
        let (format, document) = try await FormatsTests.open(Self.palmDB(Self.kf8Records()), name: "book.azw3")
        #expect(format == .mobi)
        #expect(document.spine.count == 3)
        var texts: [String] = []
        for item in document.spine { texts.append(try await document.content(of: item).plainText) }
        #expect(texts[0].contains("Глава 1") && texts[0].contains("Первая глава."))
        #expect(texts[0].range(of: "Глава 1")!.lowerBound < texts[0].range(of: "Первая глава.")!.lowerBound)
        #expect(texts[1].contains("Раздел два-один."))
        #expect(texts[2].contains("Третья."))
        #expect(!texts.joined().contains("margin"), "CSS из второго потока в текст не попадает")

        #expect(document.toc.map(\.title) == ["Глава 1", "Глава 2", "Глава 3"])
        #expect(document.toc.map(\.spineIndex) == [0, 1, 2])
        #expect(document.toc[1].children.map(\.title) == ["Раздел 2.1"])
        #expect(document.toc[1].children.first?.anchor == "s21")
        #expect(document.toc[2].anchor == "c3")

        let links = Self.links(try await document.content(of: document.spine[1]))
        #expect(links == [.internalAnchor("part0002.html#c3")])
        #expect(document.resolveLink("part0002.html#c3") == LinkLocation(spineIndex: 2, anchor: "c3"))
    }

    /// «Двойной» файл: старая часть, BOUNDARY, затем KF8; EXTH 121 — запись заголовка KF8.
    static func joint(brokenSkeleton: Bool) -> Data {
        let old = Array("<html><body><h1>Старая часть</h1><p>Текст MOBI 6.</p></body></html>".utf8)
        let kf8 = kf8Records(brokenSkeleton: brokenSkeleton)
        let header = record0(compression: 1, textLength: old.count, textRecords: 1, version: 6,
                             exth: [(121, u32(3))], title: "Двойная")
        return palmDB([header, old, Array("BOUNDARY".utf8)] + kf8)
    }

    @Test("Двойной файл: берём KF8, а если она не собирается — старую часть")
    func joint() async throws {
        let document = try MOBIDocument.open(data: Self.joint(brokenSkeleton: false), name: "j.azw3")
        #expect(document.metadata.title == "Двойная")
        #expect(document.spine.count == 3)
        #expect(try await FormatsTests.text(document).contains("Третья."))

        let fallback = try MOBIDocument.open(data: Self.joint(brokenSkeleton: true), name: "j.azw3")
        let text = try await FormatsTests.text(fallback)
        #expect(text.contains("Текст MOBI 6."))
        #expect(!text.contains("Третья."))
    }
}
