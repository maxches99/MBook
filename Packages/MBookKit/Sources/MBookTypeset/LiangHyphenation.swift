import Foundation

/// Переносы по словарям Ляна (ADR-105): паттерны TeX из пакета hyph-utf8 в ресурсах
/// модуля (`Resources/Hyphenation`, лицензии — в LICENSES.txt там же). Системный
/// словарь (`CFStringGetHyphenationLocationBeforeIndex`) остаётся запасным путём для
/// языков, у которых своего словаря нет, и для обычной вёрстки.
///
/// Алгоритм — как в TeX: слово в нижнем регистре обрамляется точками, каждый паттерн,
/// совпавший с подстрокой, ставит между буквами свои цифры, побеждает наибольшая;
/// нечётная цифра — перенос можно. Сверху — левый и правый минимум языка (сколько букв
/// оставить на строке и унести на следующую) и исключения из `hyph-xx.hyp.txt`.
final class LiangPatterns: @unchecked Sendable {
    /// Языки, для которых словарь лежит в ресурсах: основной подтег → имя файла и минимумы
    /// (из шапки паттернов hyph-utf8, раздел `hyphenmins: typesetting`).
    static let catalog: [String: (file: String, left: Int, right: Int)] = [
        "ru": ("ru", 2, 2),
        "en": ("en-us", 2, 3),
        "uk": ("uk", 2, 2),
        "de": ("de-1996", 2, 2),
        "fr": ("fr", 2, 2),
        "es": ("es", 2, 2),
        "it": ("it", 2, 2),
    ]

    /// Короче — не переносим: «ко-шка» на узкой строке выглядит хуже дыры.
    static let minimumWord = 5

    let leftMin: Int
    let rightMin: Int
    /// Префиксное дерево паттернов: ребро — (узел << 16 | знак UTF-16) → узел.
    private var edges: [UInt64: Int32] = [:]
    /// Цифры паттерна, который кончается в узле: смещение в `digits` и длина.
    private var values: [Int32: (start: Int32, count: Int16)] = [:]
    private var digits: [UInt8] = []
    private var nodeCount: Int32 = 1
    private var maxLength = 0
    private var exceptions: [[UInt16]: [Int]] = [:]
    /// Кэш по словам: слова в книге повторяются. Ключ — хеш слова, значение — маска точек
    /// (как у системных переносов, ADR-068): слово до 62 знаков, бит 63 — «искали».
    private let cache = LockedBox<[UInt64: UInt64]>([:])
    private static let cacheLimit = 200_000

