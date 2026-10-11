import Foundation
import MBookDomain

// «Читать вместе» через SharePlay (ADR-100): что ходит между участниками.
//
// Сообщения — свой JSON поверх `GroupSessionMessenger` (данные, а не Codable-тип
// фреймворка): так разбор под нашим контролем и проверяется тестами без FaceTime.
// Доставка не гарантирует ни порядка, ни того, что дойдёт всё: каждое значение несёт
// свою отметку (счётчик Лэмпорта и автора), и слияние выбирает свежее по ней, а не по
// времени прихода. Поэтому любое сообщение можно прислать ещё раз — ничего не сломается.

/// Отметка значения: счётчик Лэмпорта и кто его поставил. Сравнение — по счётчику,
/// при равенстве — по автору, чтобы у всех участников победило одно и то же.
public struct ReadTogetherStamp: Codable, Hashable, Sendable, Comparable {
    public var clock: UInt64
    public var author: UUID

    public init(clock: UInt64, author: UUID) {
        self.clock = clock
        self.author = author
    }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.clock != rhs.clock ? lhs.clock < rhs.clock : lhs.author.uuidString < rhs.author.uuidString
    }
}

/// Значение с отметкой — регистр «последний побеждает».
public struct ReadTogetherStamped<Value: Codable & Hashable & Sendable>: Codable, Hashable, Sendable {
    public var value: Value
    public var stamp: ReadTogetherStamp

    public init(_ value: Value, stamp: ReadTogetherStamp) {
        self.value = value
        self.stamp = stamp
    }
}

/// Книга сессии: по ней участник находит свою копию — по хешу файла, потом по
/// названию и автору (`ReadTogetherMatch`).
public struct ReadTogetherBook: Codable, Hashable, Sendable {
    public var contentHash: String
    public var title: String
    public var authors: [String]
    /// `BookFormat.rawValue` строкой: формат, которого эта версия не знает, не ломает разбор.
    public var format: String
    public var fileSize: Int

    public init(contentHash: String, title: String, authors: [String], format: String, fileSize: Int) {
        self.contentHash = contentHash
        self.title = title
        self.authors = authors
        self.format = format
        self.fileSize = fileSize
    }
}

/// Есть ли у участника книга сессии.
public enum ReadTogetherAvailability: String, Codable, Hashable, Sendable {
    /// Тот же файл: места совпадают до знака.
    case same
    /// Та же книга другим файлом (другая редакция, формат): место — по доле книги.
    case similar
    /// Книги нет.
    case missing

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        // Неизвестное значение из новой версии — как будто книги нет: так безопаснее.
        self = Self(rawValue: raw) ?? .missing
    }
}

/// Участник: имя, которое он сам выбрал (или никакого), и есть ли у него книга.
public struct ReadTogetherParticipant: Codable, Hashable, Sendable {
    public var name: String?
    public var availability: ReadTogetherAvailability
    /// Вышел из сессии сам («Выйти»). Отметка — у регистра: поздний «привет» после
    /// ухода с меньшим счётчиком его не воскресит.
    public var hasLeft: Bool

    public init(name: String?, availability: ReadTogetherAvailability, hasLeft: Bool = false) {
        self.name = name
        self.availability = availability
        self.hasLeft = hasLeft
    }
}

/// Место ведущего: начало его страницы. `exact` — у ведущего тот же файл, что у
/// начавшего сессию, и смещениям можно верить; иначе — только доля книги.
public struct ReadTogetherPlace: Codable, Hashable, Sendable {
    public var locator: ReadingLocator
    public var exact: Bool

    public init(locator: ReadingLocator, exact: Bool) {
        self.locator = locator
        self.exact = exact
    }
}

/// Временное общее выделение: видно всем, пока идёт сессия, в цвете автора.
/// Смещения — в тексте главы без мягких переносов, как у цитат.
public struct ReadTogetherHighlight: Codable, Hashable, Sendable, Identifiable {
    /// Длиннее текст выделения в сообщение не кладём: сообщения SharePlay маленькие.
    public static let textLimit = 600

