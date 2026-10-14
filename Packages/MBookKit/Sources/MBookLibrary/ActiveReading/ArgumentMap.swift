import Foundation

/// Карта аргументов главы (ADR-110): тезис, доводы, примеры и данные под доводами,
/// контраргументы. Каждый узел привязан к абзацу текста.
public struct ArgumentMap: Codable, Hashable, Identifiable, Sendable {
    public var spine: Int
    public var title: String
    /// Корень — тезис главы. nil — модель доводов не нашла (глава-история,
    /// предисловие): карта пустая, но построена, и повторно её не просим.
    public var thesis: ArgumentNode?

    public init(spine: Int, title: String, thesis: ArgumentNode?) {
        self.spine = spine
        self.title = title
        self.thesis = thesis
    }

    public var id: Int { spine }

    public var isEmpty: Bool { thesis == nil }

    /// Все узлы в порядке обхода, с глубиной — для плоского списка и Markdown.
    public var flattened: [(node: ArgumentNode, depth: Int)] {
        guard let thesis else { return [] }
        var result: [(ArgumentNode, Int)] = []
        func walk(_ node: ArgumentNode, _ depth: Int) {
            result.append((node, depth))
            for child in node.children { walk(child, depth + 1) }
        }
        walk(thesis, 0)
        return result
    }

    public func count(_ kind: ArgumentNode.Kind) -> Int {
        flattened.filter { $0.node.kind == kind }.count
    }
}

public struct ArgumentNode: Codable, Hashable, Identifiable, Sendable {
    public enum Kind: String, Codable, CaseIterable, Sendable {
        case thesis, argument, example, data, counter

        public var title: String {
            switch self {
            case .thesis: String(localized: "Тезис")
            case .argument: String(localized: "Довод")
            case .example: String(localized: "Пример")
            case .data: String(localized: "Данные")
            case .counter: String(localized: "Контраргумент")
            }
        }
    }

    public var id: String
    public var kind: Kind
    public var text: String
    public var anchor: TextAnchor
    public var children: [ArgumentNode]

    public init(kind: Kind, text: String, anchor: TextAnchor, children: [ArgumentNode] = []) {
        self.id = "\(kind.rawValue)-\(anchor.spine)-\(anchor.offset)-\(QuizQuestion.id(spine: anchor.spine, text: text))"
        self.kind = kind
        self.text = text
        self.anchor = anchor
        self.children = children
    }

    /// Для `OutlineGroup`: у листа детей нет — nil, а не пустой массив.
    public var outlineChildren: [ArgumentNode]? { children.isEmpty ? nil : children }
}

/// Плоские находки модели по кускам главы → дерево. Чистая функция: тестируется
/// без модели и без книги.
public enum ArgumentMapBuilder {
    /// Довод с номером в своём куске — опорой для примеров.
    public struct Item: Sendable, Equatable {
        public var kind: ArgumentNode.Kind
        public var text: String
        public var anchor: TextAnchor
        /// Для примера и данных — номер довода (с 1) в том же куске; nil — к последнему.
        public var parent: Int?

        public init(kind: ArgumentNode.Kind, text: String, anchor: TextAnchor, parent: Int? = nil) {
            self.kind = kind
            self.text = text
            self.anchor = anchor
            self.parent = parent
        }
    }

    /// Собрать дерево. `chunks` — находки по кускам в порядке текста; `thesis` —
    /// формулировка тезиса и номер довода (сквозной, с 1), на котором он стоит.
    /// Примеры без довода в своём куске — к последнему доводу главы до них, если
    /// его нет — прямо под тезис. Пустые и повторяющиеся тексты выбрасываются.
    public static func build(spine: Int, title: String, chunks: [[Item]], thesis: (text: String, based: Int?)?) -> ArgumentMap {
        var arguments: [ArgumentNode] = []
        var counters: [ArgumentNode] = []
        var loose: [ArgumentNode] = []
        var seen = Set<String>()

        func fresh(_ text: String) -> Bool {
            let key = text.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).joined(separator: " ")
            guard !key.isEmpty, !seen.contains(key) else { return false }
            seen.insert(key)
            return true
        }

        for items in chunks {
            // Номер довода в куске → его индекс в общем списке.
            var local: [Int: Int] = [:]
            var number = 0
            for item in items {
                let text = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
                switch item.kind {
                case .argument:
                    number += 1
                    guard fresh(text) else { continue }
                    arguments.append(ArgumentNode(kind: .argument, text: text, anchor: item.anchor))
                    local[number] = arguments.count - 1
                case .example, .data:
                    guard fresh(text) else { continue }
                    let node = ArgumentNode(kind: item.kind, text: text, anchor: item.anchor)
                    if let parent = item.parent.flatMap({ local[$0] }) {
                        arguments[parent].children.append(node)
                    } else if !arguments.isEmpty {
                        arguments[arguments.count - 1].children.append(node)
                    } else {
                        loose.append(node)
                    }
                case .counter:
                    guard fresh(text) else { continue }
                    counters.append(ArgumentNode(kind: .counter, text: text, anchor: item.anchor))
                case .thesis:
                    continue
                }
            }
        }

        guard !arguments.isEmpty || !counters.isEmpty || !loose.isEmpty else {
            return ArgumentMap(spine: spine, title: title, thesis: nil)
        }
        let statement = thesis?.text.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let base: TextAnchor
        if let based = thesis?.based, arguments.indices.contains(based - 1) {
            base = arguments[based - 1].anchor
        } else {
            base = arguments.first?.anchor ?? loose.first?.anchor ?? counters[0].anchor
        }
        // Тезиса модель не дала — первый довод и есть главная мысль главы.
        let text = statement.isEmpty ? (arguments.first?.text ?? loose.first?.text ?? counters[0].text) : statement
        let root = ArgumentNode(kind: .thesis, text: text, anchor: base, children: arguments + loose + counters)
        return ArgumentMap(spine: spine, title: title, thesis: root)
    }
}

/// Сводка по книге: тезис каждой главы и сколько в ней доводов, примеров и
/// контраргументов. Без модели — из уже построенных карт.
public struct BookArgumentSummary: Sendable, Equatable {
    public struct Row: Sendable, Equatable, Identifiable {
        public var spine: Int
        public var title: String
        public var thesis: String?
        public var anchor: TextAnchor?
        public var arguments: Int
        public var evidence: Int
        public var counters: Int
        public var id: Int { spine }
    }

    public var rows: [Row]

    public init(maps: [ArgumentMap]) {
        rows = maps.sorted { $0.spine < $1.spine }.map { map in
            Row(spine: map.spine, title: map.title, thesis: map.thesis?.text, anchor: map.thesis?.anchor,
                arguments: map.count(.argument), evidence: map.count(.example) + map.count(.data), counters: map.count(.counter))
        }
    }
}
