import Foundation
import MBookDomain

/// Общее состояние сессии «Читать вместе» у одного участника (ADR-100). Чистая
/// структура без SharePlay: свои действия превращаются в сообщения, чужие сообщения
/// сливаются. Слияние коммутативно и идемпотентно — порядок и повторы не важны:
///
/// - ведущий и указка — регистры «последний побеждает» по отметке;
/// - место — по регистру на каждого отправителя, место ведущего — регистр ведущего;
///   поэтому место, пришедшее раньше смены ведущего, не теряется;
/// - выделения — множество с метками удаления: удалённое не воскресает;
/// - участники — регистр на каждого, уход тоже отметка.
public struct ReadTogetherState: Hashable, Sendable {
    /// Что поменялось от сообщения — чтобы не перерисовывать лишнего.
    public struct Changes: OptionSet, Sendable, Hashable {
        public let rawValue: Int
        public init(rawValue: Int) { self.rawValue = rawValue }

        public static let leader = Changes(rawValue: 1 << 0)
        public static let place = Changes(rawValue: 1 << 1)
        public static let highlights = Changes(rawValue: 1 << 2)
        public static let pointer = Changes(rawValue: 1 << 3)
        public static let participants = Changes(rawValue: 1 << 4)
        public static let fileRequest = Changes(rawValue: 1 << 5)
    }

    public let me: UUID
    public private(set) var clock: UInt64 = 0
    public private(set) var leader: ReadTogetherStamped<UUID>?
    public private(set) var places: [UUID: ReadTogetherStamped<ReadTogetherPlace>] = [:]
    public private(set) var participants: [UUID: ReadTogetherStamped<ReadTogetherParticipant>] = [:]
    public private(set) var highlights: [UUID: ReadTogetherHighlight] = [:]
    public private(set) var removed: Set<UUID> = []
    public private(set) var pointer: ReadTogetherStamped<ReadTogetherPointer?>?
    /// Кто просил файл книги — пока не отправили или не отказали.
    public private(set) var fileRequests: Set<UUID> = []

    public init(me: UUID) {
        self.me = me
    }

    // MARK: - Что видно

    /// Кто ведёт. Ведущий вышел (нет среди `active`) — ведёт участник с наименьшим id
    /// из оставшихся: так все без лишних сообщений выберут одного и того же.
    public func leaderID(active: Set<UUID>? = nil) -> UUID? {
        guard let chosen = leader?.value else { return nil }
        // Без списка присутствующих верим назначенному, пока он сам не вышел: его
        // «привет» мог просто ещё не дойти.
        if active == nil, !hasLeft(chosen) { return chosen }
        let candidates = (active ?? Set(participants.keys)).union([me]).filter { !hasLeft($0) }
        if candidates.contains(chosen) { return chosen }
        return candidates.min { $0.uuidString < $1.uuidString }
    }

    public func isLeader(active: Set<UUID>? = nil) -> Bool { leaderID(active: active) == me }

    /// Место ведущего — если он его уже прислал (или это мы сами).
    public func leaderPlace(active: Set<UUID>? = nil) -> ReadTogetherPlace? {
        leaderID(active: active).flatMap { places[$0]?.value }
    }

    /// Общие выделения, которые ещё не убрали, — по порядку в книге.
    public var visibleHighlights: [ReadTogetherHighlight] {
        highlights.values
            .filter { !removed.contains($0.id) }
            .sorted { ($0.spineIndex, $0.start, $0.id.uuidString) < ($1.spineIndex, $1.start, $1.id.uuidString) }
    }

    public var currentPointer: ReadTogetherPointer? { pointer?.value }

    /// Участники, которые не вышли, кроме меня.
    public var others: [UUID: ReadTogetherParticipant] {
        participants.filter { $0.key != me && !$0.value.value.hasLeft }.mapValues(\.value)
    }

    private func hasLeft(_ id: UUID) -> Bool { participants[id]?.value.hasLeft ?? false }

    /// Номер цвета участника: по порядку id среди всех, кого знаем, — у двоих цвета
    /// всегда разные, и у всех участников одинаковые.
    public func colorIndex(of id: UUID) -> Int {
        let everyone = Set(participants.keys).union([me, id]).sorted { $0.uuidString < $1.uuidString }
        return everyone.firstIndex(of: id) ?? 0
    }

    // MARK: - Свои действия

    private mutating func tick() -> ReadTogetherStamp {
        clock += 1
        return ReadTogetherStamp(clock: clock, author: me)
    }

    private func message(_ body: ReadTogetherMessage.Body) -> ReadTogetherMessage {
        ReadTogetherMessage(sender: me, body: body)
    }

    /// Представиться: имя и есть ли книга.
    public mutating func hello(name: String?, availability: ReadTogetherAvailability) -> ReadTogetherMessage {
        let value = ReadTogetherStamped(ReadTogetherParticipant(name: name, availability: availability), stamp: tick())
        participants[me] = value
        return message(.hello(value))
    }

    /// Выйти: участник помечается ушедшим, ведущего выберут из оставшихся.
    public mutating func leave() -> ReadTogetherMessage {
        var participant = participants[me]?.value ?? ReadTogetherParticipant(name: nil, availability: .missing)
        participant.hasLeft = true
        let value = ReadTogetherStamped(participant, stamp: tick())
        participants[me] = value
        return message(.hello(value))
    }

