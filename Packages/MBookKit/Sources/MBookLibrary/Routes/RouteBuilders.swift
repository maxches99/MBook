import Foundation
import MBookTypeset

// Сборка маршрутов из единиц оглавления (ADR-108). Всё здесь детерминировано;
// то, что решает модель (чья глава, когда происходит), приходит сюда готовыми
// ответами и только раскладывается по маршрутам.

// MARK: - По персонажу

public enum CharacterRoutes {
    /// Заголовки, которые повторяются, но не имена.
    static let generic: Set<String> = [
        "пролог", "эпилог", "интерлюдия", "глава", "часть", "книга", "приложение", "примечания", "послесловие",
        "предисловие", "от автора", "содержание", "оглавление", "без названия", "продолжение",
        "prologue", "epilogue", "interlude", "chapter", "part", "book", "appendix", "notes", "afterword",
        "foreword", "preface", "contents", "untitled", "continued", "intermezzo",
    ]

    /// Имя из заголовка главы: «Арья», «Глава 12. Тирион», «JON», «Bran II» → «Bran».
    /// nil — заголовок не похож на имя (номер, фраза, общее слово).
    public static func headingName(_ title: String) -> String? {
        var words = title.split(whereSeparator: { $0.isWhitespace || ".:—–-·|«»\"()[]".contains($0) }).map(String.init)
        // Слева — «Глава 12», «Chapter XII», номер; справа — порядковый номер главы героя.
        let chapterWords: Set<String> = ["глава", "chapter", "часть", "part", "capítulo", "capitulo", "kapitel", "chapitre"]
        while let first = words.first, chapterWords.contains(first.lowercased()) || isNumber(first) { words.removeFirst() }
        while let last = words.last, isNumber(last) { words.removeLast() }
        guard (1...3).contains(words.count) else { return nil }
        for word in words {
            guard let initial = word.first, initial.isUppercase, word.allSatisfy({ $0.isLetter || $0 == "'" || $0 == "’" })
            else { return nil }
        }
        let name = words.map { word in
            // «ТИРИОН» → «Тирион»: в оглавлении капителью, в тексте — обычно.
            word.count > 1 && word == word.uppercased() ? word.prefix(1) + word.dropFirst().lowercased() : word
        }.joined(separator: " ")
        guard !generic.contains(name.lowercased()), name.count <= 40 else { return nil }
        return name
    }

    static func isNumber(_ word: String) -> Bool {
        word.allSatisfy(\.isNumber) || AuthorRoutes.roman(word) != nil
    }

    /// Маршруты по заголовкам глав — как в «Песни льда и огня»: глава названа именем
    /// героя, чьими глазами она написана. `nameStems` — основы из «Имён» книги: имя
    /// из заголовка должно там быть, иначе — повторяться хотя бы в трёх главах.
    /// Пусто — в книге нет такой системы заголовков.
    public static func byHeadings(_ units: [RouteUnit], nameStems: Set<String>, spineCharacters: [Int]) -> [ReadingRoute] {
        var groups: [String: (name: String, units: [RouteUnit])] = [:]
        for unit in units {
            guard let name = headingName(unit.title) else { continue }
            groups[name.lowercased(), default: (name, [])].units.append(unit)
        }
        let kept = groups.filter { _, group in
            guard group.units.count >= 2 else { return false }
            if nameStems.isEmpty || group.units.count >= 3 { return true }
            return group.name.split(separator: " ").contains { nameStems.contains(BookSearch.stem(String($0)).lowercased()) }
        }
        let covered = kept.values.reduce(0) { $0 + $1.units.count }
        // Система, а не совпадение: несколько героев и заметная доля книги.
        guard kept.count >= 2, covered >= max(4, Int((Double(units.count) * 0.3).rounded(.up))) else { return [] }
        return kept.map { key, group in
            ReadingRoute(id: "character:\(key)", kind: .character, title: group.name,
                         detail: String(localized: "По заголовкам глав"), items: group.units.map(\.item),
                         spineCharacters: spineCharacters)
        }
        .sorted { ($1.items.count, $0.title) < ($0.items.count, $1.title) }
    }

    /// Маршруты по ответам модели: единица → чья она (имя из «Имён»). Персонажи
    /// хотя бы с двумя главами; оценка — так и помечено.
    public static func byAssignments(_ units: [RouteUnit], owners: [String: String], spineCharacters: [Int]) -> [ReadingRoute] {
        var groups: [String: (name: String, units: [RouteUnit])] = [:]
        for unit in units {
            guard let name = owners[unit.id] else { continue }
            groups[name.lowercased(), default: (name, [])].units.append(unit)
        }
        return groups.filter { $0.value.units.count >= 2 }.map { key, group in
            ReadingRoute(id: "character:\(key)", kind: .character, title: group.name,
                         detail: String(localized: "Оценка модели на устройстве"), items: group.units.map(\.item),
                         isEstimate: true, spineCharacters: spineCharacters)
        }
        .sorted { ($1.items.count, $0.title) < ($0.items.count, $1.title) }
    }
}

