import Foundation
import MBookDomain

/// Сборка KF8 (AZW3). Текст KF8 — не готовый HTML, а «сырой» поток: сначала
/// скелеты файлов-глав (`<html>…<body></body></html>` с пустыми местами),
/// за каждым — его фрагменты. Индекс SKEL говорит, где скелет и сколько у него
/// фрагментов, индекс FRAG — куда (insert position) и какой длины каждый
/// фрагмент вставить. Оглавление — индекс NCX; ссылки внутри книги —
/// `kindle:pos:fid:XXXX:off:YYYYYYYYYY` (номер фрагмента и смещение, base32).
extension MOBIDocument {
    struct KF8Book {
        struct Part {
            let path: String
            let html: String
        }

        struct TOCItem {
            let title: String
            let level: Int
            let part: Int
            let anchor: String?
        }

        let parts: [Part]
        let items: [TOCItem]

        /// Плоский список NCX с уровнями → дерево; `chapterOfPart` — первая глава файла.
        func toc(chapterOfPart: (Int) -> Int) -> [TOCEntry] {
            var index = 0
            func nest(minLevel: Int, depth: Int) -> [TOCEntry] {
                var result: [TOCEntry] = []
                while index < items.count, items[index].level >= minLevel {
                    let item = items[index]
                    index += 1
                    let children = nest(minLevel: item.level + 1, depth: depth + 1)
                    result.append(TOCEntry(
                        title: item.title, spineIndex: chapterOfPart(item.part), anchor: item.anchor,
                        level: depth, children: children
                    ))
                }
                return result
            }
            var result: [TOCEntry] = []
            // Уровни могут начинаться не с нуля или «проваливаться» — берём всё.
            while index < items.count { result += nest(minLevel: items[index].level, depth: 0) }
            return result
        }
    }

    static func assembleKF8(_ book: PalmDB, base: Int) throws -> KF8Book {
        let header = book.record(base)
        let headerLength = Int(u32(header, 20))
        guard 16 + headerLength >= 0x100, header.count >= 0x100 else { throw BookError.corrupted("нет индексов KF8") }
        let encoding = u32(header, 28)
        var raw = try text(book, base: base)
        // FDST: поток 0 — HTML, остальные — CSS и SVG, их не читаем.
        let fdst = u32(header, 0xC0)
        if fdst != nullIndex {
            let table = book.record(base + Int(fdst))
            if table.count >= 20, table.starts(with: Array("FDST".utf8)), u32(table, 8) > 0 {
                let end = Int(u32(table, 16))
                if end < raw.count { raw.removeLast(raw.count - end) }
            }
        }

        let skeletonIndex = u32(header, 0xFC), fragmentIndex = u32(header, 0xF8)
        guard skeletonIndex != nullIndex, fragmentIndex != nullIndex,
              let skeletons = readIndex(book, base + Int(skeletonIndex)),
              let fragmentTable = readIndex(book, base + Int(fragmentIndex)) else {
            throw BookError.corrupted("нет индексов KF8")
        }
        let fragments: [(insert: Int, length: Int)] = try fragmentTable.entries.map { entry in
            guard let insert = Int(entry.name), let position = entry.tags[6], position.count >= 2 else {
                throw BookError.corrupted("фрагмент KF8")
            }
            return (insert, position[1])
        }

        // Скелет, в него по очереди вставляются его фрагменты; фрагменты лежат
        // сразу за скелетом. Позиции вставки — в координатах уже собранного файла.
        var parts: [[UInt8]] = []
        var ranges: [Range<Int>] = []
        var nextFragment = 0
        for entry in skeletons.entries {
            guard let count = entry.tags[1]?.first, let position = entry.tags[6], position.count >= 2,
                  position[0] >= 0, position[0] + position[1] <= raw.count else {
                throw BookError.corrupted("скелет KF8")
            }
            let start = position[0]
            var cursor = start + position[1]
            var assembled = Array(raw[start..<cursor])
            for _ in 0..<count {
                guard nextFragment < fragments.count else { throw BookError.corrupted("фрагмент KF8") }
                let fragment = fragments[nextFragment]
                nextFragment += 1
                let insert = fragment.insert - start
                guard insert >= 0, insert <= assembled.count, cursor + fragment.length <= raw.count else {
                    throw BookError.corrupted("фрагмент KF8")
                }
                assembled.insert(contentsOf: raw[cursor..<cursor + fragment.length], at: insert)
                cursor += fragment.length
            }
            parts.append(assembled)
            ranges.append(start..<start + assembled.count)
        }
        guard !parts.isEmpty else { throw BookError.corrupted("скелет KF8") }
        let paths = parts.indices.map { String(format: "part%04d.html", $0) }
        let anchors = parts.map(anchorPositions)

        /// Позиция в сыром тексте → файл и ближайший якорь до неё (как у Calibre).
        func target(_ position: Int) -> (part: Int, anchor: String?)? {
            guard let part = ranges.firstIndex(where: { $0.contains(position) }) else { return nil }
            let bytes = parts[part]
            var offset = position - ranges[part].lowerBound
            // Позиция на начале тега или внутри него — сам тег тоже в счёт.
            let nextOpen = bytes[offset...].firstIndex(of: UInt8(ascii: "<"))
            if let nextClose = bytes[offset...].firstIndex(of: UInt8(ascii: ">")), nextOpen == offset || nextOpen.map({ nextClose < $0 }) ?? false {
                offset = nextClose + 1
            }
            return (part, anchors[part].last { $0.end <= offset }?.id)
        }
        func target(fid: Int, offset: Int) -> (part: Int, anchor: String?)? {
            guard fragments.indices.contains(fid) else { return nil }
            return target(fragments[fid].insert + offset)
        }

        let htmlParts = parts.enumerated().map { index, bytes in
            let html = replace(decode(bytes, encoding: encoding), #"kindle:pos:fid:([0-9A-Va-v]+):off:([0-9A-Va-v]+)"#) { groups in
                guard let fid = Int(groups[1], radix: 32), let offset = Int(groups[2], radix: 32),
                      let target = target(fid: fid, offset: offset) else { return "" }
                return paths[target.part] + (target.anchor.map { "#\($0)" } ?? "")
            }
            return KF8Book.Part(path: paths[index], html: html)
        }

        // Оглавление: NCX (название — в CNCX, уровень, фрагмент и смещение).
        var items: [KF8Book.TOCItem] = []
        let ncx = u32(header, 0xF4)
        if ncx != nullIndex, let table = readIndex(book, base + Int(ncx)) {
            for entry in table.entries {
                guard let label = entry.tags[3]?.first, let title = table.cncx[label]?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !title.isEmpty else { continue }
                let found: (part: Int, anchor: String?)?
                if let posFID = entry.tags[6], posFID.count >= 2 {
                    found = target(fid: posFID[0], offset: posFID[1])
                } else {
                    found = entry.tags[1]?.first.flatMap { target($0) }
                }
                guard let found else { continue }
                items.append(.init(title: title, level: entry.tags[4]?.first ?? 0, part: found.part, anchor: found.anchor))
            }
        }
        return KF8Book(parts: htmlParts, items: items)
    }

