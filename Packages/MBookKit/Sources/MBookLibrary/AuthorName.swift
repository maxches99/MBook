import Foundation

/// Имя автора для сравнения (ADR-116): слова имени без регистра, диакритики и «ё»,
/// инициалы отброшены, и фамилия — как её понимает `BookMatching`. «Лукьяненко, Сергей»,
/// «Сергей Лукьяненко» и «С. Лукьяненко» — один автор; «Фрэнк Герберт» и «Брайан
/// Герберт» — разные, хотя фамилия общая.
public struct AuthorName: Hashable, Sendable {
    public let words: Set<String>
    public let surname: String?

    public init(_ name: String) {
        words = Set(BookMatching.nameWords(name))
        surname = BookMatching.surname(name)
    }

    public var isEmpty: Bool { words.isEmpty }

    /// Ключ для словарей и синхронизации: слова имени по алфавиту.
    public var key: String { words.sorted().joined(separator: " ") }

    /// Тот же человек: те же слова имени — или у одного их меньше (инициалы вместо
    /// имени), но фамилия каждого есть в словах другого. Одно имя без фамилии
    /// («Сергей») с «Сергеем Лукьяненко» не совпадёт: его фамилия — «сергей».
    public static func same(_ a: AuthorName, _ b: AuthorName) -> Bool {
        guard !a.words.isEmpty, !b.words.isEmpty else { return false }
        if a.words == b.words { return true }
        guard a.words.isSubset(of: b.words) || b.words.isSubset(of: a.words) else { return false }
        guard let x = a.surname, let y = b.surname else { return false }
        return b.words.contains(x) && a.words.contains(y)
    }

    public static func same(_ a: String, _ b: String) -> Bool {
        same(AuthorName(a), AuthorName(b))
    }

    /// Имена с полки — по людям: «Лукьяненко С.» и «Сергей Лукьяненко» — одна группа.
    /// Имя группы — самое полное (больше слов), при равных — чаще встречающееся,
    /// дальше — по алфавиту. Порядок групп — по имени.
    public static func groups(_ names: [String]) -> [(name: String, variants: [String])] {
        var counts: [String: Int] = [:]
        for name in names {
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, !AuthorName(trimmed).isEmpty { counts[trimmed, default: 0] += 1 }
        }
        let ordered = counts.keys.sorted { a, b in
            let (x, y) = (AuthorName(a).words.count, AuthorName(b).words.count)
            if x != y { return x > y }
            if counts[a]! != counts[b]! { return counts[a]! > counts[b]! }
            return a < b
        }
        var result: [(name: String, variants: [String])] = []
        for name in ordered {
            let parsed = AuthorName(name)
            if let index = result.firstIndex(where: { same(AuthorName($0.name), parsed) }) {
                result[index].variants.append(name)
            } else {
                result.append((name, [name]))
            }
        }
        return result.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}
