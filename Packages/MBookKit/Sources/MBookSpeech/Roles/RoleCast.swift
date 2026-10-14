import Foundation

/// Системный голос для роли: кроме имени и качества — пол (`AVSpeechSynthesisVoice.gender`).
public struct RoleVoice: Sendable, Hashable, Identifiable {
    public let id: String
    public let name: String
    public let language: String
    public let gender: VoiceGender?
    public let quality: SpeechVoices.Quality
    public let isPersonal: Bool

    public init(id: String, name: String, language: String, gender: VoiceGender?,
                quality: SpeechVoices.Quality = .standard, isPersonal: Bool = false) {
        self.id = id
        self.name = name
        self.language = language
        self.gender = gender
        self.quality = quality
        self.isPersonal = isPersonal
    }
}

/// Персонаж в «радиоспектакле»: кем озвучен и как отличается от соседей по голосу.
public struct CastMember: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public var gender: VoiceGender?
    /// Пол выбрал читатель — приметы его не меняют.
    public var genderIsManual: Bool
    public var voiceID: String?
    /// Голос выбрал читатель — раздача его не трогает.
    public var voiceIsManual: Bool
    /// Высота и темп относительно голоса: различие, когда голосов меньше, чем персонажей.
    public var pitch: Float
    public var rate: Float
    /// Объединён с другим персонажем: «Наташа» и «Натали» — один человек.
    public var mergedInto: String?
    /// Сколько реплик услышано — порядок в списке.
    public var lines: Int

    public init(id: String, name: String, gender: VoiceGender? = nil, genderIsManual: Bool = false, voiceID: String? = nil,
                voiceIsManual: Bool = false, pitch: Float = 1, rate: Float = 1, mergedInto: String? = nil, lines: Int = 0) {
        self.id = id
        self.name = name
        self.gender = gender
        self.genderIsManual = genderIsManual
        self.voiceID = voiceID
        self.voiceIsManual = voiceIsManual
        self.pitch = pitch
        self.rate = rate
        self.mergedInto = mergedInto
        self.lines = lines
    }

    /// Реплики неизвестно чьи — свои «персонажи» по полу.
    public var isUnknown: Bool { id.hasPrefix("?") }
}

/// Состав книги: персонажи, их голоса и голос рассказчика. Хранится у книги;
/// голос, однажды выданный персонажу, дальше не меняется сам — один персонаж,
/// один голос во всей книге.
public struct RoleCast: Codable, Sendable, Equatable {
    public static let unknownMale = "?male"
    public static let unknownFemale = "?female"
    public static let unknown = "?"

    public var members: [String: CastMember]
    /// Порядок появления: по нему раздаются голоса — раздача не зависит от словаря.
    public var order: [String]
    /// Голос рассказчика; nil — тот же, что у обычного чтения вслух (и «Мой голос»).
    public var narratorVoiceID: String?

    public init(members: [String: CastMember] = [:], order: [String] = [], narratorVoiceID: String? = nil) {
        self.members = members
        self.order = order
        self.narratorVoiceID = narratorVoiceID
    }

    /// Итоговый персонаж с учётом объединений.
    public func resolve(_ id: String) -> String {
        var current = id
        var seen: Set<String> = []
        while let next = members[current]?.mergedInto, !seen.contains(next) {
            seen.insert(current)
            current = next
        }
        return current
    }

    /// Кто озвучивает реплику: персонаж, а если неизвестен — «неизвестный» нужного пола.
    public func member(for attribution: LineAttribution) -> CastMember? {
        if let speaker = attribution.speaker, members[speaker] != nil { return members[resolve(speaker)] }
        switch attribution.gender {
        case .male: return members[Self.unknownMale]
        case .female: return members[Self.unknownFemale]
        case nil: return members[Self.unknown]
        }
    }

    /// Учесть реплики главы: новые персонажи появляются в составе, у известных
    /// растёт счётчик, пол уточняется голосами (если читатель не задал его сам).
    public mutating func note(_ attributions: [LineAttribution], votes: [String: GenderVotes]) {
        var counts: [String: Int] = [:]
        for attribution in attributions {
            let id: String
            if let speaker = attribution.speaker {
                id = speaker
                if members[speaker] == nil {
                    members[speaker] = CastMember(id: speaker, name: attribution.name ?? speaker)
                    order.append(speaker)
                }
            } else {
                id = switch attribution.gender {
                case .male: Self.unknownMale
                case .female: Self.unknownFemale
                case nil: Self.unknown
                }
                if members[id] == nil {
                    members[id] = CastMember(id: id, name: id, gender: attribution.gender)
                    order.append(id)
                }
            }
            counts[id, default: 0] += 1
        }
        for (id, count) in counts {
            let lines = members[id]?.lines ?? 0
            members[id]?.lines = max(lines, count)
        }
        for (id, vote) in votes {
            guard var member = members[id], !member.genderIsManual, !member.isUnknown, let gender = vote.resolved else { continue }
            member.gender = gender
            members[id] = member
        }
    }

