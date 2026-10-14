import Foundation
import MBookTypeset

/// Кто кому кем приходится.
public enum RelationKind: String, Codable, Sendable, CaseIterable {
    case family, romantic, friend, ally, enemy, worksFor, other

    /// Направленная связь: «A работает на B». Остальные — взаимные.
    public var isDirected: Bool { self == .worksFor }

    /// Слово из ответа модели → вид связи; непонятное — «other».
    static func parse(_ word: String) -> RelationKind {
        let key = word.lowercased().trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        switch key {
        case "family", "kin", "relative", "parent", "child", "sibling", "spouse": return .family
        case "romantic", "love", "lover", "partner": return .romantic
        case "friend", "friendship": return .friend
        case "ally", "allies", "colleague", "companion": return .ally
        case "enemy", "rival", "foe", "antagonist": return .enemy
        case "works_for", "worksfor", "works for", "employee", "servant", "subordinate": return .worksFor
        default: return RelationKind(rawValue: key) ?? .other
        }
    }
}

/// Связь, как её назвала модель по одному куску текста. Имена — так, как
/// написаны в куске (падеж не приведён); в словарь имён они сводятся при показе.
public struct ExtractedRelation: Codable, Sendable, Equatable {
    public var a: String
    public var b: String
    public var kind: RelationKind
    /// Коротко: «сестра», «командир», «соперник».
    public var label: String

    public init(a: String, b: String, kind: RelationKind, label: String) {
        self.a = a
        self.b = b
        self.kind = kind
        self.label = label
    }
}

/// Всё, что модель извлекла из одного куска главы. В кэше лежит именно это —
/// без позиций: позиция куска зависит от текста главы, а не от ответа.
public struct ExtractedChunk: Codable, Sendable, Equatable {
    public var relations: [ExtractedRelation]
    public var events: [String]

    public static let empty = ExtractedChunk(relations: [], events: [])

    public init(relations: [ExtractedRelation], events: [String]) {
        self.relations = relations
        self.events = events
    }
}

/// Связь с позицией: конец куска, из которого она взята. Раньше этой точки
/// читатель дочитать связь не мог — значит, после неё она видна.
public struct RelationFact: Sendable, Equatable {
    public var relation: ExtractedRelation
    public var spine: Int
    public var offset: Int

    public init(relation: ExtractedRelation, spine: Int, offset: Int) {
        self.relation = relation
        self.spine = spine
        self.offset = offset
    }
}

public struct EventFact: Sendable, Equatable, Identifiable {
    public var text: String
    public var spine: Int
    public var offset: Int
    public var id: String { "\(spine)-\(offset)-\(text)" }

    public init(text: String, spine: Int, offset: Int) {
        self.text = text
        self.spine = spine
        self.offset = offset
    }
}

/// Всё найденное на сейчас: факты с позициями. Ничего не отфильтровано —
/// фильтр по месту чтения применяется при показе (`RelationsSnapshot.make`).
public struct RelationsFacts: Sendable, Equatable {
    public var relations: [RelationFact] = []
    public var events: [EventFact] = []
    public init(relations: [RelationFact] = [], events: [EventFact] = []) {
        self.relations = relations
        self.events = events
    }
}

// MARK: - Что видит читатель

/// Граф и лента, какими их видит читатель на этом месте. Единственная точка,
/// где решается вопрос спойлеров: сюда попадает только то, что появилось
/// не позже места чтения, а узел — только если он и впервые встретился
/// не позже него.
public struct RelationsSnapshot: Sendable, Equatable {
    public struct Node: Sendable, Equatable, Identifiable {
        /// Основа имени из словаря имён.
        public let id: String
        public let name: String
        public let firstSpine: Int
        public let firstOffset: Int
        /// Сколько связей у персонажа: по нему растёт кружок.
        public let degree: Int
    }

    public struct Edge: Sendable, Equatable, Identifiable {
        /// От кого (для направленной связи — тот, кто «работает на»).
        public let from: String
        public let to: String
        public let kind: RelationKind
        public let label: String
        /// Сколько раз связь подтверждена разными кусками.
        public let weight: Int
        public var id: String { "\(from)>\(to)" }
    }

