import AppKit
import CLibArchive
import CoreGraphics
import Foundation
import MBookDomain
import Testing
@testable import MBookFormats
@testable import MBookLibrary

/// Образцы архивов собираются прямо в тесте: tar и RAR — руками по спецификации
/// (RAR писать libarchive не умеет, утилиты `rar` в системе нет; файлы в образцах
/// лежат без сжатия — «store»), 7z — записью libarchive, ZIP — системным `zip`.
enum ArchiveSamples {
    static func png(width: Int = 20, height: Int = 30, gray: CGFloat = 0.5) -> Data {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(gray: gray, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return NSBitmapImageRep(cgImage: context.makeImage()!).representation(using: .png, properties: [:])!
    }

    static func crc32<S: Sequence>(_ bytes: S) -> UInt32 where S.Element == UInt8 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in bytes {
            crc ^= UInt32(byte)
            for _ in 0..<8 { crc = crc & 1 == 1 ? (crc >> 1) ^ 0xEDB8_8320 : crc >> 1 }
        }
        return ~crc
    }

    static func le16(_ value: Int) -> [UInt8] { [UInt8(value & 0xFF), UInt8(value >> 8 & 0xFF)] }
    static func le32(_ value: UInt32) -> [UInt8] { (0..<4).map { UInt8(value >> (8 * $0) & 0xFF) } }

    /// POSIX tar (ustar): заголовок в 512 байт на файл, данные кратно 512, в конце два нулевых блока.
    static func tar(_ files: [(String, Data)]) -> Data {
        var out: [UInt8] = []
        for (name, data) in files {
            var header = [UInt8](repeating: 0, count: 512)
            func put(_ text: String, at offset: Int) { for (i, byte) in text.utf8.enumerated() { header[offset + i] = byte } }
            put(name, at: 0)
            put("0000644", at: 100)
            put("0000000", at: 108)
            put("0000000", at: 116)
            put(String(format: "%011o", data.count), at: 124)
            put(String(format: "%011o", 1_700_000_000), at: 136)
            put("        ", at: 148)
            put("0", at: 156)
            put("ustar", at: 257)
            put("00", at: 263)
            let sum = header.reduce(0) { $0 + Int($1) }
            put(String(format: "%06o", sum), at: 148)
            header[154] = 0
            out += header + [UInt8](data)
            out += [UInt8](repeating: 0, count: (512 - data.count % 512) % 512)
        }
        return Data(out + [UInt8](repeating: 0, count: 1024))
    }

    /// RAR 4: метка, заголовок архива, по заголовку на файл (метод 0x30 — без сжатия), конец архива.
    /// CRC заголовка — младшие 16 бит CRC32 от байтов после поля CRC.
    static func rar4(_ files: [(String, Data)]) -> Data {
        func block(_ body: [UInt8]) -> [UInt8] { le16(Int(crc32(body) & 0xFFFF)) + body }
        var out: [UInt8] = [0x52, 0x61, 0x72, 0x21, 0x1A, 0x07, 0x00]
        out += block([0x73] + le16(0) + le16(13) + [0, 0, 0, 0, 0, 0])
        for (name, data) in files {
            let nameBytes = [UInt8](name.utf8)
            var body: [UInt8] = [0x74] + le16(0x8000) + le16(32 + nameBytes.count)
            body += le32(UInt32(data.count)) + le32(UInt32(data.count)) // упаковано, распаковано
            body += [2] // Windows
            body += le32(crc32(data))
            body += le32(0x5821_0000) // 2024-01-01 в DOS-времени
            body += [20, 0x30] // версия 2.0, «store»
            body += le16(nameBytes.count) + le32(0x20) + nameBytes
            out += block(body) + [UInt8](data)
        }
        return Data(out + [0xC4, 0x3D, 0x7B, 0x00, 0x40, 0x07, 0x00])
    }

