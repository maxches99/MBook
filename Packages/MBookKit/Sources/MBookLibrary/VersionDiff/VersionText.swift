import Foundation

/// Текст версии книги для сравнения (ADR-111). Работает прямо с UTF-16: смещения
/// цитат, закладок и места чтения — в UTF-16 текста главы без переносов
/// (`ReadingLocator`), и всё, что находит сравнение, должно ложиться в те же единицы.
///
/// Нормализация убирает то, что правкой не считается: вид пробела (обычный,
/// неразрывный, узкий, табуляция, их число), мягкий перенос и невидимые символы,
/// вид кавычек («», “”, „“, ") и апострофа, вид тире и дефиса, «ё/е», многоточие
/// одним знаком или тремя точками, знак ударения. Регистр не трогаем: «Он» и «он» —
/// разный текст. Сравнение идёт по словам и знакам — «токенам»: пробелы между ними
/// не важны вовсе.
public enum VersionText {
    // MARK: - Символы

    /// Что делать с кодовой единицей UTF-16: выбросить, считать пробелом, заменить.
    @inline(__always)
    static func normalize(_ unit: UInt16) -> UInt16? {
        switch unit {
        // Мягкий перенос, нулевой ширины, BOM, знак вложения (картинка), ударение.
        case 0x00AD, 0x200B, 0x200C, 0x200D, 0x2060, 0xFEFF, 0xFFFC, 0x0300, 0x0301:
            return nil
        case 0x00A0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000:
            return 0x20
        case 0x00AB, 0x00BB, 0x201C, 0x201D, 0x201E, 0x201F, 0x2033, 0x301D, 0x301E:
            return 0x22 // "
        case 0x2018, 0x2019, 0x201A, 0x201B, 0x2032, 0x2039, 0x203A, 0x02BC, 0x0060, 0x00B4:
            return 0x27 // '
        case 0x2010, 0x2011, 0x2012, 0x2013, 0x2014, 0x2015, 0x2212, 0x2E3A, 0x2E3B, 0xFE58, 0xFE63, 0xFF0D:
            return 0x2D // -
        case 0x0451: return 0x0435 // ё → е
        case 0x0401: return 0x0415 // Ё → Е
        default:
            return unit < 0x20 ? 0x20 : unit
        }
    }

    /// Буква или цифра (после нормализации). Кириллица и латиница — без таблиц.
    @inline(__always)
    static func isWord(_ unit: UInt16) -> Bool {
        switch unit {
        case 0x30...0x39, 0x41...0x5A, 0x61...0x7A: return true
        case 0..<0x80: return false
        case 0x0400...0x052F: return true
        case 0x00C0...0x024F: return unit != 0xD7 && unit != 0xF7
        case 0x0300...0x036F: return true // диакритика прилипает к букве
        case 0xD800...0xDFFF: return true // вне BMP: иероглифы, эмодзи — как буквы
        case 0x2000...0x2BFF: return false // знаки, стрелки, рамки
        default:
            guard let scalar = Unicode.Scalar(unit) else { return false }
            return CharacterSet.alphanumerics.contains(scalar)
        }
    }

    // MARK: - Хеши

    static let fnvOffset: UInt64 = 0xcbf2_9ce4_8422_2325
    static let fnvPrime: UInt64 = 0x0000_0100_0000_01B3

    @inline(__always)
    static func fnv(_ hash: inout UInt64, _ unit: UInt16) {
        hash = (hash ^ UInt64(unit & 0xFF)) &* fnvPrime
        hash = (hash ^ UInt64(unit >> 8)) &* fnvPrime
    }

    @inline(__always)
    static func combine(_ hash: inout UInt64, _ value: UInt64) {
        hash = (hash ^ value) &* fnvPrime
        hash ^= hash >> 29
    }

    /// Хеш строки после нормализации — стабильный между запусками (FNV-1a), им
    /// подписываются кэши на диске.
    public static func key(_ text: String) -> UInt64 {
        var hash = fnvOffset
        var tokens = 0
        tokenize(Array(text.utf16), in: 0..<text.utf16.count) { token in
            combine(&hash, token.key)
            tokens += 1
        }
        return tokens == 0 ? 0 : hash
    }

