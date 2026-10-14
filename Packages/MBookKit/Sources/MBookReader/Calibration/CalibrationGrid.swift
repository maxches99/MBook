import Foundation
import MBookTypeset

/// Для чего подбирается набор (ADR-106): устройства читаются по-разному — у iPhone
/// узкая колонка и рука на расстоянии локтя, у Mac — стол и широкое окно, — а ночью
/// тёмная страница и усталые глаза.
public enum TypographyContext: String, Codable, CaseIterable, Sendable, Identifiable {
    case phone, pad, mac, night

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .phone: String(localized: "iPhone")
        case .pad: String(localized: "iPad")
        case .mac: String(localized: "Mac")
        case .night: String(localized: "Ночь")
        }
    }

    public var symbol: String {
        switch self {
        case .phone: "iphone"
        case .pad: "ipad"
        case .mac: "laptopcomputer"
        case .night: "moon.stars"
        }
    }
}

/// Что подбирается. Порядок — порядок подбора: от того, что меняет чтение сильнее
/// всего (кегль), к тому, что меняет его тоньше (гарнитура).
public enum CalibrationAxis: String, Codable, CaseIterable, Sendable {
    case fontSize, lineHeight, margin, font

    /// Уровни упорядочены: соседний уровень — шаг в одну сторону. Гарнитуры — нет.
    public var isOrdinal: Bool { self != .font }
}

/// Вариант вёрстки: номера уровней по каждой оси в `CalibrationGrid`.
public struct CalibrationVariant: Codable, Hashable, Sendable {
    public var fontSize: Int
    public var lineHeight: Int
    public var margin: Int
    public var font: Int

    public init(fontSize: Int, lineHeight: Int, margin: Int, font: Int) {
        self.fontSize = fontSize
        self.lineHeight = lineHeight
        self.margin = margin
        self.font = font
    }

    public subscript(axis: CalibrationAxis) -> Int {
        get {
            switch axis {
            case .fontSize: fontSize
            case .lineHeight: lineHeight
            case .margin: margin
            case .font: font
            }
        }
        set {
            switch axis {
            case .fontSize: fontSize = newValue
            case .lineHeight: lineHeight = newValue
            case .margin: margin = newValue
            case .font: font = newValue
            }
        }
    }

    public func with(_ axis: CalibrationAxis, _ level: Int) -> CalibrationVariant {
        var copy = self
        copy[axis] = level
        return copy
    }
}

/// Маленькая сетка вокруг нынешних настроек: перебирать её целиком не нужно (это
/// сотни вариантов), подбор идёт по ней шагами (`CalibrationPlanner`).
public struct CalibrationGrid: Codable, Hashable, Sendable {
    public var fontSizes: [Double]
    public var lineHeights: [Double]
    /// Поля по бокам, пункты: от них длина строки.
    public var margins: [Double]
    /// Гарнитуры; первая — нынешняя.
    public var fonts: [String]

    public init(fontSizes: [Double], lineHeights: [Double], margins: [Double], fonts: [String]) {
        self.fontSizes = fontSizes
        self.lineHeights = lineHeights
        self.margins = margins
        self.fonts = fonts
    }

    public func count(_ axis: CalibrationAxis) -> Int {
        switch axis {
        case .fontSize: fontSizes.count
        case .lineHeight: lineHeights.count
        case .margin: margins.count
        case .font: fonts.count
        }
    }

    /// Сколько гарнитур, кроме нынешней, проверяет калибровка: каждая — отрывок, а
    /// сессия должна укладываться в 5–8 минут.
    public static let maxAlternativeFonts = 2

    /// Сетка под устройство вокруг нынешних настроек. Кегль — шагами по 2 пункта на
    /// три шага в каждую сторону, интерлиньяж — по 0,15, поля — уровни устройства
    /// и нынешние. `fonts` — гарнитуры-кандидаты по порядку предпочтения, которые есть
    /// на устройстве и знают буквы текста; нынешняя ставится первой.
    public static func around(_ settings: ReaderSettings, device: TypographyContext, fonts: [String]) -> CalibrationGrid {
        let maxSize: Double = device == .mac ? 40 : 34
        let size: Double = min(max(settings.fontSize.rounded(), 12), maxSize)
        var sizes: [Double] = []
        for step in -3...3 {
            let value = size + Double(step) * 2
            if value >= 12, value <= maxSize { sizes.append(value) }
        }

        let height: Double = min(max((settings.lineHeightMultiple * 20).rounded() / 20, 1.0), 2.2)
        var heights: [Double] = []
        for step in -2...3 {
            let raw: Double = height + Double(step) * 0.15
            let value: Double = (raw * 100).rounded() / 100
            if value >= 1.0, value <= 2.2 { heights.append(value) }
        }

        let deviceMargins: [Double] = switch device {
        case .phone: [12, 20, 28, 40]
        case .pad: [24, 40, 56, 64]
        case .mac, .night: [20, 40, 60, 80]
        }
        let margin = min(max(settings.horizontalMargin.rounded(), 8), device == .mac ? 80 : 64)
        let margins = Array(Set(deviceMargins + [margin])).sorted()

        var families = [settings.fontFamily]
        for family in fonts where !families.contains(family) && families.count <= maxAlternativeFonts {
            families.append(family)
        }
        return CalibrationGrid(fontSizes: sizes, lineHeights: heights, margins: margins, fonts: families)
    }

