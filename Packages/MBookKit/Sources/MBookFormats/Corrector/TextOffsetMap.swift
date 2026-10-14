import Foundation

/// Соответствие смещений двух почти одинаковых текстов (ADR-109): книга до и после
/// чистки отличается мелкими местными правками — кавычка на кавычку, «--» на «—»,
/// перенос строки на пробел, «ъ» на конце слова. Тексты идут параллельно; на
/// расхождении ищется ближайшая точка, где они снова совпадают на `probe` знаков
/// подряд (сначала с малым сдвигом — это и есть правка). Линейно по длине книги,
/// без квадратичного выравнивания. Смещения — UTF-16, как у мест чтения.
public struct TextOffsetMap: Sendable {
    /// Совпадающие отрезки: начало в старом тексте, в новом и длина.
    public struct Segment: Sendable, Equatable {
        public var old: Int
        public var new: Int
        public var length: Int
    }

    public let segments: [Segment]
    public let oldLength: Int
    public let newLength: Int

    static let window = 64
    static let probe = 8
    static let shortProbe = 3

    public init(old: String, new: String) {
        self.init(old: Array(old.utf16), new: Array(new.utf16))
    }

    public init(old a: [UInt16], new b: [UInt16]) {
        oldLength = a.count
        newLength = b.count
        var segments: [Segment] = []
        var i = 0
        var j = 0
        func matches(_ x: Int, _ y: Int, _ probe: Int) -> Bool {
            let length = min(probe, a.count - x, b.count - y)
            guard length > 0 else { return false }
            // Совпадение до конца обоих текстов тоже считается: правка была последней.
            if length < probe, !(x + length == a.count && y + length == b.count) { return false }
            for k in 0..<length where a[x + k] != b[y + k] { return false }
            return true
        }
        while i < a.count, j < b.count {
            if a[i] == b[j] {
                let startI = i
                let startJ = j
                while i < a.count, j < b.count, a[i] == b[j] {
                    i += 1
                    j += 1
                }
                segments.append(Segment(old: startI, new: startJ, length: i - startI))
                continue
            }
            // Расхождение: ближайшая точка нового совпадения по сумме сдвигов.
            var found: (Int, Int)?
            // Сначала строгая проба, потом короткая: правки могут стоять чаще, чем через `probe` знаков.
            search: for probe in [Self.probe, Self.shortProbe] {
            for distance in 1...(2 * Self.window) {
                for di in max(0, distance - Self.window)...min(distance, Self.window) {
                    let dj = distance - di
                    if i + di > a.count || j + dj > b.count { continue }
                    if i + di == a.count, j + dj == b.count {
                        found = (di, dj)
                        break search
                    }
                    if matches(i + di, j + dj, probe) {
                        found = (di, dj)
                        break search
                    }
                }
            }
            }
            if let (di, dj) = found {
                i += di
                j += dj
            } else {
                // Большая вставка или выброс: идём вперёд по обоим, пропорция длин.
                i += 1
                j += 1
            }
        }
        self.segments = segments
    }

    /// Смещение старого текста → нового. Внутри правки — её начало в новом тексте.
    public func map(_ offset: Int) -> Int {
        guard !segments.isEmpty else {
            return oldLength == 0 ? 0 : min(newLength, offset * newLength / max(oldLength, 1))
        }
        var low = 0
        var high = segments.count - 1
        // Последний отрезок, начало которого не дальше смещения.
        while low < high {
            let mid = (low + high + 1) / 2
            if segments[mid].old <= offset { low = mid } else { high = mid - 1 }
        }
        let segment = segments[low]
        if offset < segment.old { return min(segment.new, newLength) }
        if offset < segment.old + segment.length { return segment.new + (offset - segment.old) }
        // В правке после отрезка: её начало в новом тексте.
        return min(segment.new + segment.length, newLength)
    }

    /// Обратное соответствие.
    public var inverse: TextOffsetMap {
        TextOffsetMap(segments: segments.map { Segment(old: $0.new, new: $0.old, length: $0.length) },
                      oldLength: newLength, newLength: oldLength)
    }

    init(segments: [Segment], oldLength: Int, newLength: Int) {
        self.segments = segments
        self.oldLength = oldLength
        self.newLength = newLength
    }
}