    /// Своя страница сдвинулась.
    public mutating func move(to place: ReadTogetherPlace) -> ReadTogetherMessage {
        let value = ReadTogetherStamped(place, stamp: tick())
        places[me] = value
        return message(.place(value))
    }

    /// Взять ведущего себе или передать другому.
    public mutating func setLeader(_ id: UUID) -> ReadTogetherMessage {
        let value = ReadTogetherStamped(id, stamp: tick())
        leader = value
        return message(.leader(value))
    }

    public mutating func share(_ highlight: ReadTogetherHighlight) -> ReadTogetherMessage {
        highlights[highlight.id] = highlight
        return message(.highlight(highlight))
    }

    public mutating func unshare(_ id: UUID) -> ReadTogetherMessage {
        removed.insert(id)
        highlights[id] = nil
        return message(.unhighlight(id))
    }

    public mutating func point(_ value: ReadTogetherPointer?) -> ReadTogetherMessage {
        let stamped = ReadTogetherStamped(value, stamp: tick())
        pointer = stamped
        return message(.pointer(stamped))
    }

    public func requestFile() -> ReadTogetherMessage { message(.requestFile) }

    /// Просьбу о файле разобрали: отправили или отказали.
    public mutating func dismissFileRequest(from id: UUID) { fileRequests.remove(id) }

    /// Всё, что знаем, — для новичка.
    public var snapshot: ReadTogetherMessage {
        message(.snapshot(ReadTogetherSnapshot(
            leader: leader,
            places: Array(places.values).sorted { $0.stamp < $1.stamp },
            participants: participants,
            highlights: visibleHighlights,
            removed: removed.sorted { $0.uuidString < $1.uuidString },
            pointer: pointer
        )))
    }

    // MARK: - Чужие сообщения

    /// Слить пришедшее. Своё эхо и сообщения не по силам этой версии — пропускаются.
    @discardableResult
    public mutating func apply(_ message: ReadTogetherMessage) -> Changes {
        guard message.isApplicable, message.sender != me else { return [] }
        switch message.body {
        case .hello(let value): return merge(participant: value, of: message.sender)
        case .place(let value): return merge(place: value, of: message.sender)
        case .leader(let value): return merge(leader: value)
        case .highlight(let value): return merge(highlight: value)
        case .unhighlight(let id): return merge(removed: id)
        case .pointer(let value): return merge(pointer: value)
        case .snapshot(let snapshot): return merge(snapshot)
        case .requestFile:
            observe(nil)
            let inserted = fileRequests.insert(message.sender).inserted
            return inserted ? .fileRequest : []
        case .unknown: return []
        }
    }

    private mutating func observe(_ stamp: ReadTogetherStamp?) {
        if let stamp { clock = max(clock, stamp.clock) }
    }

    private mutating func merge(_ snapshot: ReadTogetherSnapshot) -> Changes {
        var changes: Changes = []
        if let leader = snapshot.leader { changes.formUnion(merge(leader: leader)) }
        for place in snapshot.places { changes.formUnion(merge(place: place, of: place.stamp.author)) }
        for (id, participant) in snapshot.participants { changes.formUnion(merge(participant: participant, of: id)) }
        for id in snapshot.removed { changes.formUnion(merge(removed: id)) }
        for highlight in snapshot.highlights { changes.formUnion(merge(highlight: highlight)) }
        if let pointer = snapshot.pointer { changes.formUnion(merge(pointer: pointer)) }
        return changes
    }

    private mutating func merge(participant value: ReadTogetherStamped<ReadTogetherParticipant>, of id: UUID) -> Changes {
        observe(value.stamp)
        // Про себя знаем лучше всех: чужая копия нашего «привета» нас не перепишет.
        guard id != me else { return [] }
        if let old = participants[id], old.stamp >= value.stamp { return [] }
        participants[id] = value
        return .participants
    }

    private mutating func merge(place value: ReadTogetherStamped<ReadTogetherPlace>, of id: UUID) -> Changes {
        observe(value.stamp)
        guard id != me else { return [] }
        if let old = places[id], old.stamp >= value.stamp { return [] }
        places[id] = value
        return .place
    }

    private mutating func merge(leader value: ReadTogetherStamped<UUID>) -> Changes {
        observe(value.stamp)
        if let old = leader, old.stamp >= value.stamp { return [] }
        let changed = leader?.value != value.value
        leader = value
        return changed ? [.leader, .place] : []
    }

    private mutating func merge(highlight value: ReadTogetherHighlight) -> Changes {
        guard !removed.contains(value.id), highlights[value.id] != value else { return [] }
        highlights[value.id] = value
        return .highlights
    }

    private mutating func merge(removed id: UUID) -> Changes {
        guard removed.insert(id).inserted else { return [] }
        highlights[id] = nil
        return .highlights
    }

    private mutating func merge(pointer value: ReadTogetherStamped<ReadTogetherPointer?>) -> Changes {
        observe(value.stamp)
        if let old = pointer, old.stamp >= value.stamp { return [] }
        pointer = value
        return .pointer
    }
}
