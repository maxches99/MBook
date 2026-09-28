import Foundation

/// Выравнивание текста книги с распознанной речью аудиокниги.
///
/// Распознаватель ошибается (окончания, редкие имена, числа), чтец пропускает
/// и добавляет (вступление «от издателя», титры между треками), а в тексте есть
/// то, чего никто не читал (титульный лист, примечания). Поэтому сравнение
/// нечёткое и в два шага:
/// 1. Якоря — слова, которые встречаются в куске текста и в куске речи ровно по
///    одному разу и совпадают вместе с соседом. Из них берётся самая длинная
///    возрастающая цепочка: якорь «не на своём месте» в неё не попадает. Между
///    якорями — снова якоря, уже по меньшему куску, пока куски не станут малы.
/// 2. Между якорями — динамическое программирование: самая «тяжёлая» общая
///    подпоследовательность со сходством слов (точное, по основе, с опечаткой).
///
/// Итог — время каждого предложения текста; куски текста, которых в речи нет,
/// в карту не попадают.
public enum AudioAligner {
    /// Глава текста: её текст без переносов и предложения в нём.
    public struct Chapter: Sendable {
        public var spine: Int
        public var text: String
        public var sentences: [NSRange]

        public init(spine: Int, text: String, sentences: [NSRange]) {
            self.spine = spine
            self.text = text
            self.sentences = sentences
        }
    }

    public struct Result: Sendable {
        public var sentences: [AudioSyncMap.Sentence]
        /// Доля слов текста, найденных в речи.
        public var coverage: Double
    }

    /// Средняя длительность слова — для предложений у самого края сопоставленного.
    static let secondsPerToken = 0.35
    /// Столько несовпавших слов подряд при почти пустой речи между ними — это
    /// текст, которого в аудио нет.
    static let skippedRun = 20

    public static func align(chapters: [Chapter], words: [RecognizedWord], locale: Locale) -> Result {
        var vocabulary = Vocabulary()
        let numbers = NumberWords(locale: locale)

        // Текст: слова с главой, местом и номером предложения.
        var textIDs: [Int32] = []
        var textSentence: [Int32] = []
        var sentences: [(spine: Int, range: NSRange)] = []
        for chapter in chapters {
            let ordered = chapter.sentences.sorted { $0.location < $1.location }
            let base = sentences.count
            sentences.append(contentsOf: ordered.map { (chapter.spine, $0) })
            var cursor = 0
            for token in Tokenizer.tokens(in: chapter.text, numbers: numbers) {
                while cursor + 1 < ordered.count, ordered[cursor + 1].location <= token.location { cursor += 1 }
                guard !ordered.isEmpty, ordered[cursor].location <= token.location else { continue }
                textIDs.append(vocabulary.id(token.key))
                textSentence.append(Int32(base + cursor))
            }
        }

        // Речь: слова распознавателя; составное слово («по-своему», «1812-м») —
        // несколько слов с поровну поделённым временем.
        var recIDs: [Int32] = []
        var recStart: [Double] = []
        var recEnd: [Double] = []
        for word in words.sorted(by: { $0.start < $1.start }) {
            let tokens = Tokenizer.tokens(in: word.text, numbers: numbers)
            guard !tokens.isEmpty else { continue }
            let step = max(word.end - word.start, 0) / Double(tokens.count)
            for (index, token) in tokens.enumerated() {
                recIDs.append(vocabulary.id(token.key))
                recStart.append(word.start + step * Double(index))
                recEnd.append(word.start + step * Double(index + 1))
            }
        }

        guard !textIDs.isEmpty, !recIDs.isEmpty else { return Result(sentences: [], coverage: 0) }

        var matcher = Matcher(text: textIDs, rec: recIDs, vocabulary: vocabulary)
        matcher.align(0..<textIDs.count, 0..<recIDs.count, depth: 0)
        matcher.dropIsolated()
        let match = matcher.match

        let times = tokenTimes(match: match, sentence: textSentence, recStart: recStart, recEnd: recEnd)
        var result: [AudioSyncMap.Sentence] = []
        var index = 0
        while index < textIDs.count {
            let sentence = Int(textSentence[index])
            var first: Double?
            var last: Double?
            while index < textIDs.count, Int(textSentence[index]) == sentence {
                if let time = times[index] {
                    if first == nil { first = time }
                    last = time
                }
                index += 1
            }
            guard let first, let last else { continue }
            let start = max(first, result.last?.start ?? 0)
            let place = sentences[sentence]
            result.append(AudioSyncMap.Sentence(
                spine: place.spine, offset: place.range.location, length: place.range.length,
                start: start, end: max(last + secondsPerToken, start)
            ))
        }
        // Конец предложения — начало следующего, если оно рядом: подсветка не гаснет
        // в паузе между ними.
        for index in result.indices.dropLast() where result[index + 1].start - result[index].end < 2 {
            result[index].end = max(result[index + 1].start, result[index].start)
        }
        let matched = match.reduce(0) { $0 + ($1 >= 0 ? 1 : 0) }
        return Result(sentences: result, coverage: Double(matched) / Double(textIDs.count))
    }

