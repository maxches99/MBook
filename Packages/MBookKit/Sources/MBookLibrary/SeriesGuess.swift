import Foundation

/// Серия и номер выпуска по имени файла — для комиксов без ComicInfo.xml, которые
/// добавили пачкой (ADR-115): «One Piece v01.cbz», «Берсерк - Глава 012.cbz»,
/// «[Группа] Name Vol.02 Ch.015 (2004).cbz».
public enum SeriesGuess {
    public struct Guess: Equatable, Sendable {
        public var series: String
        public var number: Double
    }

    /// Слова перед номером: том, глава, выпуск. Глава важнее тома: у «Vol.02 Ch.015» номер — 15.
    private static let chapterMarks = ["chapter", "chap", "ch", "c", "глава", "гл", "issue", "episode", "ep", "#", "№", "выпуск", "вып"]
    private static let volumeMarks = ["volume", "vol", "v", "том", "т", "book", "книга", "part", "часть"]

    public static func parse(_ fileName: String) -> Guess? {
        var name = (fileName as NSString).deletingPathExtension
        // Подписи сканлейтеров и годы в скобках — не часть названия.
        name = name.replacingOccurrences(of: #"\[[^\]]*\]|\([^)]*\)|\{[^}]*\}"#, with: " ", options: .regularExpression)
        name = name.replacingOccurrences(of: "_", with: " ")
        let marks = (chapterMarks + volumeMarks).map(NSRegularExpression.escapedPattern(for:)).joined(separator: "|")
        // Номер с необязательной меткой перед ним; метка — отдельным словом или вплотную к номеру.
        let pattern = #"(?:(?<![\p{L}])("# + marks + #")\.?\s*)?(\d+(?:\.\d+)?)(?![\p{L}\d])"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
        let text = name as NSString
        let matches = regex.matches(in: name, range: NSRange(location: 0, length: text.length))
        guard !matches.isEmpty else { return nil }

        func mark(_ match: NSTextCheckingResult) -> String? {
            match.range(at: 1).location == NSNotFound ? nil : text.substring(with: match.range(at: 1)).lowercased()
        }
        // Номер выпуска: последний с меткой главы, иначе последний с меткой тома, иначе последнее число.
        let chosen = matches.last { mark($0).map(chapterMarks.contains) == true }
            ?? matches.last { mark($0).map(volumeMarks.contains) == true }
            ?? matches.last!
        guard let number = Double(text.substring(with: chosen.range(at: 2))) else { return nil }
        // Название — всё до первого номера с меткой (или до выбранного), без разделителей по краям.
        let first = matches.first { mark($0) != nil } ?? chosen
        let series = text.substring(to: first.range.location)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: " -–—.,:#№").union(.whitespaces))
        guard series.contains(where: \.isLetter) else { return nil }
        return Guess(series: series, number: number)
    }

    /// Пачка файлов без серии: серия тем, у кого угаданное название совпало хотя бы у двух.
    /// Одиночка не получает серию по догадке — «Сто лет 1.cbz» мог быть и просто книгой.
    public static func assign(_ files: [(id: UUID, fileName: String)]) -> [UUID: Guess] {
        var groups: [String: [(UUID, Guess)]] = [:]
        for file in files {
            guard let guess = parse(file.fileName), let key = Shelf.seriesKey(guess.series) else { continue }
            groups[key, default: []].append((file.id, guess))
        }
        var result: [UUID: Guess] = [:]
        for members in groups.values where members.count > 1 {
            let name = members[0].1.series
            for (id, guess) in members { result[id] = Guess(series: name, number: guess.number) }
        }
        return result
    }
}