    public var nodes: [Node]
    public var edges: [Edge]
    public var events: [EventFact]

    public static let empty = RelationsSnapshot(nodes: [], edges: [], events: [])

    public var isEmpty: Bool { edges.isEmpty && events.isEmpty }

    /// Не больше стольких персонажей и стольких событий на главу: экран
    /// читается, а граф не превращается в клубок.
    public static let maxNodes = 24
    public static let maxEventsPerChapter = 6

    private struct Pair: Hashable {
        let x: String
        let y: String
    }

    private struct Last {
        var order: Int
        var from: String
        var to: String
        var label: String
    }

    private struct KindTally {
        var count: Int
        var last: Last
    }

    /// `limit` — место чтения. Всё, что позже, отбрасывается; и то, что раньше,
    /// но упирается в имя, которое в книге впервые встретилось позже, — тоже.
    public static func make(facts: RelationsFacts, names: [NameIndex.Entry], limit: RecapLimit) -> RelationsSnapshot {
        let events = visibleEvents(facts.events, limit: limit)
        let resolver = NameResolver(names)

        var tallies: [Pair: [RelationKind: KindTally]] = [:]
        var entries: [String: NameIndex.Entry] = [:]
        let ordered = facts.relations.enumerated()
            .sorted { ($0.element.spine, $0.element.offset, $0.offset) < ($1.element.spine, $1.element.offset, $1.offset) }
        for (order, fact) in ordered {
            guard isVisible(spine: fact.spine, offset: fact.offset, limit: limit),
                  let first = resolver.entry(for: fact.relation.a), let second = resolver.entry(for: fact.relation.b),
                  first.id != second.id,
                  // По маршруту первое упоминание может быть в непрочитанной главе, а факт
                  // взят из прочитанного куска, где оба имени есть (`grounded`).
                  limit.route != nil || isVisible(spine: first.firstSpine, offset: first.firstOffset, limit: limit),
                  limit.route != nil || isVisible(spine: second.firstSpine, offset: second.firstOffset, limit: limit)
            else { continue }
            entries[first.id] = first
            entries[second.id] = second
            let pair = first.id < second.id ? Pair(x: first.id, y: second.id) : Pair(x: second.id, y: first.id)
            var byKind = tallies[pair] ?? [:]
            let previous = byKind[fact.relation.kind]
            let label = fact.relation.label.isEmpty ? (previous?.last.label ?? "") : fact.relation.label
            byKind[fact.relation.kind] = KindTally(
                count: (previous?.count ?? 0) + 1,
                last: Last(order: order, from: first.id, to: second.id, label: label)
            )
            tallies[pair] = byKind
        }

        var edges: [Edge] = []
        for (pair, byKind) in tallies {
            // Из нескольких видов связи у пары — самый подтверждённый; при равенстве — более поздний.
            guard let best = byKind.max(by: { ($0.value.count, $0.value.last.order) < ($1.value.count, $1.value.last.order) })
            else { continue }
            let total = byKind.values.reduce(0) { $0 + $1.count }
            let last = best.value.last
            let (from, to) = best.key.isDirected ? (last.from, last.to) : (pair.x, pair.y)
            edges.append(Edge(from: from, to: to, kind: best.key, label: last.label, weight: total))
        }
        edges.sort { ($1.weight, $0.id) < ($0.weight, $1.id) }

        var weight: [String: Int] = [:]
        for edge in edges {
            weight[edge.from, default: 0] += edge.weight
            weight[edge.to, default: 0] += edge.weight
        }
        let keep = Set(weight.sorted { ($1.value, $0.key) < ($0.value, $1.key) }.prefix(maxNodes).map(\.key))
        let kept = edges.filter { keep.contains($0.from) && keep.contains($0.to) }
        var degree: [String: Int] = [:]
        for edge in kept {
            degree[edge.from, default: 0] += 1
            degree[edge.to, default: 0] += 1
        }
        let nodes = degree.compactMap { id, count -> Node? in
            guard let entry = entries[id] else { return nil }
            return Node(id: id, name: entry.name, firstSpine: entry.firstSpine, firstOffset: entry.firstOffset, degree: count)
        }.sorted { ($1.degree, $0.name) < ($0.degree, $1.name) }
        return RelationsSnapshot(nodes: nodes, edges: kept, events: events)
    }

