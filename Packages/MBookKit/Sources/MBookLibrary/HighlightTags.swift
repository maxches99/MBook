import Foundation

/// Теги цитат (ADR-072): «#философия», «любовь», «к перечитыванию». Тег хранится так,
/// как его написали, а сравнивается по ключу — без регистра, поэтому «Любовь» и
/// «любовь» — один тег.
public enum HighlightTags {
    /// Длиннее — уже не тег, а заметка.
    public static let maxLength = 60

    /// Тег как его хранить: без «#» в начале, без пробелов по краям, пробелы внутри —
    /// по одному. Пустое — не тег.
    public static func clean(_ raw: String) -> String? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while text.hasPrefix("#") {
            text = String(text.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let words = text.split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty else { return nil }
        return String(words.joined(separator: " ").prefix(maxLength)).trimmingCharacters(in: .whitespaces)
    }

    /// Ключ для сравнения: чистый тег в нижнем регистре.
    public static func key(_ tag: String) -> String {
        (clean(tag) ?? "").lowercased()
    }

    /// Набор тегов: чистые, без повторов по ключу (остаётся первое написание), по
    /// порядку ключей — так у одной цитаты на разных устройствах один и тот же список.
    public static func normalized(_ tags: [String]) -> [String] {
        var seen: Set<String> = []
        var result: [String] = []
        for raw in tags {
            guard let tag = clean(raw) else { continue }
            if seen.insert(tag.lowercased()).inserted { result.append(tag) }
        }
        return result.sorted { ($0.lowercased(), $0) < ($1.lowercased(), $1) }
    }

    /// Теги из строки ввода: через запятую, точку с запятой, с новой строки или с «#»
    /// перед каждым («#война #мир»). «C#» не режется: «#» делит, только если перед ним
    /// пробел или начало строки.
    public static func parse(_ input: String) -> [String] {
        let marked = input.replacingOccurrences(of: #"(^|\s)#"#, with: "$1,", options: .regularExpression)
        return normalized(marked.components(separatedBy: CharacterSet(charactersIn: ",;\n")))
    }

    /// Тег со счётчиком цитат — для списка тегов библиотеки и подсказок.
    public struct Count: Hashable, Sendable, Identifiable {
        public let name: String
        public let count: Int
        public var key: String { HighlightTags.key(name) }
        public var id: String { key }

        public init(name: String, count: Int) {
            self.name = name
            self.count = count
        }
    }

    /// Сколько цитат с каждым тегом. Написание — самое частое (при равенстве — первое
    /// по алфавиту); порядок — по числу цитат, потом по алфавиту.
    public static func counts(_ highlights: some Sequence<Highlight>) -> [Count] {
        var spellings: [String: [String: Int]] = [:]
        for highlight in highlights {
            for tag in highlight.tags { spellings[key(tag), default: [:]][tag, default: 0] += 1 }
        }
        return spellings.values.map { names in
            let name = names.max { ($0.value, $1.key) < ($1.value, $0.key) }!.key
            return Count(name: name, count: names.values.reduce(0, +))
        }
        .sorted { ($1.count, $0.name.lowercased()) < ($0.count, $1.name.lowercased()) }
    }

    /// Подсказки при вводе: известные теги, которые начинаются с введённого (или
    /// содержат его), кроме уже стоящих у цитаты; частые — первыми.
    public static func suggestions(for input: String, known: [Count], excluding: [String], limit: Int = 8) -> [String] {
        let typed = key(input)
        let taken = Set(excluding.map(key))
        let pool = known.filter { !taken.contains($0.key) }
        guard !typed.isEmpty else { return Array(pool.prefix(limit).map(\.name)) }
        let starts = pool.filter { $0.key.hasPrefix(typed) }
        let contains = pool.filter { !$0.key.hasPrefix(typed) && $0.key.contains(typed) }
        return Array((starts + contains).prefix(limit).map(\.name))
    }
}

extension LibraryStore {
    /// Все теги цитат на полке с числом цитат.
    public func highlightTagCounts() async -> [HighlightTags.Count] {
        var highlights: [Highlight] = []
        for book in await books() { highlights += annotations(for: book.id).highlights }
        return HighlightTags.counts(highlights)
    }

    /// Цитаты с тегом со всей полки: по книгам (свежие книги — первыми), внутри — по порядку чтения.
    public func highlights(taggedWith tag: String) async -> [(book: BookRecord, highlight: Highlight)] {
        let key = HighlightTags.key(tag)
        var result: [(book: BookRecord, highlight: Highlight)] = []
        for book in await books() {
            for highlight in annotations(for: book.id).sortedHighlights where highlight.tagKeys.contains(key) {
                result.append((book, highlight))
            }
        }
        return result
    }
}
