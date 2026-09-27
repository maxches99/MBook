import CoreGraphics
import Foundation

/// Пункт оглавления (NAVM): название, страница и вложенные пункты.
public struct DjVuOutlineItem: Sendable, Equatable {
    public let title: String
    public let pageIndex: Int
    public let children: [DjVuOutlineItem]
}

/// Скрытый текстовый слой страницы (TXTz/TXTa): весь текст и рамки слов.
public struct DjVuPageText: Sendable {
    public struct Zone: Sendable {
        /// Байты UTF-8 в `text`.
        public let range: Range<Int>
        /// Доля страницы, начало — левый верхний угол (без учёта поворота).
        public let rect: CGRect
    }

    public let text: String
    public let words: [Zone]

    /// Рамки слов, которые задевает каждое вхождение строки (без учёта
    /// регистра и диакритики). Пустой массив — совпадений нет.
    public func rects(matching query: String) -> [[CGRect]] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return [] }
        var result: [[CGRect]] = []
        var searchRange = text.startIndex..<text.endIndex
        while let found = text.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive], range: searchRange) {
            let lower = text.utf8.distance(from: text.startIndex, to: found.lowerBound)
            let upper = text.utf8.distance(from: text.startIndex, to: found.upperBound)
            let rects = words.filter { $0.range.lowerBound < upper && $0.range.upperBound > lower }.map(\.rect)
            result.append(rects)
            searchRange = found.upperBound..<text.endIndex
        }
        return result
    }

    /// Разбор TXTa (уже распакованного TXTz). `pageSize` — размер из INFO.
    static func parse(_ bytes: [UInt8], pageWidth: Int, pageHeight: Int) -> DjVuPageText? {
        var reader = ByteReader(bytes)
        guard let length = reader.uint24(), let textBytes = reader.bytes(length) else { return nil }
        let text = String(decoding: textBytes, as: UTF8.self)
        var words: [Zone] = []
        var lines: [Zone] = []
        if reader.uint8() != nil, reader.remaining > 0 {
            // Зоны: страница → колонки → абзацы → строки → слова → буквы.
            struct Box { var xmin = 0, ymin = 0, xmax = 0, ymax = 0, start = 0, length = 0 }
            let width = CGFloat(max(pageWidth, 1))
            let height = CGFloat(max(pageHeight, 1))
            var budget = 2_000_000
            func zone(parent: Box?, previous: Box?) -> Box? {
                budget -= 1
                guard budget > 0, let type = reader.uint8(), (1...7).contains(type),
                      let rx = reader.uint16(), let ry = reader.uint16(), let rw = reader.uint16(), let rh = reader.uint16(),
                      let rs = reader.uint16(), let textLength = reader.uint24() else { return nil }
                var x = rx - 0x8000, y = ry - 0x8000
                let w = rw - 0x8000, h = rh - 0x8000
                var start = rs - 0x8000
                // Координаты — от соседа слева/сверху или от родителя; ось y — вверх.
                if let previous {
                    if type == 1 || type == 4 || type == 5 {
                        x += previous.xmin
                        y = previous.ymin - (y + h)
                    } else {
                        x += previous.xmax
                        y += previous.ymin
                    }
                    start += previous.start + previous.length
                } else if let parent {
                    x += parent.xmin
                    y = parent.ymax - (y + h)
                    start += parent.start
                }
                let box = Box(xmin: x, ymin: y, xmax: x + w, ymax: y + h, start: start, length: textLength)
                if type == 5 || type == 6, start >= 0, textLength > 0, start + textLength <= textBytes.count {
                    let rect = CGRect(x: CGFloat(x) / width, y: CGFloat(pageHeight - (y + h)) / height,
                                      width: CGFloat(w) / width, height: CGFloat(h) / height)
                    let item = Zone(range: start..<(start + textLength), rect: rect)
                    if type == 6 { words.append(item) } else { lines.append(item) }
                }
                guard let count = reader.uint24() else { return nil }
                var last: Box?
                for _ in 0..<count {
                    guard let child = zone(parent: box, previous: last) else { return nil }
                    last = child
                }
                return box
            }
            _ = zone(parent: nil, previous: nil)
        }
        return DjVuPageText(text: text, words: words.isEmpty ? lines : words)
    }
}

/// Чтение big-endian полей без исключений: nil — данные кончились.
struct ByteReader {
    let bytes: [UInt8]
    var offset = 0

    init(_ bytes: [UInt8]) {
        self.bytes = bytes
    }

    var remaining: Int { bytes.count - offset }

    mutating func uint8() -> Int? {
        guard offset < bytes.count else { return nil }
        defer { offset += 1 }
        return Int(bytes[offset])
    }

    mutating func uint16() -> Int? {
        guard offset + 2 <= bytes.count else { return nil }
        defer { offset += 2 }
        return Int(bytes[offset]) << 8 | Int(bytes[offset + 1])
    }

    mutating func uint24() -> Int? {
        guard offset + 3 <= bytes.count else { return nil }
        defer { offset += 3 }
        return Int(bytes[offset]) << 16 | Int(bytes[offset + 1]) << 8 | Int(bytes[offset + 2])
    }

    mutating func uint32() -> Int? {
        guard let high = uint16(), let low = uint16() else { return nil }
        return high << 16 | low
    }

    mutating func bytes(_ count: Int) -> ArraySlice<UInt8>? {
        guard count >= 0, offset + count <= bytes.count else { return nil }
        defer { offset += count }
        return bytes[offset..<(offset + count)]
    }

    mutating func cString() -> String? {
        guard offset < bytes.count else { return nil }
        let start = offset
        while offset < bytes.count, bytes[offset] != 0 { offset += 1 }
        let string = String(decoding: bytes[start..<offset], as: UTF8.self)
        if offset < bytes.count { offset += 1 }
        return string
    }
}

enum DjVuOutline {
    /// NAVM: число закладок (всех уровней), затем они в прямом порядке обхода:
    /// число детей, название и ссылка (обычно «#идентификатор» или «#номер»).
    static func parse(_ bytes: [UInt8], resolve: (String) -> Int?) -> [DjVuOutlineItem] {
        var reader = ByteReader(bytes)
        guard let total = reader.uint16() else { return [] }
        var consumed = 0
        func item() -> [DjVuOutlineItem]? {
            guard consumed < total, let childCount = reader.uint8(),
                  let titleLength = reader.uint24(), let title = reader.bytes(titleLength),
                  let urlLength = reader.uint24(), let url = reader.bytes(urlLength) else { return nil }
            consumed += 1
            var children: [DjVuOutlineItem] = []
            for _ in 0..<childCount {
                guard let child = item() else { break }
                children.append(contentsOf: child)
            }
            let name = String(decoding: title, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            guard let page = resolve(String(decoding: url, as: UTF8.self)) else { return children }
            return [DjVuOutlineItem(title: name.isEmpty ? String(localized: "Страница \(page + 1)") : name,
                                    pageIndex: page, children: children)]
        }
        var result: [DjVuOutlineItem] = []
        while consumed < total, let next = item() { result.append(contentsOf: next) }
        return result
    }
}