    /// Время каждого слова текста: у найденных — когда оно прозвучало, между
    /// найденными — пропорционально, а длинный кусок без речи — нет времени (его не читали).
    static func tokenTimes(match: [Int32], sentence: [Int32], recStart: [Double], recEnd: [Double]) -> [Double?] {
        var times = [Double?](repeating: nil, count: match.count)
        let matched = match.indices.filter { match[$0] >= 0 }
        guard let firstMatch = matched.first, let lastMatch = matched.last else { return times }
        for i in matched { times[i] = recStart[Int(match[i])] }

        for (a, b) in zip(matched, matched.dropFirst()) where b - a > 1 {
            let run = b - a - 1
            let heard = Int(match[b]) - Int(match[a]) - 1
            if run > skippedRun, Double(heard) < Double(run) * 0.25 { continue }
            let from = recStart[Int(match[a])], to = recStart[Int(match[b])]
            for i in (a + 1)..<b { times[i] = from + (to - from) * Double(i - a) / Double(b - a) }
        }
        // Края: слова того же предложения, что первое и последнее найденные, — по
        // средней длительности слова. Всё, что раньше и позже, — текст, которого в
        // звуке нет (титульный лист, примечания), даже если чтец что-то говорил до
        // начала: вступление «от издателя» с ним не совпадает.
        let head = recStart[Int(match[firstMatch])]
        var i = firstMatch - 1
        while i >= 0, sentence[i] == sentence[firstMatch], firstMatch - i <= skippedRun {
            times[i] = max(0, head - Double(firstMatch - i) * secondsPerToken)
            i -= 1
        }
        let tail = recStart[Int(match[lastMatch])]
        let end = recEnd.last ?? tail
        i = lastMatch + 1
        while i < match.count, sentence[i] == sentence[lastMatch], i - lastMatch <= skippedRun {
            times[i] = min(end, tail + Double(i - lastMatch) * secondsPerToken)
            i += 1
        }
        return times
    }
}

// MARK: - Слова

extension AudioAligner {
    /// Слово в сравнимом виде: строчные, без ударений и «ё», без апострофов.
    public static func normalize(_ word: String) -> String {
        word.lowercased()
            .folding(options: [.diacriticInsensitive, .widthInsensitive], locale: nil)
            .replacingOccurrences(of: "'", with: "")
            .replacingOccurrences(of: "\u{2019}", with: "")
    }

    /// Слова строки в сравнимом виде — для проверок и отладки.
    public static func keys(in text: String, locale: Locale) -> [String] {
        Tokenizer.tokens(in: text, numbers: NumberWords(locale: locale)).map(\.key)
    }

    struct Token {
        var key: String
        var location: Int
    }

    /// Числа — словами: распознаватель пишет «1812», а в книге бывает «тысяча
    /// восемьсот двенадцатом» (и наоборот). Обе стороны разворачиваются одинаково,
    /// окончания потом прощает нечёткое сравнение.
    final class NumberWords {
        private let formatter: NumberFormatter
        private var cache: [String: [String]] = [:]

        init(locale: Locale) {
            formatter = NumberFormatter()
            formatter.locale = locale
            formatter.numberStyle = .spellOut
        }

        func words(_ digits: String) -> [String] {
            if let cached = cache[digits] { return cached }
            var result = [digits]
            if digits.count <= 9, let value = Int(digits), let spelled = formatter.string(from: NSNumber(value: value)) {
                let parts = spelled.components(separatedBy: CharacterSet.alphanumerics.inverted)
                    .filter { !$0.isEmpty }
                    .map(AudioAligner.normalize)
                if !parts.isEmpty { result = parts }
            }
            cache[digits] = result
            return result
        }
    }

    enum Tokenizer {
        private static let wordCharacters = CharacterSet.alphanumerics
        private static let apostrophes: Set<Unicode.Scalar> = ["'", "\u{2019}"]
        /// Невидимое внутри слова: мягкий перенос и символы нулевой ширины.
        private static let invisible: Set<Unicode.Scalar> = ["\u{00AD}", "\u{200B}", "\u{200C}", "\u{200D}", "\u{2060}"]