    /// RAR 5: числа — vint, CRC32 заголовка — от поля размера до конца заголовка.
    static func rar5(_ files: [(String, Data)]) -> Data {
        func vint(_ value: Int) -> [UInt8] {
            var value = value
            var out: [UInt8] = []
            repeat {
                var byte = UInt8(value & 0x7F)
                value >>= 7
                if value > 0 { byte |= 0x80 }
                out.append(byte)
            } while value > 0
            return out
        }
        func header(_ body: [UInt8]) -> [UInt8] {
            let sized = vint(body.count) + body
            return le32(crc32(sized)) + sized
        }
        var out: [UInt8] = [0x52, 0x61, 0x72, 0x21, 0x1A, 0x07, 0x01, 0x00]
        out += header(vint(1) + vint(0) + vint(0)) // главный заголовок
        for (name, data) in files {
            let nameBytes = [UInt8](name.utf8)
            var body = vint(2) + vint(0x02) + vint(data.count) // файл, есть данные, их размер
            body += vint(0x04) + vint(data.count) + vint(0x20) // есть CRC32; размер; атрибуты
            body += le32(crc32(data))
            body += vint(0) + vint(0) // версия 0, метод 0 — без сжатия; Windows
            body += vint(nameBytes.count) + nameBytes
            out += header(body) + [UInt8](data)
        }
        out += header(vint(5) + vint(0) + vint(0))
        return Data(out)
    }

    /// 7z пишет сам libarchive.
    static func sevenZip(_ files: [(String, Data)]) throws -> Data {
        let archive = archive_write_new()!
        defer { archive_write_free(archive) }
        #expect(archive_write_set_format_7zip(archive) == ARCHIVE_OK)
        var buffer = [UInt8](repeating: 0, count: files.reduce(64 * 1024) { $0 + $1.1.count * 2 })
        var used = 0
        try buffer.withUnsafeMutableBytes { raw in
            guard archive_write_open_memory(archive, raw.baseAddress, raw.count, &used) == ARCHIVE_OK else {
                throw BookError.corrupted("7z не открылся на запись")
            }
            for (name, data) in files {
                let entry = archive_entry_new()!
                defer { archive_entry_free(entry) }
                archive_entry_set_pathname_utf8(entry, name)
                archive_entry_set_size(entry, Int64(data.count))
                archive_entry_set_filetype(entry, UInt32(AE_IFREG))
                archive_entry_set_perm(entry, 0o644)
                guard archive_write_header(archive, entry) == ARCHIVE_OK else { throw BookError.corrupted("заголовок 7z") }
                let written = data.withUnsafeBytes { archive_write_data(archive, $0.baseAddress, $0.count) }
                guard written == data.count else { throw BookError.corrupted("данные 7z") }
            }
            guard archive_write_close(archive) == ARCHIVE_OK else { throw BookError.corrupted("7z не закрылся") }
        }
        return Data(buffer.prefix(used))
    }
}

@Suite("Архивы: RAR, 7z, tar", .serialized)
struct ArchiveTests {
    let pages: [(String, Data)] = [
        ("Том 1/page10.png", ArchiveSamples.png(gray: 0.2)),
        ("Том 1/page2.png", ArchiveSamples.png(gray: 0.5)),
        ("Том 1/page1.png", ArchiveSamples.png(width: 40, gray: 0.8)),
    ]

    func checkComic(_ data: Data, name: String, expected: BookFormat) async throws {
        let (format, document) = try await FormatsTests.open(data, name: name)
        #expect(format == expected)
        #expect(document.spine.count == 3)
        guard case .block(_, _, let children) = try await document.content(of: document.spine[0]),
              case .image(let ref, _, let size)? = children.first else {
            Issue.record("первая страница — не картинка")
            return
        }
        #expect(ref.identifier == "Том 1/page1.png", "естественный порядок: 1, 2, 10")
        #expect(size == CGSize(width: 40, height: 30))
        #expect(try await document.resource(ref) == pages[2].1)
    }

