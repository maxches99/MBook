import Foundation
import MBookDomain
import MBookXML

extension FB2Document {
    /// Сведения, обложка и число глав без разбора книги (ADR-070). FB2 — один XML на
    /// мегабайты, а дерево всей книги расширению Quick Look не по карману, поэтому:
    /// - разбирается только начало файла до `</description>`;
    /// - главы считаются проходом по байтам: секции верхнего уровня в телах, кроме
    ///   `notes` (тело без секций — одна глава) — как в нарезке до ADR-061;
    /// - обложка — base64 из того `<binary>`, на который ссылается `coverpage`.
    /// Теги FB2 — ASCII, так что байтовый поиск годится и для windows-1251, и для UTF-8;
    /// UTF-16 (редкость) сначала перекодируется.
    public static func glance(data input: Data, wantsCover: Bool = true) throws -> BookGlance {
        var data = input.startIndex == 0 ? input : Data(input)
        let bom = [UInt8](data.prefix(2))
        let transcoded = bom == [0xFF, 0xFE] || bom == [0xFE, 0xFF]
        if transcoded { data = Data(FB2Encoding.decode(data).utf8) }

        let descriptionEnd = data.range(of: Data("</description>".utf8))?.upperBound
        let head = data.prefix(descriptionEnd ?? Self.glanceHeadLimit)
        // Перекодированный UTF-16 — уже UTF-8, хотя декларация говорит своё.
        let text = transcoded ? String(decoding: head, as: UTF8.self) : FB2Encoding.decode(head)
        guard let book = XMLReader.parse(text).firstDescendant(named: "fictionbook") else {
            throw BookError.corrupted(String(localized: "нет корневого элемента FictionBook"))
        }
        let description = book.firstChild(named: "description")
        let metadata = FB2Metadata.parse(description: description)
        let coverID = FB2Metadata.coverReference(in: description?.firstChild(named: "title-info"))

        let scan = data.withUnsafeBytes { raw in
            FB2Scan(raw.bindMemory(to: UInt8.self), from: descriptionEnd ?? 0, coverID: wantsCover ? coverID : nil)
        }
        let cover = scan.cover.flatMap { range in
            Data(base64Encoded: data.subdata(in: range), options: .ignoreUnknownCharacters)
        }
        return BookGlance(format: .fb2, metadata: metadata, chapterCount: scan.chapters > 0 ? scan.chapters : nil,
                          coverData: cover)
    }

    /// Нет `</description>` (обрезанный файл) — сведения ищутся в этом начале.
    static let glanceHeadLimit = 256 * 1024
}

/// Один проход по байтам FB2 после описания: секции верхнего уровня и место
/// base64 обложки. Комментарии и CDATA не учитываются — в FB2 их почти не бывает.
struct FB2Scan {
    private(set) var chapters = 0
    /// Байты base64 обложки в файле.
    private(set) var cover: Range<Int>?

    init(_ bytes: UnsafeBufferPointer<UInt8>, from start: Int, coverID: String?) {
        var index = start
        var inBody = false
        var isNotes = false
        var depth = 0
        var bodySections = 0
        while let open = Self.next(UInt8(ascii: "<"), in: bytes, from: index) {
            index = open + 1
            guard let close = Self.next(UInt8(ascii: ">"), in: bytes, from: index) else { break }
            if Self.tag(bytes, at: index, is: "section") {
                if inBody, !isNotes, depth == 0 {
                    chapters += 1
                    bodySections += 1
                }
                if bytes[close - 1] != UInt8(ascii: "/") { depth += 1 }
            } else if Self.tag(bytes, at: index, is: "/section") {
                depth = max(0, depth - 1)
            } else if Self.tag(bytes, at: index, is: "body") {
                let tag = String(decoding: UnsafeBufferPointer(rebasing: bytes[index..<close]), as: UTF8.self)
                isNotes = Self.attribute("name", in: tag) == "notes"
                inBody = true
                depth = 0
                bodySections = 0
            } else if Self.tag(bytes, at: index, is: "/body") {
                // Тело без секций читается одной главой.
                if inBody, !isNotes, bodySections == 0 { chapters += 1 }
                inBody = false
            } else if let coverID, cover == nil, Self.tag(bytes, at: index, is: "binary") {
                let tag = String(decoding: UnsafeBufferPointer(rebasing: bytes[index..<close]), as: UTF8.self)
                if Self.attribute("id", in: tag) == coverID {
                    let end = Self.find(Array("</binary".utf8), in: bytes, from: close + 1) ?? bytes.count
                    cover = close + 1..<end
                }
            }
            index = close + 1
        }
    }

    static func next(_ byte: UInt8, in bytes: UnsafeBufferPointer<UInt8>, from start: Int) -> Int? {
        guard start < bytes.count, let base = bytes.baseAddress,
              let found = memchr(base + start, Int32(byte), bytes.count - start) else { return nil }
        return base.distance(to: found.assumingMemoryBound(to: UInt8.self))
    }

    static func find(_ needle: [UInt8], in bytes: UnsafeBufferPointer<UInt8>, from start: Int) -> Int? {
        var index = start
        while let first = next(needle[0], in: bytes, from: index) {
            guard first + needle.count <= bytes.count else { return nil }
            if needle.indices.allSatisfy({ bytes[first + $0] == needle[$0] }) { return first }
            index = first + 1
        }
        return nil
    }

    /// Имя тега с `index` — ровно `name`, дальше пробел, `>` или `/`.
    static func tag(_ bytes: UnsafeBufferPointer<UInt8>, at index: Int, is name: StaticString) -> Bool {
        let length = name.utf8CodeUnitCount
        guard index + length < bytes.count else { return false }
        let pointer = name.utf8Start
        for offset in 0..<length where bytes[index + offset] | 0x20 != pointer[offset] | 0x20 { return false }
        let after = bytes[index + length]
        return after == UInt8(ascii: ">") || after == UInt8(ascii: "/") || after <= 0x20
    }

    /// Значение атрибута в тексте тега: `id="x"` или `id='x'`, с префиксом пространства имён или без.
    static func attribute(_ name: String, in tag: String) -> String? {
        let pattern = #"(?:^|[\s:])"# + name + #"\s*=\s*["']([^"']*)["']"#
        guard let range = tag.range(of: pattern, options: .regularExpression) else { return nil }
        let match = tag[range]
        guard let quote = match.firstIndex(where: { $0 == "\"" || $0 == "'" }) else { return nil }
        return String(match[match.index(after: quote)...].dropLast())
    }
}