    /// Нормализованный текст — для сравнения коротких кусков (цитата и то, что
    /// теперь на её месте): токены через один пробел.
    public static func normalized(_ text: String) -> String {
        let units = Array(text.utf16)
        var out: [UInt16] = []
        out.reserveCapacity(units.count)
        var last = 0
        var first = true
        tokenize(units, in: 0..<units.count) { token in
            if !first, token.start > last { out.append(0x20) }
            first = false
            for index in token.start..<token.end {
                if let unit = normalize(units[index]) { out.append(unit) }
            }
            last = token.end
        }
        return String(decoding: out, as: UTF16.self)
    }

    // MARK: - Токены

    /// Слово (буквы и цифры подряд) или один знак. Смещения — в исходном тексте.
    public struct Token: Sendable, Hashable {
        public let start: Int
        public let end: Int
        /// Хеш нормализованного токена.
        public let key: UInt64
        public let isWord: Bool
    }

    /// Токены куска текста — по одному, без массива: абзацы книги хешируются
    /// потоком, и токены всех абзацев сразу в памяти не держатся.
    @inline(__always)
    static func tokenize(_ units: [UInt16], in range: Range<Int>, _ body: (Token) -> Void) {
        var index = range.lowerBound
        let end = range.upperBound
        while index < end {
            guard let unit = normalize(units[index]) else {
                index += 1
                continue
            }
            if unit == 0x20 {
                index += 1
                continue
            }
            let start = index
            var hash = fnvOffset
            if isWord(unit) {
                // Слово — до первого не-буквенного; невидимые символы внутри слова
                // (мягкий перенос «пере\u{AD}нос») его не разрывают.
                var last = index
                while index < end {
                    let raw = units[index]
                    guard let next = normalize(raw) else {
                        index += 1
                        continue
                    }
                    guard isWord(next) else { break }
                    fnv(&hash, next)
                    index += 1
                    last = index
                }
                body(Token(start: start, end: last, key: hash, isWord: true))
                index = max(index, last)
            } else {
                fnv(&hash, unit)
                index += 1
                // «…» и «...» — одно и то же: многоточие разворачивается в три точки.
                if unit == 0x2026 {
                    hash = fnvOffset
                    fnv(&hash, 0x2E)
                    body(Token(start: start, end: index, key: hash, isWord: false))
                    body(Token(start: start, end: index, key: hash, isWord: false))
                    body(Token(start: start, end: index, key: hash, isWord: false))
                    continue
                }
                body(Token(start: start, end: index, key: hash, isWord: false))
            }
        }
    }

    /// Токены куска массивом — для пословного сравнения и переноса мест.
    public static func tokens(_ units: [UInt16], in range: Range<Int>) -> [Token] {
        var result: [Token] = []
        tokenize(units, in: range) { result.append($0) }
        return result
    }

    // MARK: - Абзацы

    /// Абзац главы: границы в UTF-16 и хеши.
    public struct Paragraph: Sendable, Hashable {
        public let start: Int
        public let end: Int
        /// Хеш всех токенов: тот же — абзац не менялся (с точностью до шума).
        public let key: UInt64
        /// Хеш только слов: тот же при другом `key` — правка в пределах пунктуации.
        public let wordsKey: UInt64
        public let words: Int
        public var length: Int { end - start }
    }

    /// Абзацы главы — по переводам строк. Пустые и состоящие из одной картинки не
    /// сравниваются: им нечем отличаться.
    public static func paragraphs(_ units: [UInt16]) -> [Paragraph] {
        var result: [Paragraph] = []
        var start = 0
        func close(_ end: Int) {
            defer { start = end + 1 }
            guard end > start else { return }
            var key = fnvOffset
            var wordsKey = fnvOffset
            var words = 0
            var tokens = 0
            var first = -1
            var last = start
            tokenize(units, in: start..<end) { token in
                combine(&key, token.key)
                tokens += 1
                if first < 0 { first = token.start }
                last = token.end
                if token.isWord {
                    combine(&wordsKey, token.key)
                    words += 1
                }
            }
            guard tokens > 0 else { return }
            result.append(Paragraph(start: first, end: last, key: key, wordsKey: wordsKey, words: words))
        }
        for (index, unit) in units.enumerated() where unit == 0x0A || unit == 0x2029 || unit == 0x0D {
            close(index)
        }
        close(units.count)
        return result
    }
}
