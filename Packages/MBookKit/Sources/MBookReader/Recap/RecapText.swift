import CryptoKit
import Foundation
import MBookLibrary
import MBookTypeset

/// Место чтения — граница, дальше которой пересказ и ответы не заглядывают.
/// Смещение — в знаках UTF-16 текста главы без переносов, как у `ReadingLocator`;
/// всё, что строго до него, прочитано.
public struct RecapLimit: Sendable, Hashable {
    public var spineIndex: Int
    public var offset: Int
    /// Читают по маршруту (ADR-108): прочитано только пройденное по нему, а не всё
    /// до места в порядке книги. nil — обычный порядок.
    public var route: RouteCoverage?

    public init(spineIndex: Int, offset: Int, route: RouteCoverage? = nil) {
        self.spineIndex = spineIndex
        self.offset = max(0, offset)
        self.route = route
    }
}

/// Сколько текста класть в один запрос. Окно модели ~4 тыс. токенов на всё:
/// инструкции, материал и ответ. Латиница и кириллица — 3–4 знака на токен,
/// иероглифы — около одного, для них всё втрое меньше.
public struct RecapBudget: Sendable, Equatable {
    /// Кусок главы для одного конспекта.
    public var chunk: Int
    /// Материал для сведения конспектов или итогового пересказа.
    public var input: Int
    /// Последние знаки перед местом чтения — «на чём остановились».
    public var tail: Int
    /// Выдержки из книги для ответа на вопрос.
    public var fragments: Int
    /// Конспекты в ответе на вопрос.
    public var summaries: Int

    public init(chunk: Int = 3000, input: Int = 5000, tail: Int = 600, fragments: Int = 3200, summaries: Int = 1200) {
        self.chunk = chunk
        self.input = input
        self.tail = tail
        self.fragments = fragments
        self.summaries = summaries
    }

    public static func forLanguage(_ code: String) -> RecapBudget {
        guard RecapLanguages.isDense(code) else { return RecapBudget() }
        return RecapBudget(chunk: 1000, input: 1700, tail: 300, fragments: 1100, summaries: 400)
    }

    /// Вдвое меньше — когда модель всё же сказала, что не влезло.
    var halved: RecapBudget {
        RecapBudget(chunk: max(chunk / 2, 200), input: max(input / 2, 400), tail: tail / 2,
                    fragments: max(fragments / 2, 300), summaries: summaries / 2)
    }
}

/// Нарезка текста: сначала обрезаем по месту чтения, потом режем на куски по
/// абзацам и предложениям. Граница — главное обещание: ни одного знака после
/// места чтения не уходит дальше этого файла.
public enum RecapText {
    public struct Chunk: Sendable, Equatable {
        public let spineIndex: Int
        /// Диапазон в тексте главы, UTF-16.
        public let range: NSRange
        public let text: String
        /// Отпечаток текста — ключ конспекта в кэше.
        public var hash: String { RecapText.hash(text) }
    }

    /// Прочитанная часть главы: вся глава до места чтения, часть — в главе
    /// с местом чтения, nil — глава ещё впереди.
    public static func readPart(of text: String, spineIndex: Int, limit: RecapLimit) -> String? {
        if let route = limit.route { return route.readPart(of: text, spine: spineIndex) }
        if spineIndex < limit.spineIndex { return text }
        guard spineIndex == limit.spineIndex else { return nil }
        return prefix(text, utf16: limit.offset)
    }

    /// Начало строки длиной не больше `length` в UTF-16. Суррогатную пару
    /// не рвём: лучше на знак меньше, чем на знак дальше.
    public static func prefix(_ text: String, utf16 length: Int) -> String {
        let utf16 = text.utf16
        guard length < utf16.count else { return text }
        var index = utf16.index(utf16.startIndex, offsetBy: max(length, 0))
        while index > utf16.startIndex, String.Index(index, within: text) == nil {
            index = utf16.index(before: index)
        }
        return String(text[..<index])
    }