        /// Слова — непрерывные буквы и цифры. Дефис делит слово: «по-своему» — два
        /// слова и в тексте, и в речи. Короткое окончание после числа («12-м», «1990-х»)
        /// отбрасывается — его и так нет в записи цифрами.
        static func tokens(in text: String, numbers: NumberWords) -> [Token] {
            var raw: [(word: String, location: Int, end: Int, isNumber: Bool)] = []
            var current = String.UnicodeScalarView()
            var start = 0
            var offset = 0
            let scalars = Array(text.unicodeScalars)
            // Что стоит в UTF-16 позиции сразу за словом — для «12-м».
            var hyphenAfter: Set<Int> = []

            func flush() {
                guard !current.isEmpty else { return }
                let word = String(current)
                current.removeAll()
                let isNumber = word.unicodeScalars.allSatisfy { CharacterSet.decimalDigits.contains($0) }
                raw.append((word, start, offset, isNumber))
            }

            for (index, scalar) in scalars.enumerated() {
                defer { offset += scalar.utf16.count }
                if wordCharacters.contains(scalar) {
                    if current.isEmpty { start = offset }
                    current.append(scalar)
                } else if invisible.contains(scalar), !current.isEmpty {
                    continue
                } else if apostrophes.contains(scalar), !current.isEmpty,
                          index + 1 < scalars.count, wordCharacters.contains(scalars[index + 1]) {
                    continue
                } else {
                    flush()
                    if scalar == "-" { hyphenAfter.insert(offset) }
                }
            }
            flush()

            var result: [Token] = []
            for (index, token) in raw.enumerated() {
                if index > 0, !token.isNumber, token.word.count <= 3 {
                    let previous = raw[index - 1]
                    if previous.isNumber, token.location == previous.end + 1, hyphenAfter.contains(previous.end) { continue }
                }
                if token.isNumber {
                    for word in numbers.words(token.word) { result.append(Token(key: word, location: token.location)) }
                } else {
                    let key = AudioAligner.normalize(token.word)
                    if !key.isEmpty { result.append(Token(key: key, location: token.location)) }
                }
            }
            return result
        }
    }

    /// Словарь: слово → номер. Сравнение номеров быстрое, строки — только когда
    /// номера разные, а первая буква одна.
    struct Vocabulary {
        private var ids: [String: Int32] = [:]
        private(set) var words: [[Unicode.Scalar]] = []

        mutating func id(_ key: String) -> Int32 {
            if let id = ids[key] { return id }
            let id = Int32(words.count)
            ids[key] = id
            words.append(Array(key.unicodeScalars))
            return id
        }
    }

    /// Насколько похожи слова: 1 — одно и то же, меньше — та же основа или опечатка,
    /// 0 — разные слова.
    static func similarity(_ a: [Unicode.Scalar], _ b: [Unicode.Scalar]) -> Float {
        if a == b { return 1 }
        let shorter = min(a.count, b.count)
        guard shorter >= 3, a[0] == b[0] else { return 0 }
        var prefix = 0
        while prefix < shorter, a[prefix] == b[prefix] { prefix += 1 }
        // Та же основа, другое окончание: «француженкою» и «француженка».
        if prefix >= 4, prefix >= shorter - 3 { return 0.8 }
        guard shorter >= 4, abs(a.count - b.count) <= 2 else { return 0 }
        let distance = editDistance(a, b, limit: 2)
        if distance <= 1 { return 0.7 }
        if distance == 2, shorter >= 7 { return 0.6 }
        return 0
    }

    /// Расстояние Левенштейна, но не больше `limit + 1` — дальше неинтересно.
    static func editDistance(_ a: [Unicode.Scalar], _ b: [Unicode.Scalar], limit: Int) -> Int {
        if abs(a.count - b.count) > limit { return limit + 1 }
        var previous = Array(0...b.count)
        var current = [Int](repeating: 0, count: b.count + 1)
        for i in 1...a.count {
            current[0] = i
            var best = current[0]
            for j in 1...b.count {
                let cost = a[i - 1] == b[j - 1] ? 0 : 1
                current[j] = min(previous[j] + 1, current[j - 1] + 1, previous[j - 1] + cost)
                best = min(best, current[j])
            }
            if best > limit { return limit + 1 }
            swap(&previous, &current)
        }
        return previous[b.count]
    }
}

// MARK: - Сопоставление