// MARK: - Хронология

/// Оценка времени действия главы — что ответила модель.
public enum ChronologyMark: Hashable, Sendable, Codable {
    /// Год назван или ясен из текста.
    case year(Int)
    /// Основная линия рассказа, продолжает предыдущее.
    case main
    /// Раньше основной линии на столько-то дней (флешбэк).
    case before(days: Int)
    /// Позже — забегание вперёд.
    case after(days: Int)
    case unknown

    /// Ответ модели — строка `TIME: 1812`, `TIME: MAIN`, `TIME: BEFORE 20 years`,
    /// `TIME: AFTER 3 days`, `TIME: UNKNOWN`. Терпимо к регистру и болтовне вокруг.
    public static func parse(_ response: String) -> ChronologyMark {
        for raw in response.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: "-*•>`")))
            guard line.lowercased().hasPrefix("time:") else { continue }
            let value = line.dropFirst(5).trimmingCharacters(in: .whitespaces).lowercased()
            let words = value.split(whereSeparator: { $0.isWhitespace || $0 == "," || $0 == "." }).map(String.init)
            guard let head = words.first else { return .unknown }
            if head == "main" || head == "present" { return .main }
            if head == "unknown" { return .unknown }
            if head == "before" || head == "after", words.count >= 2, let amount = Int(words[1]) {
                let unit = words.count >= 3 ? words[2] : "years"
                let days = amount * Self.days(unit)
                return head == "before" ? .before(days: days) : .after(days: days)
            }
            if let year = Int(head.replacingOccurrences(of: "ad", with: "")), (-5000...3000).contains(year) { return .year(year) }
            return .unknown
        }
        return .unknown
    }

    static func days(_ unit: String) -> Int {
        if unit.hasPrefix("day") { return 1 }
        if unit.hasPrefix("week") { return 7 }
        if unit.hasPrefix("month") { return 30 }
        if unit.hasPrefix("hour") || unit.hasPrefix("minute") { return 0 }
        return 365
    }
}

public enum ChronologyRoutes {
    /// Порядок единиц по оценке времени действия. Больше половины глав с годом —
    /// по годам (без года — год предыдущей главы основной линии, флешбэк — её год со
    /// сдвигом). Иначе — по основной линии: каждая её глава — следующий день, флешбэк —
    /// столько-то дней до последней главы линии. Равные — в порядке книги.
    public static func order(_ marks: [ChronologyMark]) -> [Int] {
        let years = marks.compactMap { if case .year(let year) = $0 { year } else { nil } }
        var keys: [Double] = []
        if years.count >= 2, years.count * 2 >= marks.count {
            let firstYear = Double(years[0])
            var base = firstYear
            for mark in marks {
                switch mark {
                case .year(let year):
                    base = Double(year)
                    keys.append(base)
                case .main, .unknown: keys.append(base)
                case .before(let days): keys.append(base - Double(days) / 365.25)
                case .after(let days): keys.append(base + Double(days) / 365.25)
                }
            }
        } else {
            var clock = 0.0
            for mark in marks {
                switch mark {
                case .main, .unknown, .year:
                    clock += 1
                    keys.append(clock)
                case .before(let days): keys.append(clock - Double(max(days, 1)))
                case .after(let days): keys.append(clock + Double(max(days, 1)))
                }
            }
        }
        return keys.indices.sorted { (keys[$0], $0) < (keys[$1], $1) }
    }

    /// Маршрут «По времени действия» — если порядок отличается от книжного.
    public static func route(_ units: [RouteUnit], marks: [String: ChronologyMark], spineCharacters: [Int]) -> ReadingRoute? {
        let assessed = units.filter { marks[$0.id] != nil }
        guard assessed.count >= 3 else { return nil }
        let order = order(assessed.map { marks[$0.id] ?? .unknown })
        guard order != Array(assessed.indices) else { return nil }
        return ReadingRoute(id: "chronology", kind: .chronology, title: String(localized: "По времени действия"),
                            detail: String(localized: "Оценка модели на устройстве"), items: order.map { assessed[$0].item },
                            isEstimate: true, coversBook: assessed.count == units.count, spineCharacters: spineCharacters)
    }
}

// MARK: - Авторские

public enum AuthorWork: String, Sendable, CaseIterable {
    /// Кортасар, «Игра в классики» (Rayuela, 1963).
    case hopscotch
    /// Павич, «Хазарский словарь» (1984).
    case khazars
}