    public var id: UUID
    public var author: UUID
    public var spineIndex: Int
    public var start: Int
    public var end: Int
    public var text: String
    public var exact: Bool

    public init(id: UUID = UUID(), author: UUID, spineIndex: Int, start: Int, end: Int, text: String, exact: Bool) {
        self.id = id
        self.author = author
        self.spineIndex = spineIndex
        self.start = start
        self.end = end
        self.text = String(text.prefix(Self.textLimit))
        self.exact = exact
    }
}

/// Общая указка: предложение, которое сейчас читают вслух, или место «я здесь».
public struct ReadTogetherPointer: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Hashable, Sendable {
        /// Ведущий читает вслух, приложение следит за предложением.
        case reading
        /// Тапнули по фразе: «я здесь».
        case here

        public init(from decoder: Decoder) throws {
            let raw = try decoder.singleValueContainer().decode(String.self)
            self = Self(rawValue: raw) ?? .here
        }
    }

    public var kind: Kind
    public var spineIndex: Int
    public var start: Int
    public var end: Int
    public var exact: Bool

    public init(kind: Kind, spineIndex: Int, start: Int, end: Int, exact: Bool) {
        self.kind = kind
        self.spineIndex = spineIndex
        self.start = start
        self.end = end
        self.exact = exact
    }
}

/// Всё общее состояние разом — новичку или после разрыва. Слияние снимка то же, что
/// у отдельных сообщений: повторный снимок ничего не меняет.
public struct ReadTogetherSnapshot: Codable, Hashable, Sendable {
    public var leader: ReadTogetherStamped<UUID>?
    public var places: [ReadTogetherStamped<ReadTogetherPlace>]
    public var participants: [UUID: ReadTogetherStamped<ReadTogetherParticipant>]
    public var highlights: [ReadTogetherHighlight]
    public var removed: [UUID]
    public var pointer: ReadTogetherStamped<ReadTogetherPointer?>?

    public init(
        leader: ReadTogetherStamped<UUID>? = nil,
        places: [ReadTogetherStamped<ReadTogetherPlace>] = [],
        participants: [UUID: ReadTogetherStamped<ReadTogetherParticipant>] = [:],
        highlights: [ReadTogetherHighlight] = [],
        removed: [UUID] = [],
        pointer: ReadTogetherStamped<ReadTogetherPointer?>? = nil
    ) {
        self.leader = leader
        self.places = places
        self.participants = participants
        self.highlights = highlights
        self.removed = removed
        self.pointer = pointer
    }
}

/// Сообщение сессии. Версионировано двумя числами: `version` — какой версией
/// протокола написано, `minimumVersion` — какая нужна, чтобы его понять. Новые поля и
/// новые виды сообщений добавляются без подъёма `minimumVersion` — старые версии их
/// пропускают; несовместимое изменение поднимает его, и старая версия такое сообщение
/// честно игнорирует, а не толкует неверно.
public struct ReadTogetherMessage: Hashable, Sendable {
    public static let version = 1

    public enum Body: Hashable, Sendable {
        /// Кто я и есть ли у меня книга.
        case hello(ReadTogetherStamped<ReadTogetherParticipant>)
        /// Где страница отправителя (шлёт ведущий).
        case place(ReadTogetherStamped<ReadTogetherPlace>)
        /// Кто ведёт: взял сам или передали.
        case leader(ReadTogetherStamped<UUID>)
        /// Новое общее выделение.
        case highlight(ReadTogetherHighlight)
        /// Общее выделение убрали.
        case unhighlight(UUID)
        /// Указка: читаемое предложение, «я здесь» или ничего.
        case pointer(ReadTogetherStamped<ReadTogetherPointer?>)
        /// Всё состояние — новичку.
        case snapshot(ReadTogetherSnapshot)
        /// «Пришлите файл книги» — у отправителя её нет.
        case requestFile
        /// Вид из новой версии: разбирается, но не применяется.
        case unknown(String)
    }