extension AudioAligner {
    struct Matcher {
        let text: [Int32]
        let rec: [Int32]
        let vocabulary: Vocabulary
        /// Для каждого слова текста — номер слова речи или -1.
        var match: [Int32]
        private var cache: [Int64: Float] = [:]

        /// Кусок, который сравниваем целиком; больше — сначала ищем якоря.
        static let fullCells = 2_500_000
        /// Кусок без якорей сравниваем полосой вдоль диагонали такой площади.
        static let bandCells = 6_000_000

        init(text: [Int32], rec: [Int32], vocabulary: Vocabulary) {
            self.text = text
            self.rec = rec
            self.vocabulary = vocabulary
            match = [Int32](repeating: -1, count: text.count)
        }

        mutating func score(_ a: Int32, _ b: Int32) -> Float {
            if a == b { return weight(a) }
            let left = vocabulary.words[Int(a)], right = vocabulary.words[Int(b)]
            guard let l = left.first, let r = right.first, l == r else { return 0 }
            let key = Int64(a) << 32 | Int64(b)
            if let cached = cache[key] { return cached }
            let value = AudioAligner.similarity(left, right) * min(weight(a), weight(b))
            cache[key] = value
            return value
        }

        /// Короткие слова («и», «в», «не») встречаются всюду — их совпадение весит меньше.
        private func weight(_ id: Int32) -> Float {
            vocabulary.words[Int(id)].count <= 2 ? 0.4 : 1
        }

        mutating func align(_ t: Range<Int>, _ r: Range<Int>, depth: Int) {
            guard !t.isEmpty, !r.isEmpty else { return }
            if t.count * r.count <= Self.fullCells {
                compare(t, r, band: nil)
                return
            }
            let found = anchors(t, r, minLength: depth == 0 ? 4 : 3)
            guard !found.isEmpty, depth < 12 else {
                compare(t, r, band: max(Self.bandCells / t.count / 2, 64))
                return
            }
            var ti = t.lowerBound, ri = r.lowerBound
            for (i, j) in found {
                match[i] = Int32(j)
                align(ti..<i, ri..<j, depth: depth + 1)
                ti = i + 1
                ri = j + 1
            }
            align(ti..<t.upperBound, ri..<r.upperBound, depth: depth + 1)
        }

        /// Якоря куска: слова, единственные в нём и в тексте, и в речи, у которых
        /// совпадает и сосед. Из них — самая длинная цепочка в одном порядке.
        mutating func anchors(_ t: Range<Int>, _ r: Range<Int>, minLength: Int) -> [(Int, Int)] {
            var inText: [Int32: Int] = [:]
            for i in t { inText[text[i]] = inText[text[i]] == nil ? i : -1 }
            var inRec: [Int32: Int] = [:]
            for j in r { inRec[rec[j]] = inRec[rec[j]] == nil ? j : -1 }
            var pairs: [(Int, Int)] = []
            for (id, i) in inText where i >= 0 && vocabulary.words[Int(id)].count >= minLength {
                guard let j = inRec[id], j >= 0 else { continue }
                let before = i > t.lowerBound && j > r.lowerBound && score(text[i - 1], rec[j - 1]) > 0
                let after = i + 1 < t.upperBound && j + 1 < r.upperBound && score(text[i + 1], rec[j + 1]) > 0
                if before || after { pairs.append((i, j)) }
            }
            // Пары слов подряд, единственные в куске: в книге с небольшим словарём
            // (или в куске, где редкие слова кончились) их гораздо больше, чем
            // единственных слов.
            func bigram(_ ids: [Int32], _ k: Int) -> Int64 { Int64(ids[k]) << 32 | Int64(UInt32(bitPattern: ids[k + 1])) }
            var textPairs: [Int64: Int] = [:]
            for i in t.dropLast() { let key = bigram(text, i); textPairs[key] = textPairs[key] == nil ? i : -1 }
            var recPairs: [Int64: Int] = [:]
            for j in r.dropLast() { let key = bigram(rec, j); recPairs[key] = recPairs[key] == nil ? j : -1 }
            var seen = Set(pairs.map(\.0))
            for (key, i) in textPairs where i >= 0 && !seen.contains(i) {
                guard let j = recPairs[key], j >= 0,
                      vocabulary.words[Int(text[i])].count + vocabulary.words[Int(text[i + 1])].count >= 5 else { continue }
                pairs.append((i, j))
                seen.insert(i)
            }
            pairs.sort { $0.0 < $1.0 }
            return Self.longestIncreasing(pairs)
        }