    /// Объединить: реплики `id` звучат голосом `target`.
    public mutating func merge(_ id: String, into target: String) {
        let finalTarget = resolve(target)
        guard id != finalTarget, members[id] != nil, members[finalTarget] != nil else { return }
        members[id]?.mergedInto = finalTarget
        let moved = members[id]?.lines ?? 0
        members[finalTarget]?.lines += moved
        // Всё, что было объединено с `id`, теперь тоже с целью.
        for key in members.keys where members[key]?.mergedInto == id { members[key]?.mergedInto = finalTarget }
    }

    public mutating func unmerge(_ id: String) {
        members[id]?.mergedInto = nil
    }

    public mutating func setVoice(_ voiceID: String?, for id: String) {
        guard members[id] != nil else { return }
        members[id]?.voiceID = voiceID
        members[id]?.voiceIsManual = voiceID != nil
        members[id]?.pitch = 1
        members[id]?.rate = 1
    }

    public mutating func setGender(_ gender: VoiceGender?, for id: String) {
        guard var member = members[id] else { return }
        member.gender = gender
        member.genderIsManual = gender != nil
        // Голос не того пола, выданный автоматически, — раздать заново.
        if !member.voiceIsManual { member.voiceID = nil }
        members[id] = member
    }

    /// Видимые в списке: без объединённых, по числу реплик, неизвестные — в конце.
    public var visibleMembers: [CastMember] {
        members.values.filter { $0.mergedInto == nil }
            .sorted { a, b in
                if a.isUnknown != b.isUnknown { return !a.isUnknown }
                if a.lines != b.lines { return a.lines > b.lines }
                return a.name < b.name
            }
    }
}

/// Раздача голосов. Детерминирована: зависит только от состава (порядка
/// появления) и списка голосов — на iPhone и Mac с теми же голосами одинакова.
public enum RoleCasting {
    /// Различия, когда один голос достаётся нескольким: высота и темп. Не больше
    /// ±15 % — дальше голос звучит мультяшно.
    public static let variations: [(pitch: Float, rate: Float)] = [
        (1, 1), (1.12, 1), (0.9, 0.97), (1.2, 1.04), (0.85, 1.02), (1.06, 0.95), (0.94, 1.05),
    ]

    /// Выдать голоса тем, у кого их нет (и тем, у кого автоматический голос
    /// другого пола, если пол стал известен). Голос рассказчика персонажам —
    /// только если других нет.
    public static func assign(_ cast: inout RoleCast, voices: [RoleVoice], narratorVoiceID: String?) {
        let ordinary = voices.filter { !$0.isPersonal }
        guard !ordinary.isEmpty else { return }
        let available = Set(voices.map(\.id))
        var usage: [String: Int] = [:]
        for id in cast.order {
            guard let member = cast.members[id], member.mergedInto == nil, let voice = member.voiceID else { continue }
            if available.contains(voice) || member.voiceIsManual { usage[voice, default: 0] += 1 }
        }
        for id in cast.order {
            guard var member = cast.members[id], member.mergedInto == nil else { continue }
            if let voice = member.voiceID {
                let known = voices.first { $0.id == voice }
                let keeps = member.voiceIsManual
                    || (known != nil && (member.gender == nil || known?.gender == nil || known?.gender == member.gender))
                if keeps { continue }
                usage[voice, default: 1] -= 1
            }
            let pool = pool(for: member.gender, from: ordinary, narrator: narratorVoiceID)
            guard let chosen = pool.min(by: { (usage[$0.id] ?? 0, index(of: $0, in: pool)) < (usage[$1.id] ?? 0, index(of: $1, in: pool)) })
            else { continue }
            let used = usage[chosen.id] ?? 0
            let variation = variations[used % variations.count]
            member.voiceID = chosen.id
            member.voiceIsManual = false
            member.pitch = variation.pitch
            member.rate = variation.rate
            usage[chosen.id] = used + 1
            cast.members[id] = member
        }
    }

    /// Голоса нужного пола, лучшие первыми; без голоса рассказчика, если есть другие.
    static func pool(for gender: VoiceGender?, from voices: [RoleVoice], narrator: String?) -> [RoleVoice] {
        let matching = gender.map { gender in voices.filter { $0.gender == gender } } ?? voices
        let base = matching.isEmpty ? voices : matching
        let withoutNarrator = base.filter { $0.id != narrator }
        let chosen = withoutNarrator.isEmpty ? base : withoutNarrator
        return chosen.sorted { a, b in
            if a.quality != b.quality { return a.quality > b.quality }
            return a.id < b.id
        }
    }

    private static func index(of voice: RoleVoice, in pool: [RoleVoice]) -> Int {
        pool.firstIndex(of: voice) ?? .max
    }
}