    init(patterns: String, exceptions exceptionList: String? = nil, leftMin: Int, rightMin: Int) {
        self.leftMin = leftMin
        self.rightMin = rightMin
        for token in patterns.split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\r" || $0 == "\t" }) {
            add(pattern: token)
        }
        for token in (exceptionList ?? "").split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\r" || $0 == "\t" }) {
            var letters: [UInt16] = []
            var points: [Int] = []
            for unit in String(token).lowercased().utf16 {
                if unit == 0x2D {
                    points.append(letters.count)
                } else {
                    letters.append(unit)
                }
            }
            if !letters.isEmpty { exceptions[letters] = points }
        }
    }

    private func add(pattern: Substring) {
        var letters: [UInt16] = []
        var values: [UInt8] = [0]
        for scalar in pattern.unicodeScalars {
            if let digit = scalar.properties.numericType != nil ? UInt8(String(scalar)) : nil {
                values[values.count - 1] = digit
            } else {
                letters.append(contentsOf: String(scalar).utf16)
                values.append(0)
            }
        }
        guard !letters.isEmpty else { return }
        var node: Int32 = 0
        for unit in letters {
            let key = UInt64(node) << 16 | UInt64(unit)
            if let next = edges[key] {
                node = next
            } else {
                edges[key] = nodeCount
                node = nodeCount
                nodeCount += 1
            }
        }
        self.values[node] = (Int32(digits.count), Int16(values.count))
        digits.append(contentsOf: values)
        maxLength = max(maxLength, letters.count)
    }

    /// Позиции внутри слова (UTF-16, 1..<длина), перед которыми можно перенести, по
    /// возрастанию. Слово — только буквы; дефисы и прочее делит вызывающий.
    func points(in word: ArraySlice<UInt16>) -> [Int] {
        let length = word.count
        guard length >= max(Self.minimumWord, leftMin + rightMin) else { return [] }
        let cacheable = length <= 62
        var key: UInt64 = 0xcbf2_9ce4_8422_2325
        if cacheable {
            for unit in word { key = (key ^ UInt64(unit)) &* 0x100_0000_01b3 }
            if let mask = cache.read({ $0[key] }) { return Self.decode(mask, length: length) }
        }
        let found = compute(word)
        if cacheable {
            var mask: UInt64 = 1 << 63
            for point in found where point < 63 { mask |= 1 << UInt64(point) }
            cache.mutate { cache in
                if cache.count >= Self.cacheLimit { cache.removeAll(keepingCapacity: true) }
                cache[key] = mask
            }
        }
        return found
    }

    private static func decode(_ mask: UInt64, length: Int) -> [Int] {
        var points: [Int] = []
        for point in 1..<min(length, 63) where mask & (1 << UInt64(point)) != 0 { points.append(point) }
        return points
    }

    private func compute(_ word: ArraySlice<UInt16>) -> [Int] {
        let length = word.count
        // Нижний регистр знак в знак: если длина поменялась (ß, лигатуры) — слово не делим.
        let lower = Array(String(decoding: word, as: UTF16.self).lowercased().utf16)
        guard lower.count == length else { return [] }
        if let points = exceptions[lower] {
            return points.filter { $0 >= leftMin && length - $0 >= rightMin }
        }
        let dotted: [UInt16] = [0x2E] + lower + [0x2E]
        var levels = [UInt8](repeating: 0, count: dotted.count + 1)
        for start in dotted.indices {
            var node: Int32 = 0
            var index = start
            while index < dotted.count, index - start < maxLength {
                guard let next = edges[UInt64(node) << 16 | UInt64(dotted[index])] else { break }
                node = next
                index += 1
                if let value = values[node] {
                    for offset in 0..<Int(value.count) {
                        let digit = digits[Int(value.start) + offset]
                        if digit > levels[start + offset] { levels[start + offset] = digit }
                    }
                }
            }
        }
        // Уровень перед буквой слова `i` — levels[i + 1] (впереди точка).
        var points: [Int] = []
        for point in leftMin...max(leftMin, length - rightMin) where point > 0 && point < length {
            if levels[point + 1] % 2 == 1 { points.append(point) }
        }
        return points
    }

    // MARK: - Словари в ресурсах

    private static let loaded = LockedBox<[String: LiangPatterns?]>([:])

    /// Словарь для языка книги или nil, если своего нет (тогда — системные переносы).
    static func forLanguage(_ identifier: String) -> LiangPatterns? {
        let primary = identifier.lowercased().split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init) ?? ""
        guard let entry = catalog[primary] else { return nil }
        if let cached = loaded.read({ $0[entry.file] }) { return cached }
        let patterns = load(entry.file, extension: "pat").map {
            LiangPatterns(patterns: $0, exceptions: load(entry.file, extension: "hyp"), leftMin: entry.left, rightMin: entry.right)
        }
        loaded.mutate { $0[entry.file] = patterns }
        return patterns
    }

    private static func load(_ file: String, extension kind: String) -> String? {
        guard let url = Bundle.module.url(forResource: "hyph-\(file).\(kind)", withExtension: "txt", subdirectory: "Hyphenation")
            ?? Bundle.module.url(forResource: "hyph-\(file).\(kind)", withExtension: "txt") else { return nil }
        return try? String(contentsOf: url, encoding: .utf8)
    }

    /// Точки переноса в «слове» сборки: буквы, а между ними могут быть дефисы
    /// («кто-нибудь»). Каждая часть делится сама, у дефиса перенос и так есть.
    func points(inCompound word: ArraySlice<UInt16>) -> [Int] {
        guard word.contains(0x2D) else { return points(in: word).map { $0 } }
        var result: [Int] = []
        var start = word.startIndex
        for index in word.startIndex...word.endIndex {
            guard index == word.endIndex || word[index] == 0x2D else { continue }
            if index > start {
                result += points(in: word[start..<index]).map { $0 + (start - word.startIndex) }
            }
            start = index + 1
        }
        return result
    }
}
