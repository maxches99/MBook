import Foundation

/// «Что почитать» (ADR-121): сколько есть времени, какое настроение, в каком виде.
/// Выбор хранится на устройстве и открывается в следующий раз тем же.
public struct ReadNextRequest: Codable, Hashable, Sendable {
    /// Сколько есть времени.
    public enum Time: String, Codable, CaseIterable, Sendable, Identifiable {
        case quarter, halfHour, hour, evening, any

        public var id: String { rawValue }

        public var title: String {
            switch self {
            case .quarter: String(localized: "15 мин")
            case .halfHour: String(localized: "30 мин")
            case .hour: String(localized: "Час")
            case .evening: String(localized: "Вечер")
            case .any: String(localized: "Не важно")
            }
        }

        /// Минут на чтение; nil — не важно. «Вечер» — два с половиной часа.
        public var minutes: Double? {
            switch self {
            case .quarter: 15
            case .halfHour: 30
            case .hour: 60
            case .evening: 150
            case .any: nil
            }
        }
    }

    /// Настроение. «Продолжить начатое», «из цикла» и «на иностранном» — отбор: без
    /// подходящих книг выдача пуста. «Полегче», «посерьёзнее» и «покороче» — предпочтение.
    public enum Mood: String, Codable, CaseIterable, Sendable, Identifiable {
        case lighter, serious, shorter, continueStarted, series, foreign

        public var id: String { rawValue }

        public var title: String {
            switch self {
            case .lighter: String(localized: "полегче")
            case .serious: String(localized: "посерьёзнее")
            case .shorter: String(localized: "покороче")
            case .continueStarted: String(localized: "продолжить начатое")
            case .series: String(localized: "из цикла")
            case .foreign: String(localized: "на иностранном")
            }
        }

        public var symbol: String {
            switch self {
            case .lighter: "leaf"
            case .serious: "brain.head.profile"
            case .shorter: "hourglass.bottomhalf.filled"
            case .continueStarted: "bookmark"
            case .series: "square.stack"
            case .foreign: "globe"
            }
        }

        /// Отбор, а не предпочтение.
        public var isFilter: Bool { [.continueStarted, .series, .foreign].contains(self) }

        /// «Полегче» и «посерьёзнее» вместе не бывают.
        public var opposite: Mood? {
            switch self {
            case .lighter: .serious
            case .serious: .lighter
            default: nil
            }
        }
    }

    /// В каком виде: текст (и сканы), аудиокнига, комикс.
    public enum Format: String, Codable, CaseIterable, Sendable, Identifiable {
        case text, audio, comic

        public var id: String { rawValue }

        public var title: String {
            switch self {
            case .text: String(localized: "Текст")
            case .audio: String(localized: "Аудио")
            case .comic: String(localized: "Комикс")
            }
        }

        public var symbol: String {
            switch self {
            case .text: "book"
            case .audio: "headphones"
            case .comic: "rectangle.split.2x2"
            }
        }

        public static func of(_ book: BookRecord) -> Format {
            if book.format.isAudio { return .audio }
            if book.isComic { return .comic }
            return .text
        }
    }

    public var time: Time
    public var moods: Set<Mood>
    /// Пусто — любой вид.
    public var formats: Set<Format>

    public init(time: Time = .any, moods: Set<Mood> = [], formats: Set<Format> = []) {
        self.time = time
        self.moods = moods
        self.formats = formats
        if moods.contains(.lighter), moods.contains(.serious) { self.moods.remove(.serious) }
    }

    /// Включить или выключить настроение; противоположное снимается.
    public mutating func toggle(_ mood: Mood) {
        if moods.contains(mood) {
            moods.remove(mood)
        } else {
            moods.insert(mood)
            if let opposite = mood.opposite { moods.remove(opposite) }
        }
    }

    public mutating func toggle(_ format: Format) {
        if formats.contains(format) { formats.remove(format) } else { formats.insert(format) }
        // Все три — то же, что ни одного.
        if formats.count == Format.allCases.count { formats = [] }
    }

    // MARK: - Хранение

    static let defaultsKey = "readNext.request"

    /// Последний выбор на этом устройстве; не разобрать — запрос по умолчанию.
    public static func load(defaults: UserDefaults = .standard) -> ReadNextRequest {
        guard let data = defaults.data(forKey: defaultsKey),
              let request = try? JSONDecoder().decode(ReadNextRequest.self, from: data) else { return ReadNextRequest() }
        return request
    }

    public func save(defaults: UserDefaults = .standard) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(self) else { return }
        defaults.set(data, forKey: Self.defaultsKey)
    }

    /// Неизвестные значения из будущей версии пропускаются, а не роняют весь выбор.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let time = (try? container.decode(String.self, forKey: .time)).flatMap(Time.init(rawValue:)) ?? .any
        let moods = (try? container.decode([String].self, forKey: .moods)) ?? []
        let formats = (try? container.decode([String].self, forKey: .formats)) ?? []
        self.init(time: time, moods: Set(moods.compactMap(Mood.init(rawValue:))),
                  formats: Set(formats.compactMap(Format.init(rawValue:))))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(time.rawValue, forKey: .time)
        try container.encode(moods.map(\.rawValue).sorted(), forKey: .moods)
        try container.encode(formats.map(\.rawValue).sorted(), forKey: .formats)
    }

    private enum CodingKeys: String, CodingKey { case time, moods, formats }
}