    /// Ближайший к настройкам вариант сетки.
    public func variant(nearest set: TypographySet) -> CalibrationVariant {
        func nearest(_ levels: [Double], _ value: Double) -> Int {
            levels.indices.min { abs(levels[$0] - value) < abs(levels[$1] - value) } ?? 0
        }
        return CalibrationVariant(
            fontSize: nearest(fontSizes, set.fontSize),
            lineHeight: nearest(lineHeights, set.lineHeightMultiple),
            margin: nearest(margins, set.horizontalMargin),
            font: fonts.firstIndex(of: set.fontFamily) ?? 0
        )
    }

    /// Набор варианта.
    public func set(for variant: CalibrationVariant) -> TypographySet {
        TypographySet(
            fontFamily: fonts[clamped(variant.font, .font)],
            fontSize: fontSizes[clamped(variant.fontSize, .fontSize)],
            lineHeightMultiple: lineHeights[clamped(variant.lineHeight, .lineHeight)],
            horizontalMargin: margins[clamped(variant.margin, .margin)]
        )
    }

    private func clamped(_ level: Int, _ axis: CalibrationAxis) -> Int {
        min(max(level, 0), max(count(axis) - 1, 0))
    }

    /// Подпись уровня — для объяснений: «21», «1,5», «28», «Charter».
    public func label(_ axis: CalibrationAxis, _ level: Int) -> String {
        let index = clamped(level, axis)
        switch axis {
        case .fontSize: return TypographySet.number(fontSizes[index])
        case .lineHeight: return TypographySet.number(lineHeights[index])
        case .margin: return TypographySet.number(margins[index])
        case .font: return fonts[index]
        }
    }
}

/// То, что подбирается: гарнитура, кегль, интерлиньяж, поля. Остальное оформление
/// (выключка, переносы, абзацы, тема) калибровка не трогает.
public struct TypographySet: Codable, Hashable, Sendable {
    public var fontFamily: String
    public var fontSize: Double
    public var lineHeightMultiple: Double
    public var horizontalMargin: Double

    public init(fontFamily: String, fontSize: Double, lineHeightMultiple: Double, horizontalMargin: Double) {
        self.fontFamily = fontFamily
        self.fontSize = fontSize
        self.lineHeightMultiple = lineHeightMultiple
        self.horizontalMargin = horizontalMargin
    }

    public init(_ settings: ReaderSettings) {
        self.init(fontFamily: settings.fontFamily, fontSize: settings.fontSize,
                  lineHeightMultiple: settings.lineHeightMultiple, horizontalMargin: settings.horizontalMargin)
    }

    /// «19», «1,35» — без лишних нулей, с десятичной запятой по языку интерфейса.
    public static func number(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(0...2)))
    }

    /// «Charter, 21 пт, интерлиньяж 1,5, поля 28».
    public var summary: String {
        String(localized: "\(fontFamily), \(Self.number(fontSize)) пт, интерлиньяж \(Self.number(lineHeightMultiple)), поля \(Self.number(horizontalMargin))")
    }
}

extension ReaderSettings {
    /// Набор поверх настроек. Гарнитура набора — выбор читателя: шрифты книги её больше
    /// не перебивают, если она сменилась.
    public func applying(_ set: TypographySet) -> ReaderSettings {
        var copy = self
        if copy.fontFamily != set.fontFamily { copy.bookFonts = false }
        copy.fontFamily = set.fontFamily
        copy.fontSize = set.fontSize
        copy.lineHeightMultiple = set.lineHeightMultiple
        copy.horizontalMargin = set.horizontalMargin
        return copy
    }
}