public enum AuthorRoutes {
    static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).replacingOccurrences(of: "ё", with: "е")
            .replacingOccurrences(of: "й", with: "и")
    }

    /// Узнать книгу по названию (и автору, где название общее).
    public static func recognize(title: String, authors: [String]) -> AuthorWork? {
        let name = fold(title)
        let author = fold(authors.joined(separator: " "))
        let hopscotch = ["rayuela", "игра в классики", "hopscotch", "marelle", "himmel und holle", "il gioco del mondo",
                         "o jogo da amarelinha", "гра в класи"]
        if hopscotch.contains(where: name.contains), author.isEmpty || author.contains("cortazar") || author.contains("кортасар") {
            return .hopscotch
        }
        let khazars = ["хазарскии словарь", "dictionary of the khazars", "hazarski recnik", "хазарски речник",
                       "dictionnaire khazar", "lexikon der chasaren", "хозарськии словник"]
        if khazars.contains(where: name.contains) { return .khazars }
        return nil
    }

    /// «Таблица для руководства» — второе прочтение «Игры в классики» (Rayuela,
    /// Sudamericana, 1963, перед первой главой): с 73-й, глава 55 пропущена, в конце
    /// 131 → 58 → 131 — петля, на которой книга «не кончается».
    public static let hopscotchTable: [Int] = [
        73, 1, 2, 116, 3, 84, 4, 71, 5, 81, 74, 6, 7, 8, 93, 68, 9, 104, 10, 65, 11, 136, 12, 106, 13, 115, 14, 114, 117,
        15, 120, 16, 137, 17, 97, 18, 153, 19, 90, 20, 126, 21, 79, 22, 62, 23, 124, 128, 24, 134, 25, 141, 60, 26, 109,
        27, 28, 130, 151, 152, 143, 100, 76, 101, 144, 92, 103, 108, 64, 155, 123, 145, 122, 112, 154, 85, 150, 95, 146,
        29, 107, 113, 30, 57, 70, 147, 31, 32, 132, 61, 33, 67, 83, 142, 34, 87, 105, 96, 94, 91, 82, 99, 35, 121, 36, 37,
        98, 38, 39, 86, 78, 40, 59, 41, 148, 42, 75, 43, 125, 44, 102, 45, 80, 46, 47, 110, 48, 111, 49, 118, 50, 119, 51,
        69, 52, 89, 53, 66, 149, 54, 129, 139, 133, 140, 138, 127, 56, 135, 63, 88, 72, 77, 131, 58, 131,
    ]

    /// Римское число целиком словом: «XII» → 12. Только заглавные.
    public static func roman(_ word: String) -> Int? {
        let values: [Character: Int] = ["I": 1, "V": 5, "X": 10, "L": 50, "C": 100, "D": 500, "M": 1000]
        guard !word.isEmpty, word.count <= 9, word.allSatisfy({ values[$0] != nil }) else { return nil }
        var total = 0, previous = 0
        for character in word.reversed() {
            let value = values[character] ?? 0
            total += value < previous ? -value : value
            previous = max(previous, value)
        }
        return total > 0 ? total : nil
    }

    /// Номер главы из заголовка: «73», «Глава 73», «Capítulo LXXIII», «— 73 —».
    public static func chapterNumber(_ title: String) -> Int? {
        let words = title.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
        for word in words {
            if let number = Int(word) { return number }
            if let number = roman(word) { return number }
        }
        return nil
    }

    /// Указатель в конце главы «Игры в классики»: «(-116)» — следующая глава второго прочтения.
    public static func pointer(inTail text: String) -> Int? {
        let tail = String(text.trimmingCharacters(in: .whitespacesAndNewlines).suffix(40))
        guard let regex = try? NSRegularExpression(pattern: #"\(\s*[-–—−]\s*(\d{1,3})\s*\)"#) else { return nil }
        let range = NSRange(tail.startIndex..., in: tail)
        guard let match = regex.matches(in: tail, range: range).last,
              let number = Range(match.range(at: 1), in: tail).flatMap({ Int(tail[$0]) }) else { return nil }
        return number
    }

    /// Второе прочтение «Игры в классики». Сначала — по указателям «(-N)» в концах глав
    /// самой книги (с 73-й до петли); если их нет или цепочка короткая — по таблице.
    /// `tails` — последние знаки каждой единицы. nil — главы в оглавлении не пронумерованы.
    public static func hopscotch(_ units: [RouteUnit], tails: [String: String], spineCharacters: [Int]) -> ReadingRoute? {
        var byNumber: [Int: RouteUnit] = [:]
        for unit in units {
            guard let number = chapterNumber(unit.title), (1...155).contains(number), byNumber[number] == nil else { continue }
            byNumber[number] = unit
        }
        let found = hopscotchTable.filter { byNumber[$0] != nil }.count
        guard found * 10 >= hopscotchTable.count * 9 else { return nil }

        var chain: [Int] = []
        var current: Int? = 73
        var visited = Set<Int>()
        while let number = current, let unit = byNumber[number] {
            chain.append(number)
            guard visited.insert(number).inserted else { break }
            current = tails[unit.id].flatMap(pointer(inTail:))
        }
        let fromBook = chain.count >= 100
        let sequence = fromBook ? chain : hopscotchTable
        let items = sequence.compactMap { byNumber[$0]?.item }
        return ReadingRoute(
            id: "author:hopscotch", kind: .author, title: String(localized: "Второе прочтение Кортасара"),
            detail: fromBook ? String(localized: "По указателям в конце глав, с 73-й") : String(localized: "По «Таблице для руководства», с 73-й"),
            items: items, coversBook: true, spineCharacters: spineCharacters
        )
    }

    enum KhazarBook: CaseIterable {
        case red, green, yellow

        var patterns: [String] {
            switch self {
            case .red: ["красная книга", "red book", "crvena knjiga", "црвена књига", "livre rouge", "rotes buch"]
            case .green: ["зеленая книга", "green book", "zelena knjiga", "зелена књига", "livre vert", "grunes buch"]
            case .yellow: ["желтая книга", "yellow book", "zuta knjiga", "жута књига", "livre jaune", "gelbes buch"]
            }
        }

        var title: String {
            switch self {
            case .red: String(localized: "Красная книга")
            case .green: String(localized: "Зелёная книга")
            case .yellow: String(localized: "Жёлтая книга")
            }
        }

        var id: String {
            switch self {
            case .red: "red"
            case .green: "green"
            case .yellow: "yellow"
            }
        }

        func matches(_ title: String) -> Bool {
            let folded = AuthorRoutes.fold(title)
            return patterns.contains { folded.contains(AuthorRoutes.fold($0)) }
        }
    }

    /// Статья словаря без значков источника (✝ ☪ ✡) и звёздочек — ключ для «той же статьи в других книгах».
    static func entryKey(_ title: String) -> String {
        fold(title).filter { $0.isLetter || $0 == " " }.split(separator: " ").joined(separator: " ")
    }

    /// «Хазарский словарь»: каждая из трёх книг подряд — христианские, исламские,
    /// еврейские источники — и статьи, которые есть в двух-трёх книгах (Атех, Каган,
    /// хазарская полемика), — по книгам подряд, как предлагает читать Павич.
    public static func khazars(_ units: [RouteUnit], spineCharacters: [Int]) -> [ReadingRoute] {
        var books: [KhazarBook: [RouteUnit]] = [:]
        for unit in units {
            guard let book = KhazarBook.allCases.first(where: { book in unit.path.contains(where: book.matches) }),
                  !book.matches(unit.title) else { continue }
            books[book, default: []].append(unit)
        }
        var routes: [ReadingRoute] = []
        for book in KhazarBook.allCases {
            guard let list = books[book], list.count >= 3 else { continue }
            routes.append(ReadingRoute(id: "author:khazars:\(book.id)", kind: .author, title: book.title,
                                       detail: String(localized: "Книга словаря подряд"), items: list.map(\.item),
                                       spineCharacters: spineCharacters))
        }
        guard routes.count >= 2 else { return [] }
        var entries: [String: [(KhazarBook, RouteUnit)]] = [:]
        var order: [String] = []
        for book in KhazarBook.allCases {
            for unit in books[book] ?? [] {
                let key = entryKey(unit.title)
                guard key.count >= 3 else { continue }
                if entries[key] == nil { order.append(key) }
                if entries[key]?.contains(where: { $0.0 == book }) != true { entries[key, default: []].append((book, unit)) }
            }
        }
        for key in order {
            guard let list = entries[key], list.count >= 2 else { continue }
            let name = list[0].1.title.filter { $0.isLetter || $0.isNumber || $0 == " " || $0 == "-" }.trimmed
            routes.append(ReadingRoute(id: "author:khazars:entry:\(key)", kind: .author,
                                       title: String(localized: "«\(name)» по книгам"),
                                       detail: String(localized: "Статья в красной, зелёной и жёлтой книгах"),
                                       items: list.map { $0.1.item }, spineCharacters: spineCharacters))
        }
        return routes
    }
}

// MARK: - Свой маршрут

public enum CustomRoutes {
    /// `id` — без приставки: новый маршрут — новый UUID, правка — id прежнего.
    public static func make(title: String, items: [RouteItem], spineCharacters: [Int], id: String = UUID().uuidString,
                            now: Date = Date()) -> ReadingRoute {
        let name = title.trimmed
        let key = id.hasPrefix("custom:") ? id : "custom:\(id)"
        return ReadingRoute(id: key, kind: .custom, title: name.isEmpty ? String(localized: "Свой маршрут") : name,
                            items: items, spineCharacters: spineCharacters, updatedAt: now)
    }
}
