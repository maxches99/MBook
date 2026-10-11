import CoreGraphics
import Foundation
import MBookDomain

/// Место в ленте (манхва, вебтун): страница и доля её высоты у верхнего края экрана.
public struct StripLocation: Equatable, Sendable {
    public var page: Int
    /// 0 — верх страницы у верхнего края экрана, 0,5 — середина.
    public var fraction: Double

    public init(page: Int, fraction: Double = 0) {
        self.page = page
        self.fraction = min(max(fraction, 0), 1)
    }

    /// В `ReadingLocator` доля лежит в `characterOffset` (десятитысячные: у страницы
    /// комикса символов нет, а глава — это страница), общий прогресс — с учётом доли.
    public func locator(pageCount: Int) -> ReadingLocator {
        var locator = ReadingLocator(spineIndex: page, characterOffset: Int((fraction * 10_000).rounded()))
        locator.progression = pageCount > 0 ? min(1, (Double(page) + fraction) / Double(pageCount)) : 0
        return locator
    }

    public init(locator: ReadingLocator, pageCount: Int) {
        let page = min(max(locator.spineIndex, 0), max(pageCount - 1, 0))
        self.init(page: page, fraction: Double(min(max(locator.characterOffset, 0), 10_000)) / 10_000)
    }
}

/// Лента: страницы встык по ширине экрана, непрерывная прокрутка (ADR-076).
public enum ComicStrip {
    /// Высокие узкие страницы (высота больше ширины вдвое) — вебтун: лента удобнее
    /// листания. Решает большинство известных размеров, а не первая страница
    /// (обложка у вебтунов бывает обычной).
    public static func looksLikeWebtoon(_ sizes: [CGSize?], ratio: CGFloat = 2) -> Bool {
        let known = sizes.compactMap { $0 }.filter { $0.width > 0 && $0.height > 0 }
        guard !known.isEmpty else { return false }
        let tall = known.filter { $0.height / $0.width > ratio }.count
        return tall * 2 > known.count
    }

    /// Высота страницы в ленте шириной `width`; размер неизвестен — по пропорции 2:3.
    public static func height(of size: CGSize?, width: CGFloat) -> CGFloat {
        guard let size, size.width > 0, size.height > 0 else { return width * 1.5 }
        return width * size.height / size.width
    }

    /// Место по рамкам страниц в координатах ленты (верх экрана — `top`): страница,
    /// которая пересекает верхний край, и доля её высоты над ним.
    public static func location(frames: [(page: Int, minY: CGFloat, height: CGFloat)], top: CGFloat) -> StripLocation? {
        let sorted = frames.sorted { $0.minY < $1.minY }
        guard let first = sorted.first else { return nil }
        let hit = sorted.last { $0.minY <= top + 0.5 } ?? first
        guard hit.height > 0 else { return StripLocation(page: hit.page) }
        return StripLocation(page: hit.page, fraction: Double((top - hit.minY) / hit.height))
    }

    /// Якорь для `ScrollViewProxy.scrollTo(_:anchor:)`, чтобы доля `fraction` страницы
    /// высотой `pageHeight` встала к верху экрана высотой `viewportHeight`. Якорь
    /// совмещает точку страницы с той же точкой экрана, отсюда деление; страница ниже
    /// экрана — только к своему верху.
    public static func anchor(fraction: Double, pageHeight: CGFloat, viewportHeight: CGFloat) -> CGFloat {
        guard fraction > 0, pageHeight > viewportHeight, viewportHeight > 0 else { return 0 }
        let value = CGFloat(fraction) / (1 - viewportHeight / pageHeight)
        return min(max(value, 0), 1)
    }
}

/// Настройки просмотра комикса (ADR-076): лента или листание, обрезка полей,
/// развороты, улучшение слабых сканов.
public struct ComicViewSettings: Codable, Equatable, Sendable {
    /// Лента вместо листания; nil — не выбирали (тогда предложим ленту вебтуну).
    public var strip: Bool?
    /// Обрезать однотонные поля по краям страницы.
    public var cropMargins = false
    /// Склеенный разворот на iPhone в портрете — половинами.
    public var splitSpreads = true
    /// В режиме двух страниц обложка одна.
    public var coverAlone = true
    /// Пары сдвинуты на страницу.
    public var shiftPairs = false
    /// Улучшать слабые сканы (страница заметно меньше экрана).
    public var enhance = false

    public init(strip: Bool? = nil, cropMargins: Bool = false, splitSpreads: Bool = true, coverAlone: Bool = true,
                shiftPairs: Bool = false, enhance: Bool = false) {
        self.strip = strip
        self.cropMargins = cropMargins
        self.splitSpreads = splitSpreads
        self.coverAlone = coverAlone
        self.shiftPairs = shiftPairs
        self.enhance = enhance
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        strip = try container.decodeIfPresent(Bool.self, forKey: .strip)
        cropMargins = try container.decodeIfPresent(Bool.self, forKey: .cropMargins) ?? false
        splitSpreads = try container.decodeIfPresent(Bool.self, forKey: .splitSpreads) ?? true
        coverAlone = try container.decodeIfPresent(Bool.self, forKey: .coverAlone) ?? true
        shiftPairs = try container.decodeIfPresent(Bool.self, forKey: .shiftPairs) ?? false
        enhance = try container.decodeIfPresent(Bool.self, forKey: .enhance) ?? false
    }
}

/// Где помнятся настройки комикса: у книги, у её серии (следующий выпуск манхвы сразу
/// откроется лентой) и общие по умолчанию — для обрезки, разворотов и улучшения, которые
/// включают один раз для всего. Лента и сдвиг пар — свойство книги и серии, не общее.
/// Хранилище — `UserDefaults` (настройки просмотра, не данные книги: не синхронизируются).
public struct ComicSettingsStore: @unchecked Sendable {
    private let defaults: UserDefaults
    static let prefix = "comic.settings."

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// Ключ серии: без регистра и лишних пробелов.
    static func seriesKey(_ series: String?) -> String? {
        guard let series else { return nil }
        let cleaned = series.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return cleaned.isEmpty ? nil : "series:" + cleaned
    }

    private func load(_ key: String) -> ComicViewSettings? {
        defaults.data(forKey: Self.prefix + key).flatMap { try? JSONDecoder().decode(ComicViewSettings.self, from: $0) }
    }

    private func store(_ settings: ComicViewSettings, _ key: String) {
        if let data = try? JSONEncoder().encode(settings) { defaults.set(data, forKey: Self.prefix + key) }
    }

    /// Настройки книги; не открывали — как у серии, иначе общие (без выбора ленты).
    public func settings(book: String, series: String?) -> ComicViewSettings {
        if let own = load("book:" + book) { return own }
        if let key = Self.seriesKey(series), let shared = load(key) { return shared }
        var general = load("default") ?? ComicViewSettings()
        general.strip = nil
        general.shiftPairs = false
        return general
    }

    public func save(_ settings: ComicViewSettings, book: String, series: String?) {
        store(settings, "book:" + book)
        if let key = Self.seriesKey(series) { store(settings, key) }
        var general = settings
        general.strip = nil
        general.shiftPairs = false
        store(general, "default")
    }
}