    /// Событие видно, если оно целиком до места чтения.
    static func visibleEvents(_ events: [EventFact], limit: RecapLimit) -> [EventFact] {
        var perChapter: [Int: Int] = [:]
        var result: [EventFact] = []
        for event in events.sorted(by: { ($0.spine, $0.offset) < ($1.spine, $1.offset) })
        where isVisible(spine: event.spine, offset: event.offset, limit: limit) {
            guard perChapter[event.spine, default: 0] < maxEventsPerChapter else { continue }
            perChapter[event.spine, default: 0] += 1
            result.append(event)
        }
        return result
    }

    /// Порог спойлеров: позиция не дальше места чтения.
    public static func isVisible(spine: Int, offset: Int, limit: RecapLimit) -> Bool {
        if let route = limit.route { return route.contains(spine: spine, offset: offset) }
        return (spine, offset) <= (limit.spineIndex, limit.offset)
    }
}

/// Имя из ответа модели → запись словаря имён. Сравнивается основа: «Наташу»,
/// «Наташей» и «Наташа» — одна запись; для «Андрей Болконский» хватает
/// совпадения одного слова, если оно однозначно.
struct NameResolver {
    private let entries: [NameIndex.Entry]

    init(_ entries: [NameIndex.Entry]) {
        self.entries = entries
    }

    func entry(for raw: String) -> NameIndex.Entry? {
        let words = raw.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        for word in words {
            let stem = BookSearch.stem(word).lowercased()
            guard stem.count >= 3 else { continue }
            let hits = entries.filter { entry in
                let known = entry.stem.lowercased()
                return known == stem || (stem.count >= 4 && (known.hasPrefix(stem) || stem.hasPrefix(known)))
            }
            if let exact = hits.first(where: { $0.stem.lowercased() == stem }) { return exact }
            if hits.count == 1 { return hits[0] }
        }
        return nil
    }
}

// MARK: - Разбор ответа модели

enum RelationsParser {
    static let maxRelations = 6
    static let maxEvents = 3
    static let maxEventLength = 220

    /// Ответ модели — строки `REL: A | B | kind | label` и `EVENT: …`. Всё
    /// остальное — болтовня, пропускаем. Модель может ошибаться в разметке,
    /// поэтому парсер терпимый: маркеры списка, регистр, лишние пробелы.
    static func parse(_ response: String) -> ExtractedChunk {
        var relations: [ExtractedRelation] = []
        var events: [String] = []
        for rawLine in response.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: "-*•>")))
            let lower = line.lowercased()
            if lower.hasPrefix("rel:") {
                let parts = line.dropFirst(4).split(separator: "|", omittingEmptySubsequences: false)
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                guard parts.count >= 3, !parts[0].isEmpty, !parts[1].isEmpty,
                      parts[0].lowercased() != parts[1].lowercased() else { continue }
                let label = parts.count > 3 ? String(parts[3].prefix(40)) : ""
                let relation = ExtractedRelation(a: parts[0], b: parts[1], kind: .parse(parts[2]), label: label)
                if !relations.contains(relation), relations.count < maxRelations { relations.append(relation) }
            } else if lower.hasPrefix("event:") {
                let text = line.dropFirst(6).trimmingCharacters(in: .whitespaces)
                if !text.isEmpty, events.count < maxEvents, !events.contains(text) {
                    events.append(String(text.prefix(maxEventLength)))
                }
            }
        }
        return ExtractedChunk(relations: relations, events: events)
    }

    /// Связь годится, только если оба имени есть в самом куске: модель не
    /// должна приносить людей «из головы» — ни из памяти о книге, ни из будущего.
    static func grounded(_ chunk: ExtractedChunk, in text: String) -> ExtractedChunk {
        let lower = text.lowercased()
        func present(_ name: String) -> Bool {
            name.split(whereSeparator: { $0.isWhitespace }).contains { word in
                let stem = BookSearch.stem(String(word)).lowercased()
                return stem.count >= 3 && lower.contains(stem)
            }
        }
        return ExtractedChunk(relations: chunk.relations.filter { present($0.a) && present($0.b) }, events: chunk.events)
    }
}