        /// Самая длинная подпоследовательность, возрастающая по второму номеру.
        static func longestIncreasing(_ pairs: [(Int, Int)]) -> [(Int, Int)] {
            guard !pairs.isEmpty else { return [] }
            var tails: [Int] = []
            var previous = [Int](repeating: -1, count: pairs.count)
            for (index, pair) in pairs.enumerated() {
                var low = 0, high = tails.count
                while low < high {
                    let middle = (low + high) / 2
                    if pairs[tails[middle]].1 < pair.1 { low = middle + 1 } else { high = middle }
                }
                if low > 0 { previous[index] = tails[low - 1] }
                if low == tails.count { tails.append(index) } else { tails[low] = index }
            }
            var result: [(Int, Int)] = []
            var cursor = tails.last ?? -1
            while cursor >= 0 {
                result.append(pairs[cursor])
                cursor = previous[cursor]
            }
            return result.reversed()
        }

        /// Самая тяжёлая общая подпоследовательность куска. `band` — полуширина
        /// полосы вдоль диагонали (nil — весь прямоугольник).
        mutating func compare(_ t: Range<Int>, _ r: Range<Int>, band: Int?) {
            let n = t.count, m = r.count
            var lows = [Int](repeating: 1, count: n + 1)
            var highs = [Int](repeating: m, count: n + 1)
            if let band {
                for i in 1...n {
                    let center = Int((Double(i) * Double(m) / Double(n)).rounded())
                    lows[i] = max(1, center - band)
                    highs[i] = min(m, center + band)
                }
            }
            // Направления: 0 — совпадение, 1 — слово текста пропущено, 2 — слово речи пропущено.
            var offsets = [Int](repeating: 0, count: n + 2)
            for i in 1...n { offsets[i + 1] = offsets[i] + max(highs[i] - lows[i] + 1, 0) }
            var directions = [UInt8](repeating: 1, count: offsets[n + 1])
            let unreachable: Float = -1e9
            // Строка 0 — вся из нулей: пропустить начало речи ничего не стоит.
            var previous = [Float](repeating: 0, count: m + 1)
            var current = [Float](repeating: unreachable, count: m + 1)
            var previousLow = 1, previousHigh = m
            for i in 1...n {
                let low = lows[i], high = highs[i]
                func reachedBefore(_ k: Int) -> Bool { k == 0 || (k >= previousLow && k <= previousHigh) }
                current[0] = 0
                if low - 1 >= 1 { current[low - 1] = unreachable }
                let a = text[t.lowerBound + i - 1]
                if low <= high {
                    for j in low...high {
                        var best = reachedBefore(j) ? previous[j] : unreachable
                        var direction: UInt8 = 1
                        if current[j - 1] > best {
                            best = current[j - 1]
                            direction = 2
                        }
                        if reachedBefore(j - 1) {
                            let gain = score(a, rec[r.lowerBound + j - 1])
                            if gain > 0, previous[j - 1] + gain >= best {
                                best = previous[j - 1] + gain
                                direction = 0
                            }
                        }
                        current[j] = best
                        directions[offsets[i] + j - low] = direction
                    }
                }
                swap(&previous, &current)
                previousLow = low
                previousHigh = high
            }
            // Обратный ход от правого нижнего угла.
            var i = n, j = m
            while i > 0, j > 0 {
                guard j >= lows[i], j <= highs[i] else {
                    if j > highs[i] { j -= 1 } else { i -= 1 }
                    continue
                }
                switch directions[offsets[i] + j - lows[i]] {
                case 0:
                    match[t.lowerBound + i - 1] = Int32(r.lowerBound + j - 1)
                    i -= 1
                    j -= 1
                case 2: j -= 1
                default: i -= 1
                }
            }
        }

        /// Одиночные совпадения посреди несовпавшего — скорее случайность («и» в
        /// предисловии совпало с «и» во вступлении чтеца): соседей по времени у них нет.
        mutating func dropIsolated() {
            let matched = match.indices.filter { match[$0] >= 0 }
            var drop: [Int] = []
            for (k, i) in matched.enumerated() {
                let j = Int(match[i])
                var supported = false
                for other in [k - 2, k - 1, k + 1, k + 2] where matched.indices.contains(other) {
                    let oi = matched[other], oj = Int(match[oi])
                    if abs(oi - i) <= 4, abs((oj - j) - (oi - i)) <= 3 {
                        supported = true
                        break
                    }
                }
                if !supported { drop.append(i) }
            }
            // Если совпадений всего одно-два, выбрасывать нечего сравнивать — оставляем.
            guard matched.count > 3 else { return }
            for i in drop { match[i] = -1 }
        }
    }
}
