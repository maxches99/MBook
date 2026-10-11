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

}

/// Раскладка ленты: где по высоте лежит каждая страница при ширине ленты, место по
/// верхнему краю экрана и обратно. Координаты — ленты без приближения: приближение
/// умножает их все, а место от него не зависит (ADR-076).
public struct StripLayout: Equatable, Sendable {
    public let width: CGFloat
    /// Верх каждой страницы; последний элемент — высота всей ленты.
    public private(set) var tops: [CGFloat]

    public init(sizes: [CGSize?], width: CGFloat) {
        self.width = width
        var tops: [CGFloat] = [0]
        tops.reserveCapacity(sizes.count + 1)
        for size in sizes { tops.append(tops[tops.count - 1] + ComicStrip.height(of: size, width: width)) }
        self.tops = tops
    }

    public var count: Int { tops.count - 1 }
    public var height: CGFloat { tops[tops.count - 1] }

    public func frame(of page: Int) -> CGRect {
        CGRect(x: 0, y: tops[page], width: width, height: tops[page + 1] - tops[page])
    }

    /// Страница, которая пересекает высоту `y`, и доля её высоты над ней.
    public func location(top y: CGFloat) -> StripLocation {
        guard count > 0 else { return StripLocation(page: 0) }
        let page = self.page(at: y)
        let frame = frame(of: page)
        guard frame.height > 0 else { return StripLocation(page: page) }
        return StripLocation(page: page, fraction: Double((y - frame.minY) / frame.height))
    }

    /// Высота в ленте, которая должна встать к верхнему краю экрана.
    public func top(of location: StripLocation) -> CGFloat {
        guard count > 0 else { return 0 }
        let frame = frame(of: min(max(location.page, 0), count - 1))
        return frame.minY + CGFloat(location.fraction) * frame.height
    }

    /// Номер страницы на высоте `y` (двоичный поиск; за краями — крайние).
    public func page(at y: CGFloat) -> Int {
        var low = 0, high = count - 1
        while low < high {
            let middle = (low + high + 1) / 2
            if tops[middle] <= y + 0.5 { low = middle } else { high = middle - 1 }
        }
        return max(low, 0)
    }

    /// Страницы, которые пересекают полосу высот `range`.
    public func pages(in range: ClosedRange<CGFloat>) -> ClosedRange<Int>? {
        guard count > 0, range.upperBound > 0, range.lowerBound < height else { return nil }
        let first = page(at: range.lowerBound)
        var last = page(at: range.upperBound)
        // Страница, которая начинается ровно на нижней границе, ещё не видна.
        if last > first, tops[last] >= range.upperBound { last -= 1 }
        return first...last
    }

    /// Высота страницы стала известна (у комикса из каталога — после загрузки).
    public mutating func setSize(_ size: CGSize, of page: Int) {
        guard (0..<count).contains(page) else { return }
        let delta = ComicStrip.height(of: size, width: width) - (tops[page + 1] - tops[page])
        guard abs(delta) > 0.01 else { return }
        for index in (page + 1)...count { tops[index] += delta }
    }
}

/// Приближение ленты щипком (ADR-076): вся лента от 1× до 4×, двойной тап — 1× ↔ 2×.
/// Здесь — геометрия без UIKit и AppKit: что видно после приближения, где место, какого
/// размера раскодировать страницу.
public enum StripZoom {
    public static let maxZoom: CGFloat = 4
    public static let doubleTapZoom: CGFloat = 2
    /// Шаг ⌘+ и ⌘− (как у +/− в листании комиксов из каталога).
    public static let step: CGFloat = 1.5
    /// Приближение меньше этого — уже «как было».
    public static let epsilon: CGFloat = 0.01

    public static func isZoomed(_ zoom: CGFloat) -> Bool { zoom > 1 + epsilon }

    public static func clamp(_ zoom: CGFloat) -> CGFloat { min(max(zoom, 1), maxZoom) }

    /// Следующее приближение для ⌘+ / ⌘−; почти 1 — ровно 1.
    public static func stepped(_ zoom: CGFloat, in zoomIn: Bool) -> CGFloat {
        let next = clamp(zoomIn ? zoom * step : zoom / step)
        return isZoomed(next) ? next : 1
    }

    /// Двойной тап: приближено — обратно к 1×, нет — к 2×.
    public static func toggled(_ zoom: CGFloat) -> CGFloat { isZoomed(zoom) ? 1 : doubleTapZoom }