    /// Все `id`/`name` в тегах файла: где кончается тег и значение. Байты
    /// читаем как Latin-1 — тогда смещения в строке совпадают со смещениями в байтах.
    static func anchorPositions(_ bytes: [UInt8]) -> [(end: Int, id: String)] {
        guard let regex = try? NSRegularExpression(pattern: #"<[^>]+\s(?:id|name)\s*=\s*['"]([^'"]+)['"][^>]*>?"#, options: .caseInsensitive),
              let text = String(bytes: bytes, encoding: .isoLatin1) else { return [] }
        return regex.matches(in: text, range: NSRange(location: 0, length: (text as NSString).length)).map { match in
            let value = match.range(at: 1)
            let id = String(decoding: bytes[value.location..<value.location + value.length], as: UTF8.self)
            return (match.range.location + match.range.length, id)
        }
    }

    // MARK: - Индексы INDX

    /// Описание тега из TAGX: номер, значений в группе, маска в управляющем байте,
    /// флаг «конец управляющего байта».
    struct TagX {
        let tag: UInt8
        let values: Int
        let mask: UInt8
        let end: Bool
    }

    struct IndexTable {
        struct Entry {
            let name: String
            let tags: [UInt8: [Int]]
        }

        var entries: [Entry] = []
        /// Строки CNCX по смещению (у каждой следующей записи CNCX — +0x10000).
        var cncx: [Int: String] = [:]
    }

    /// Индекс KF8: главная запись INDX (TAGX — описание тегов, число записей и
    /// CNCX), за ней записи с элементами (IDXT — смещения элементов), затем CNCX.
    /// Элемент: имя, управляющие байты (какие теги есть и сколько значений), значения.
    static func readIndex(_ book: PalmDB, _ first: Int) -> IndexTable? {
        let main = book.record(first)
        guard main.count >= 0xB8, main.starts(with: Array("INDX".utf8)) else { return nil }
        let recordCount = Int(u32(main, 24)), cncxCount = Int(u32(main, 52))
        var tagx = Int(u32(main, 4))
        if !isTag(main, tagx, "TAGX") { tagx = Int(u32(main, 180)) }
        guard isTag(main, tagx, "TAGX") else { return nil }
        let tagxEnd = min(tagx + Int(u32(main, tagx + 4)), main.count)
        let controlCount = Int(u32(main, tagx + 8))
        var tags: [TagX] = []
        for offset in stride(from: tagx + 12, to: tagxEnd - 3, by: 4) {
            tags.append(TagX(tag: main[offset], values: Int(main[offset + 1]), mask: main[offset + 2], end: main[offset + 3] & 1 != 0))
        }

        var table = IndexTable()
        let encoding = u32(main, 28)
        for (number, record) in (0..<cncxCount).map({ book.record(first + recordCount + 1 + $0) }).enumerated() {
            var position = 0
            while position < record.count {
                let start = position
                let length = forwardInt(record, &position)
                guard length > 0, position + length <= record.count else { break }
                table.cncx[number * 0x10000 + start] = decode(Array(record[position..<position + length]), encoding: encoding)
                position += length
            }
        }

        for index in first + 1..<first + 1 + recordCount {
            let data = book.record(index)
            guard data.count >= 28, data.starts(with: Array("INDX".utf8)) else { return nil }
            let idxt = Int(u32(data, 20)), count = Int(u32(data, 24))
            guard isTag(data, idxt, "IDXT"), idxt + 4 + count * 2 <= data.count else { return nil }
            let starts = (0..<count).map { Int(u16(data, idxt + 4 + $0 * 2)) } + [idxt]
            for entry in 0..<count {
                let start = starts[entry], end = min(starts[entry + 1], data.count)
                guard start < end else { continue }
                let nameLength = Int(data[start])
                guard start + 1 + nameLength <= end else { continue }
                let name = String(decoding: data[start + 1..<start + 1 + nameLength], as: UTF8.self)
                let values = tagValues(data, from: start + 1 + nameLength, to: end, controlCount: controlCount, tags: tags)
                table.entries.append(.init(name: name, tags: values))
            }
        }
        return table
    }

    /// Значения тегов элемента. Маска тега в управляющем байте: все биты маски —
    /// дальше длина значений в байтах (если бит больше одного), иначе — число
    /// групп значений.
    static func tagValues(
        _ data: [UInt8], from start: Int, to end: Int, controlCount: Int,
        tags: [TagX]
    ) -> [UInt8: [Int]] {
        guard start + controlCount <= end else { return [:] }
        var control = Array(data[start..<start + controlCount])
        var position = start + controlCount
        var present: [(tag: UInt8, groups: Int?, bytes: Int?, values: Int)] = []
        for tag in tags {
            if tag.end {
                control.removeFirst(min(1, control.count))
                continue
            }
            guard let byte = control.first, tag.mask != 0 else { continue }
            var value = byte & tag.mask
            guard value != 0 else { continue }
            if value == tag.mask, tag.mask.nonzeroBitCount > 1 {
                present.append((tag.tag, nil, forwardInt(data, &position, end: end), tag.values))
            } else {
                var mask = tag.mask
                while mask & 1 == 0 {
                    mask >>= 1
                    value >>= 1
                }
                present.append((tag.tag, Int(value), nil, tag.values))
            }
        }
        var result: [UInt8: [Int]] = [:]
        for tag in present {
            var values: [Int] = []
            if let groups = tag.groups {
                for _ in 0..<groups * tag.values where position < end { values.append(forwardInt(data, &position, end: end)) }
            } else if let bytes = tag.bytes {
                let stop = min(position + bytes, end)
                while position < stop { values.append(forwardInt(data, &position, end: stop)) }
            }
            result[tag.tag] = values
        }
        return result
    }

    /// Число переменной длины: по 7 бит, последний байт — со старшим битом.
    static func forwardInt(_ bytes: [UInt8], _ position: inout Int, end: Int? = nil) -> Int {
        let end = min(end ?? bytes.count, bytes.count)
        var value = 0
        while position < end {
            let byte = bytes[position]
            position += 1
            value = value << 7 | Int(byte & 0x7F)
            if byte & 0x80 != 0 { break }
        }
        return value
    }

    static func isTag(_ bytes: [UInt8], _ offset: Int, _ tag: String) -> Bool {
        offset >= 0 && offset + 4 <= bytes.count && bytes[offset..<offset + 4].elementsEqual(tag.utf8)
    }
}