    @Test("Сигнатуры архивов")
    func kinds() throws {
        #expect(ArchiveKind.detect(ArchiveSamples.tar([("a.png", Data([1]))])) == .tar)
        #expect(ArchiveKind.detect(ArchiveSamples.rar4([("a.png", Data([1]))])) == .rar)
        #expect(ArchiveKind.detect(ArchiveSamples.rar5([("a.png", Data([1]))])) == .rar)
        #expect(ArchiveKind.detect(try ArchiveSamples.sevenZip([("a.png", Data([1]))])) == .sevenZip)
        #expect(ArchiveKind.detect(Data("просто текст".utf8)) == nil)
    }

    @Test("CBT: tar, собранный руками")
    func cbt() async throws {
        try await checkComic(ArchiveSamples.tar(pages), name: "comic.cbt", expected: .cbt)
    }

    @Test("CB7: 7z, записанный libarchive")
    func cb7() async throws {
        try await checkComic(try ArchiveSamples.sevenZip(pages), name: "comic.cb7", expected: .cb7)
    }

    @Test("CBR: RAR 4 и RAR 5 без сжатия")
    func cbr() async throws {
        let ascii = pages.map { ($0.0.replacingOccurrences(of: "Том 1", with: "Vol1"), $0.1) }
        for sample in [ArchiveSamples.rar4(ascii), ArchiveSamples.rar5(ascii)] {
            let (format, document) = try await FormatsTests.open(sample, name: "comic.cbr")
            #expect(format == .cbr)
            #expect(document.spine.count == 3)
            let node = try await document.content(of: document.spine[0])
            guard case .block(_, _, let children) = node, case .image(let ref, _, _)? = children.first else {
                Issue.record("первая страница — не картинка")
                continue
            }
            #expect(ref.identifier == "Vol1/page1.png")
            #expect(try await document.resource(ref) == pages[2].1)
        }
    }

    @Test("Большой архив: сверх бюджета файлы уходят на диск, читаются оттуда тем же и убираются за собой")
    func spillsToDisk() throws {
        let files = (0..<6).map { ("page-\($0).png", Data((0..<300_000).map { UInt8(($0 &+ $0 / 7 &* 13) & 0xFF) })) }
        let data = ArchiveSamples.tar(files)
        let spool = FileManager.default.temporaryDirectory.appendingPathComponent("mbook-archives")
        func folders() -> Int { (try? FileManager.default.contentsOfDirectory(atPath: spool.path))?.count ?? 0 }
        let before = folders()
        do {
            let archive = try PackedArchive(data: data, extracting: { _ in true }, memoryBudget: 700_000)
            // Два файла помещаются в бюджет, остальные четыре — на диске.
            #expect(archive.spilledCount == 4)
            #expect(folders() == before + 1)
            for (name, content) in files { #expect(try archive.data(for: name) == content) }
            // Без ограничения — всё в памяти, как раньше.
            #expect(try PackedArchive(data: data, extracting: { _ in true }).spilledCount == 0)
        }
        #expect(folders() == before, "временная папка архива удаляется вместе с ним")
    }

    @Test("Комикс узнаётся по содержимому и под чужим расширением")
    func comicBySignature() async throws {
        let (format, _) = try await FormatsTests.open(ArchiveSamples.tar(pages), name: "comic.tar")
        #expect(format == .cbt)
    }

    @Test("Служебное архиваторов — не страницы")
    func junkIsNotAPage() async throws {
        let data = try FormatsTests.zip([
            "p1.png": ArchiveSamples.png(), "p2.png": ArchiveSamples.png(),
            "__MACOSX/._p1.png": Data([0, 5, 22, 7]), ".DS_Store": Data([0, 0, 0, 1]),
        ], name: "junk.cbz")
        let (format, document) = try await FormatsTests.open(data, name: "junk.cbz")
        #expect(format == .cbz)
        #expect(document.spine.count == 2)
    }

    @Test("Битый RAR — понятная ошибка, а не падение")
    func brokenRar() async throws {
        var sample = [UInt8](ArchiveSamples.rar4([("a.png", ArchiveSamples.png())]))
        sample[10] ^= 0xFF // порча заголовка архива
        await #expect(throws: (any Error).self) {
            _ = try await FormatsTests.open(Data(sample), name: "broken.cbr")
        }
    }
}
