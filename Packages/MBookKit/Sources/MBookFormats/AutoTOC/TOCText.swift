import CoreGraphics
import Foundation

/// Строка страницы для разбора оглавления (ADR-113): куски одной высоты, сведённые в одну
/// строку. Vision и PDFKit иногда отдают «Глава 1. Начало» и «15» у правого края отдельными
/// строками — для страницы «Содержание» это одна строка.
public struct TOCRow: Equatable, Sendable {
    public var text: String
    public var rect: CGRect
    public var size: Double
    public var bold: Bool

    public init(text: String, rect: CGRect, size: Double, bold: Bool = false) {
        self.text = text
        self.rect = rect
        self.size = size
        self.bold = bold
    }
}

public enum TOCText {
    // Наборы знаков — один раз: объединение `CharacterSet` на каждой строке книги заметно в замере.
    static let spaceAndPunctuation = CharacterSet.whitespaces.union(.punctuationCharacters)
    static let spaceAndDot = CharacterSet.whitespaces.union(CharacterSet(charactersIn: "."))
    static let spaceDotComma = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".,"))
    static let titleEdges = CharacterSet.whitespaces.union(CharacterSet(charactersIn: ".·…_-–—"))

    /// Строки страницы сверху вниз; куски на одной высоте склеиваются, если между ними нет
    /// просвета колонок (меньше 0,4 ширины страницы) или правый кусок — короткий номер.
    public static func rows(_ lines: [ReflowLine], width: CGFloat) -> [TOCRow] {
        let items = lines.filter { !$0.text.trimmingCharacters(in: .whitespaces).isEmpty }
            .sorted { $0.rect.midY != $1.rect.midY ? $0.rect.midY < $1.rect.midY : $0.rect.minX < $1.rect.minX }
        var groups: [[ReflowLine]] = []
        for line in items {
            if let index = groups.indices.last, let last = groups[index].last, sameRow(last, line, width: width, row: groups[index]) {
                groups[index].append(line)
            } else {
                groups.append([line])
            }
        }
        return groups.map { group in
            let ordered = group.sorted { $0.rect.minX < $1.rect.minX }
            let text = ordered.map { $0.text.trimmingCharacters(in: .whitespaces) }.joined(separator: " ")
            let rect = ordered.dropFirst().reduce(ordered[0].rect) { $0.union($1.rect) }
            // Кегль и жирность — у самого длинного куска (номер страницы у края не в счёт).
            let main = ordered.max { $0.text.count < $1.text.count }!
            return TOCRow(text: text, rect: rect, size: main.size, bold: main.isBold)
        }
    }

    static func sameRow(_ a: ReflowLine, _ b: ReflowLine, width: CGFloat, row: [ReflowLine]) -> Bool {
        let overlap = min(a.rect.maxY, b.rect.maxY) - max(a.rect.minY, b.rect.minY)
        guard overlap >= min(a.rect.height, b.rect.height) * 0.5 else { return false }
        let gap = b.rect.minX - (row.map(\.rect.maxX).max() ?? a.rect.maxX)
        let short = b.text.trimmingCharacters(in: .whitespaces).count <= 6
        return gap < width * 0.4 || short
    }

    /// Слова DjVu (доли страницы) → строки: слова, перекрывающиеся по высоте больше чем
    /// наполовину, — одна строка, слева направо.
    public static func lines(words: [(text: String, rect: CGRect)], pageSize: CGSize, size: (CGRect) -> Double = { $0.height * 0.8 }) -> [ReflowLine] {
        let sorted = words.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .sorted { $0.rect.midY < $1.rect.midY }
        var groups: [[(text: String, rect: CGRect)]] = []
        for word in sorted {
            if let index = groups.indices.last {
                let union = groups[index].dropFirst().reduce(groups[index][0].rect) { $0.union($1.rect) }
                let overlap = min(union.maxY, word.rect.maxY) - max(union.minY, word.rect.minY)
                if overlap >= min(union.height, word.rect.height) * 0.5 {
                    groups[index].append(word)
                    continue
                }
            }
            groups.append([word])
        }
        return groups.map { group in
            let ordered = group.sorted { $0.rect.minX < $1.rect.minX }
            let text = ordered.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }.joined(separator: " ")
            let unit = ordered.dropFirst().reduce(ordered[0].rect) { $0.union($1.rect) }
            let rect = CGRect(x: unit.minX * pageSize.width, y: unit.minY * pageSize.height,
                              width: unit.width * pageSize.width, height: unit.height * pageSize.height)
            let points = (size(rect) * 2).rounded() / 2
            return ReflowLine(runs: [ReflowRun(text: text, size: points)], rect: rect)
        }
    }

    /// Слова для сравнения названий: строчные, «ё» → «е», только буквы и цифры, основа —
    /// первые шесть знаков (распознавание путает окончания, а «главы» и «глава» — одно).
    public static func words(_ text: String) -> [String] {
        text.lowercased().replacingOccurrences(of: "ё", with: "е")
            .split { !($0.isLetter || $0.isNumber) }
            .map { String($0.prefix(6)) }
            .filter { $0.count >= 2 || $0.allSatisfy(\.isNumber) }
    }

    /// Доля слов названия, которые есть в тексте: 1 — все.
    public static func overlap(title: String, with text: [String]) -> Double {
        let needed = words(title)
        guard !needed.isEmpty else { return 0 }
        let present = Set(text)
        return Double(needed.filter { present.contains($0) }.count) / Double(needed.count)
    }

    /// Название пункта без точек-заполнителей и лишних пробелов.
    public static func cleanTitle(_ text: String) -> String {
        var result = text.replacingOccurrences(of: #"[.·…_]{2,}"#, with: " ", options: .regularExpression)
        result = result.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        return result.trimmingCharacters(in: titleEdges)
    }
}