    /// Куски не длиннее `size` (UTF-16), по возможности по абзацу, затем по концу
    /// предложения, затем по пробелу. Хвост до полутора размеров не отрезаем
    /// отдельным обрывком. Пустые куски выбрасываются.
    public static func chunks(of text: String, spineIndex: Int, size: Int) -> [Chunk] {
        let string = text as NSString
        let length = string.length
        let size = max(size, 50)
        var result: [Chunk] = []
        var start = 0
        while start < length {
            var end: Int
            if length - start <= size + size / 2 {
                end = length
            } else {
                end = breakPoint(in: string, from: start, size: size)
            }
            let range = NSRange(location: start, length: end - start)
            let piece = string.substring(with: range)
            if !piece.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                result.append(Chunk(spineIndex: spineIndex, range: range, text: piece))
            }
            start = end
        }
        return result
    }

    /// Где резать кусок: последний перевод строки во второй половине окна,
    /// иначе конец предложения, иначе пробел, иначе — ровно по размеру.
    static func breakPoint(in string: NSString, from start: Int, size: Int) -> Int {
        let window = NSRange(location: start + size / 2, length: size - size / 2)
        let newline = string.rangeOfCharacter(from: .newlines, options: .backwards, range: window)
        if newline.location != NSNotFound { return newline.location + 1 }
        for mark in [". ", "! ", "? ", "… ", ".» ", "!» ", "?» "] {
            let found = string.range(of: mark, options: .backwards, range: window)
            if found.location != NSNotFound { return found.location + found.length }
        }
        let space = string.range(of: " ", options: .backwards, range: window)
        if space.location != NSNotFound { return space.location + 1 }
        var end = start + size
        // Не посреди суррогатной пары.
        if end < string.length, UTF16.isTrailSurrogate(string.character(at: end)) { end -= 1 }
        return end
    }

    /// Последние `length` знаков — с начала слова.
    public static func tail(_ text: String, length: Int) -> String {
        let string = text as NSString
        guard string.length > length else { return text }
        var start = string.length - length
        let space = string.range(of: " ", range: NSRange(location: start, length: min(80, string.length - start)))
        if space.location != NSNotFound { start = space.location + 1 }
        if UTF16.isTrailSurrogate(string.character(at: start)) { start += 1 }
        return "…" + string.substring(from: start)
    }

    static func hash(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).prefix(10).map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - Выдержки для вопроса

/// Что показать модели, чтобы она ответила на вопрос: места прочитанного текста,
/// где встречаются слова вопроса. Имена из «Имён» весят больше обычных слов,
/// первое появление имени — ещё больше: обычно там героя и представляют.
public enum QuestionContext {
    public struct Keyword: Sendable, Equatable {
        /// Основа в нижнем регистре — ищем её с начала слова.
        public let stem: String
        public let weight: Int
        public let isName: Bool
    }

    public struct Fragment: Sendable, Equatable {
        public let spineIndex: Int
        public let range: NSRange
        public let text: String
    }

    /// Вопросительные и служебные слова: по ним искать бессмысленно.
    static let stopwords: Set<String> = [
        "кто", "такой", "такая", "такое", "такие", "почему", "зачем", "когда", "откуда", "куда", "где", "что", "чем",
        "какой", "какая", "какое", "какие", "каким", "этот", "этого", "этой", "тот", "того", "было", "была", "были",
        "будет", "есть", "него", "неё", "нее", "них", "она", "они", "оно", "его", "её", "так", "этом", "книге", "книги",
        "сделал", "сделала", "известно", "расскажи", "напомни", "объясни", "почему-то",
        "who", "whom", "whose", "what", "why", "when", "where", "which", "how", "does", "did", "was", "were", "is",
        "are", "the", "this", "that", "about", "tell", "remind", "explain", "known", "have", "has", "had", "with",
        "from", "into", "him", "her", "his", "they", "them", "book",
    ]

    public static func keywords(in question: String, names: [NameIndex.Entry]) -> [Keyword] {
        let nameStems = names.map { $0.stem.lowercased() }
        var result: [Keyword] = []
        var isFirst = true
        let words = question.split { !$0.isLetter && $0 != "-" && $0 != "’" && $0 != "'" }.map(String.init)
        for word in words {
            defer { isFirst = false }
            let lower = word.lowercased()
            guard word.count >= 3, !stopwords.contains(lower) else { continue }
            let stem = BookSearch.stem(word).lowercased()
            guard stem.count >= 3, !result.contains(where: { $0.stem == stem }) else { continue }
            if let name = nameStems.first(where: { stem.hasPrefix($0) || $0.hasPrefix(stem) }) {
                // Основа из индекса имён — она сводит падежи вместе.
                let chosen = name.count <= stem.count ? name : stem
                if !result.contains(where: { $0.stem == chosen }) {
                    result.append(Keyword(stem: chosen, weight: 3, isName: true))
                }
            } else if !isFirst, word.first?.isUppercase == true {
                result.append(Keyword(stem: stem, weight: 2, isName: true))
            } else if word.count >= 4 {
                result.append(Keyword(stem: stem, weight: 1, isName: false))
            }
        }
        return result
    }