    public var version: Int
    public var minimumVersion: Int
    public var sender: UUID
    public var body: Body

    public init(sender: UUID, body: Body, version: Int = Self.version, minimumVersion: Int = 1) {
        self.version = version
        self.minimumVersion = minimumVersion
        self.sender = sender
        self.body = body
    }

    /// Можно ли применять: сообщение не требует версии новее нашей и вид известен.
    public var isApplicable: Bool {
        guard minimumVersion <= Self.version else { return false }
        if case .unknown = body { return false }
        return true
    }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try encoder.encode(self)
    }

    /// Разобрать пришедшее. Испорченное — nil: одна битая посылка не роняет сессию.
    public static func decode(_ data: Data) -> ReadTogetherMessage? {
        try? JSONDecoder().decode(ReadTogetherMessage.self, from: data)
    }
}

extension ReadTogetherMessage: Codable {
    private enum Keys: String, CodingKey {
        case version = "v", minimumVersion = "min", sender, kind, data
    }

    private enum Kind: String {
        case hello, place, leader, highlight, unhighlight, pointer, snapshot, requestFile
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        version = try c.decode(Int.self, forKey: .version)
        minimumVersion = try c.decodeIfPresent(Int.self, forKey: .minimumVersion) ?? 1
        sender = try c.decode(UUID.self, forKey: .sender)
        let kind = try c.decode(String.self, forKey: .kind)
        // Сообщение, которое нам не по силам, не разбираем дальше: его поля могли
        // поменять смысл.
        guard minimumVersion <= Self.version, let known = Kind(rawValue: kind) else {
            body = .unknown(kind)
            return
        }
        switch known {
        case .hello: body = .hello(try c.decode(ReadTogetherStamped<ReadTogetherParticipant>.self, forKey: .data))
        case .place: body = .place(try c.decode(ReadTogetherStamped<ReadTogetherPlace>.self, forKey: .data))
        case .leader: body = .leader(try c.decode(ReadTogetherStamped<UUID>.self, forKey: .data))
        case .highlight: body = .highlight(try c.decode(ReadTogetherHighlight.self, forKey: .data))
        case .unhighlight: body = .unhighlight(try c.decode(UUID.self, forKey: .data))
        case .pointer: body = .pointer(try c.decode(ReadTogetherStamped<ReadTogetherPointer?>.self, forKey: .data))
        case .snapshot: body = .snapshot(try c.decode(ReadTogetherSnapshot.self, forKey: .data))
        case .requestFile: body = .requestFile
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        try c.encode(version, forKey: .version)
        if minimumVersion != 1 { try c.encode(minimumVersion, forKey: .minimumVersion) }
        try c.encode(sender, forKey: .sender)
        switch body {
        case .hello(let value):
            try c.encode(Kind.hello.rawValue, forKey: .kind)
            try c.encode(value, forKey: .data)
        case .place(let value):
            try c.encode(Kind.place.rawValue, forKey: .kind)
            try c.encode(value, forKey: .data)
        case .leader(let value):
            try c.encode(Kind.leader.rawValue, forKey: .kind)
            try c.encode(value, forKey: .data)
        case .highlight(let value):
            try c.encode(Kind.highlight.rawValue, forKey: .kind)
            try c.encode(value, forKey: .data)
        case .unhighlight(let value):
            try c.encode(Kind.unhighlight.rawValue, forKey: .kind)
            try c.encode(value, forKey: .data)
        case .pointer(let value):
            try c.encode(Kind.pointer.rawValue, forKey: .kind)
            try c.encode(value, forKey: .data)
        case .snapshot(let value):
            try c.encode(Kind.snapshot.rawValue, forKey: .kind)
            try c.encode(value, forKey: .data)
        case .requestFile:
            try c.encode(Kind.requestFile.rawValue, forKey: .kind)
        case .unknown(let kind):
            try c.encode(kind, forKey: .kind)
        }
    }
}
