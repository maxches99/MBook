import Foundation

/// Маршрут персонажа: места, рядом с которыми он упоминается, по порядку текста.
public enum AtlasRoute {
    /// Персонаж и место рядом в одном месте текста.
    public struct Visit: Sendable, Hashable {
        public let place: String
        public let position: AtlasPosition

        public init(place: String, position: AtlasPosition) {
            self.place = place
            self.position = position
        }
    }

    /// Остановка: подряд идущие встречи с одним местом сливаются в одну.
    public struct Stop: Sendable, Hashable, Identifiable {
        public let place: String
        /// Первая встреча — сюда ведёт тап по отметке.
        public let position: AtlasPosition
        /// Главы, в которых персонаж здесь, по порядку.
        public let spines: [Int]
        public let visits: Int
        public var id: String { "\(place)@\(position.spine):\(position.offset)" }
    }

    /// Соседство: место в том же абзаце, что персонаж, или не дальше `window` знаков
    /// от его упоминания в той же главе (реплика персонажа и место в соседнем абзаце).
    /// `places` — номер имени → ключ места.
    public static func visits(mentions: [AtlasMention], character: Int, places: [Int: String], window: Int = 400) -> [Visit] {
        var characterMentions: [Int: [AtlasMention]] = [:]
        for mention in mentions where mention.entry == character {
            characterMentions[mention.position.spine, default: []].append(mention)
        }
        var result: [Visit] = []
        for mention in mentions {
            guard let place = places[mention.entry], let nearby = characterMentions[mention.position.spine] else { continue }
            let near = nearest(nearby, to: mention.position.offset)
            guard let near, near.paragraph == mention.paragraph || abs(near.position.offset - mention.position.offset) <= window
            else { continue }
            result.append(Visit(place: place, position: mention.position))
        }
        return result
    }

    /// Ближайшее по смещению упоминание (список отсортирован — текст шёл по порядку).
    private static func nearest(_ sorted: [AtlasMention], to offset: Int) -> AtlasMention? {
        var low = 0, high = sorted.count
        while low < high {
            let middle = (low + high) / 2
            if sorted[middle].position.offset < offset { low = middle + 1 } else { high = middle }
        }
        let around = [low - 1, low].filter { sorted.indices.contains($0) }.map { sorted[$0] }
        return around.min { abs($0.position.offset - offset) < abs($1.position.offset - offset) }
    }

    /// Встречи → остановки: одно и то же место подряд — одна остановка.
    public static func stops(_ visits: [Visit]) -> [Stop] {
        var result: [Stop] = []
        var current: (place: String, position: AtlasPosition, spines: [Int], visits: Int)?
        for visit in visits.sorted(by: { $0.position < $1.position }) {
            if let open = current, open.place == visit.place {
                var spines = open.spines
                if spines.last != visit.position.spine { spines.append(visit.position.spine) }
                current = (open.place, open.position, spines, open.visits + 1)
                continue
            }
            if let open = current { result.append(Stop(place: open.place, position: open.position, spines: open.spines, visits: open.visits)) }
            current = (visit.place, visit.position, [visit.position.spine], 1)
        }
        if let open = current { result.append(Stop(place: open.place, position: open.position, spines: open.spines, visits: open.visits)) }
        return result
    }
}

/// Граница спойлеров атласа — в одном месте: место видно, если впервые встретилось
/// не позже границы; маршрут — только из встреч до неё; переходы схемы — тоже.
/// Граница включительно. `nil` — «показать всё».
public enum AtlasGate {
    /// Граница: самое дальнее из сохранённого и нынешнего места чтения.
    public static func reached(stored: AtlasPosition?, current: AtlasPosition?) -> AtlasPosition? {
        switch (stored, current) {
        case let (stored?, current?): max(stored, current)
        case let (stored?, nil): stored
        case let (nil, current?): current
        case (nil, nil): nil
        }
    }

    public static func isVisible(_ position: AtlasPosition, limit: AtlasPosition?) -> Bool {
        guard let limit else { return true }
        return position <= limit
    }

    public static func places(_ places: [AtlasPlace], limit: AtlasPosition?) -> [AtlasPlace] {
        places.filter { isVisible($0.first, limit: limit) }
    }

    /// Маршрут до границы. Встречи режутся до слияния в остановки: остановка,
    /// начатая до границы, не несёт глав после неё. Места, ещё не встреченного, нет.
    public static func route(_ visits: [AtlasRoute.Visit], visiblePlaces: Set<String>, limit: AtlasPosition?) -> [AtlasRoute.Stop] {
        AtlasRoute.stops(visits.filter { isVisible($0.position, limit: limit) && visiblePlaces.contains($0.place) })
    }

    public static func mentions(_ mentions: [AtlasMention], limit: AtlasPosition?) -> [AtlasMention] {
        mentions.filter { isVisible($0.position, limit: limit) }
    }
}

/// Схема мест для вымышленных миров: места — узлы, переходы — рёбра. Переход —
/// два разных места подряд в тексте: в одной главе не дальше `window` знаков или
/// последнее место главы и первое следующей («из Шира — в Бри»).
public enum AtlasTransitions {
    public struct Edge: Sendable, Hashable, Identifiable {
        public let from: String
        public let to: String
        public var weight: Int
        public var id: String { "\(from)→\(to)" }
    }

    public static func edges(mentions: [AtlasMention], places: [Int: String], limit: AtlasPosition?, window: Int = 1500) -> [Edge] {
        var weights: [String: Edge] = [:]
        var previous: (place: String, position: AtlasPosition)?
        for mention in mentions {
            guard let place = places[mention.entry], AtlasGate.isVisible(mention.position, limit: limit) else { continue }
            defer { previous = (place, mention.position) }
            guard let last = previous, last.place != place else { continue }
            let near = last.position.spine == mention.position.spine
                ? mention.position.offset - last.position.offset <= window
                : mention.position.spine == last.position.spine + 1
            guard near else { continue }
            let (a, b) = last.place < place ? (last.place, place) : (place, last.place)
            weights["\(a)→\(b)", default: Edge(from: a, to: b, weight: 0)].weight += 1
        }
        return weights.values.sorted { ($0.weight, $1.id) > ($1.weight, $0.id) }
    }
}