    /// Что окажется на экране (в координатах ленты без приближения) при приближении
    /// `zoom`, если точка ленты `point` должна остаться под точкой экрана `anchor`
    /// (пальцы, курсор, тап). Края ленты не отходят от краёв экрана.
    public static func visibleRect(keeping point: CGPoint, at anchor: CGPoint, zoom: CGFloat, viewport: CGSize,
                                   content: CGSize) -> CGRect {
        let zoom = max(zoom, 0.01)
        let size = CGSize(width: viewport.width / zoom, height: viewport.height / zoom)
        var origin = CGPoint(x: point.x - anchor.x / zoom, y: point.y - anchor.y / zoom)
        origin.x = min(max(origin.x, 0), max(content.width - size.width, 0))
        origin.y = min(max(origin.y, 0), max(content.height - size.height, 0))
        return CGRect(origin: origin, size: size)
    }

    /// Сдвиг прокрутки (в точках экрана, с приближением), при котором видно `rect`.
    public static func contentOffset(showing rect: CGRect, zoom: CGFloat) -> CGPoint {
        CGPoint(x: rect.minX * zoom, y: rect.minY * zoom)
    }

    /// Место по сдвигу прокрутки при приближении `zoom`: верх экрана — `offsetY / zoom`
    /// в координатах ленты. Приближение места не меняет.
    public static func location(offsetY: CGFloat, zoom: CGFloat, layout: StripLayout) -> StripLocation {
        layout.location(top: offsetY / max(zoom, 0.01))
    }

    /// Ступень подробности раскодирования: 1 — под ширину ленты, дальше целые 2, 3, 4.
    /// Ступени, а не точное приближение: иначе каждый щипок раскодировал бы страницу заново.
    public static func detail(for zoom: CGFloat) -> CGFloat {
        guard isZoomed(zoom) else { return 1 }
        return min((zoom - epsilon).rounded(.up), maxZoom.rounded(.up))
    }

    /// Предел одной раскодированной страницы при приближении: 48 МБ — в кэше
    /// раскодированных страниц (160 МБ, ADR-076) их помещается три с запасом на соседние
    /// под ширину ленты.
    public static let maxDetailBytes: CGFloat = 48 * 1024 * 1024
    /// Длинная сторона раскодированной страницы — не больше (как и без приближения).
    public static let maxSide: CGFloat = 16384

    /// Ширина картинки страницы в пикселях для ступени `detail`: под ширину ленты
    /// `stripWidth` (пиксели) × ступень, но не больше самой страницы (раскодирование не
    /// увеличивает — увеличивает улучшение), не длиннее `maxSide` и не тяжелее
    /// `maxBytes`. Хуже, чем без приближения, не бывает: предел по памяти касается только
    /// добавки от приближения.
    public static func decodeWidth(pixelSize: CGSize, stripWidth: CGFloat, detail: CGFloat,
                                   maxSide: CGFloat = maxSide, maxBytes: CGFloat = maxDetailBytes) -> CGFloat {
        guard pixelSize.width > 0, pixelSize.height > 0, stripWidth > 0 else { return stripWidth }
        let aspect = pixelSize.height / pixelSize.width
        let sideLimit = maxSide / max(aspect, 1)
        let base = min(stripWidth, pixelSize.width, sideLimit)
        guard detail > 1 else { return base.rounded() }
        let budget = (maxBytes / 4 / aspect).squareRoot()
        let wanted = min(stripWidth * detail, pixelSize.width, sideLimit, budget)
        return max(base, wanted).rounded()
    }

    /// Длинная сторона для `ComicImageIO.decode` при ширине `width`.
    public static func decodeSide(pixelSize: CGSize, width: CGFloat) -> CGFloat {
        ComicImageIO.maxSide(for: pixelSize, width: width)
    }

    /// Область показа для улучшения слабого скана при ступени `detail`: ширина ленты ×
    /// ступень, но такая, чтобы улучшенная страница не вышла за `maxBytes` (у улучшения свой
    /// предел — втрое и 8192 точки, `ScanEnhancer.target`). Высота не ограничена.
    public static func enhanceViewport(pixelSize: CGSize, stripWidth: CGFloat, detail: CGFloat,
                                       maxBytes: CGFloat = maxDetailBytes) -> CGSize {
        let wanted = stripWidth * max(detail, 1)
        guard pixelSize.width > 0, pixelSize.height > 0, detail > 1 else {
            return CGSize(width: wanted, height: .infinity)
        }
        let budget = (maxBytes / 4 / (pixelSize.height / pixelSize.width)).squareRoot()
        return CGSize(width: max(stripWidth, min(wanted, budget)).rounded(), height: .infinity)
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