    /// Выдержки из уже прочитанного: `chapters` — тексты глав, обрезанные по месту
    /// чтения (см. `RecapText.readPart`). Окно вокруг совпадения — `radius` знаков
    /// в обе стороны, с выравниванием по словам; соседние окна склеиваются.
    /// Берём самые весомые, пока влезают в `budget`, и отдаём в порядке книги.
    public static func fragments(
        for keywords: [Keyword], in chapters: [(spine: Int, text: String)], budget: Int, radius: Int = 300
    ) -> [Fragment] {
        guard !keywords.isEmpty, budget > 0 else { return [] }
        // Окно не шире четверти бюджета, склейка — не шире трёх радиусов:
        // имя героя встречается на каждой странице, и склеенное «окно» иначе
        // разрослось бы на всю главу и не влезло никуда.
        let radius = min(radius, max(budget / 4, 60))
        let maxWindow = min(radius * 3, budget)
        struct Window {
            var spine: Int
            var range: NSRange
            var keywords: Set<Int>
            var firstOf: Set<Int> = []
        }
        var windows: [Window] = []
        var seen: Set<Int> = []
        for chapter in chapters {
            let text = chapter.text as NSString
            var local: [Window] = []
            for (index, keyword) in keywords.enumerated() {
                var from = 0
                while from < text.length {
                    let found = text.range(of: keyword.stem, options: [.caseInsensitive, .diacriticInsensitive],
                                           range: NSRange(location: from, length: text.length - from))
                    guard found.location != NSNotFound else { break }
                    from = found.location + found.length
                    if found.location > 0, let scalar = UnicodeScalar(text.character(at: found.location - 1)),
                       CharacterSet.letters.contains(scalar) { continue }
                    let start = max(0, found.location - radius)
                    let end = min(text.length, found.location + found.length + radius)
                    var window = Window(spine: chapter.spine, range: NSRange(location: start, length: end - start), keywords: [index])
                    if !seen.contains(index) {
                        seen.insert(index)
                        window.firstOf.insert(index)
                    }
                    local.append(window)
                }
            }
            // Склеиваем пересекающиеся окна главы.
            local.sort { $0.range.location < $1.range.location }
            for var window in local {
                if var last = windows.last, last.spine == window.spine,
                   window.range.location <= last.range.location + last.range.length {
                    let lastEnd = last.range.location + last.range.length
                    let end = max(lastEnd, window.range.location + window.range.length)
                    if end - last.range.location <= maxWindow || end == lastEnd {
                        last.range = NSRange(location: last.range.location, length: end - last.range.location)
                        last.keywords.formUnion(window.keywords)
                        last.firstOf.formUnion(window.firstOf)
                        windows[windows.count - 1] = last
                    } else {
                        // Слишком широко — следующее окно начинается там, где кончилось прежнее.
                        window.range = NSRange(location: lastEnd, length: end - lastEnd)
                        windows.append(window)
                    }
                } else {
                    windows.append(window)
                }
            }
        }
        guard !windows.isEmpty else { return [] }

        // Вес: разные слова вопроса в одном окне, первое появление имени,
        // и чуть-чуть — свежесть: недавнее важнее давнего.
        func score(_ window: Window, order: Int) -> Double {
            var value = 0.0
            for index in window.keywords { value += Double(keywords[index].weight) }
            for index in window.firstOf where keywords[index].isName { value += 2 }
            if window.keywords.count > 1 { value += Double(window.keywords.count) }
            value += Double(order) / Double(max(windows.count, 1))
            return value
        }
        let ranked = windows.enumerated().sorted { score($0.element, order: $0.offset) > score($1.element, order: $1.offset) }
        var chosen: [(order: Int, window: Window)] = []
        var used = 0
        for (order, window) in ranked {
            guard used + window.range.length <= budget else { continue }
            used += window.range.length
            chosen.append((order, window))
        }
        let texts = Dictionary(chapters.map { ($0.spine, $0.text as NSString) }, uniquingKeysWith: { first, _ in first })
        return chosen.sorted { $0.order < $1.order }.compactMap { _, window in
            guard let text = texts[window.spine] else { return nil }
            let range = trimmedToWords(window.range, in: text)
            return Fragment(spineIndex: window.spine, range: range, text: text.substring(with: range))
        }
    }

    /// Окно без обрывков слов по краям.
    static func trimmedToWords(_ range: NSRange, in text: NSString) -> NSRange {
        var start = range.location
        var end = range.location + range.length
        if start > 0 {
            let space = text.rangeOfCharacter(from: .whitespacesAndNewlines, range: NSRange(location: start, length: min(40, end - start)))
            if space.location != NSNotFound { start = space.location + 1 }
        }
        if end < text.length {
            let space = text.rangeOfCharacter(from: .whitespacesAndNewlines, options: .backwards,
                                              range: NSRange(location: max(start, end - 40), length: end - max(start, end - 40)))
            if space.location != NSNotFound { end = space.location }
        }
        return end > start ? NSRange(location: start, length: end - start) : range
    }
}
