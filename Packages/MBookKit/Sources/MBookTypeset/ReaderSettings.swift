import CoreGraphics
import Foundation
import MBookDomain

public enum ReaderTheme: String, Sendable, Codable, CaseIterable {
    case light, sepia, dark, black

    public var background: CGColor {
        switch self {
        case .light: CGColor(red: 1, green: 1, blue: 1, alpha: 1)
        case .sepia: CGColor(red: 0.98, green: 0.94, blue: 0.86, alpha: 1)
        case .dark: CGColor(red: 0.13, green: 0.13, blue: 0.14, alpha: 1)
        case .black: CGColor(red: 0, green: 0, blue: 0, alpha: 1)
        }
    }

    /// Контраст основного текста к фону держим не ниже 4.5:1 (ARCHITECTURE §10).
    public var foreground: CGColor {
        switch self {
        case .light: CGColor(red: 0.11, green: 0.11, blue: 0.12, alpha: 1)
        case .sepia: CGColor(red: 0.24, green: 0.18, blue: 0.11, alpha: 1)
        case .dark: CGColor(red: 0.85, green: 0.85, blue: 0.86, alpha: 1)
        case .black: CGColor(red: 0.78, green: 0.78, blue: 0.80, alpha: 1)
        }
    }

    /// Ссылки и сноски: отличимы от текста, но не кричат.
    public var link: CGColor {
        switch self {
        case .light: CGColor(red: 0.10, green: 0.38, blue: 0.80, alpha: 1)
        case .sepia: CGColor(red: 0.55, green: 0.30, blue: 0.10, alpha: 1)
        case .dark, .black: CGColor(red: 0.45, green: 0.65, blue: 1.0, alpha: 1)
        }
    }

    /// Подсветка найденного: заметная, но не перекрывающая буквы.
    public var searchHighlight: CGColor {
        switch self {
        case .light, .sepia: CGColor(red: 1.0, green: 0.85, blue: 0.3, alpha: 0.55)
        case .dark, .black: CGColor(red: 0.35, green: 0.55, blue: 1.0, alpha: 0.45)
        }
    }

    public var isDarkContent: Bool { self == .dark || self == .black }

    public var title: String {
        switch self {
        case .light: "Светлая"
        case .sepia: "Сепия"
        case .dark: "Тёмная"
        case .black: "Чёрная"
        }
    }
}

public enum PageTransition: String, Sendable, Codable, CaseIterable {
    case slide, none

    public var title: String {
        switch self {
        case .slide: "Сдвиг"
        case .none: "Без анимации"
        }
    }
}

/// Настройки читалки. Перекрывают книжные стили: книга задаёт относительные величины,
/// читалка — абсолютные (ARCHITECTURE §2).
public struct ReaderSettings: Sendable, Codable, Hashable {
    public var fontFamily: String
    public var fontSize: Double
    public var lineHeightMultiple: Double
    public var horizontalMargin: Double
    public var verticalMargin: Double
    public var justified: Bool
    public var hyphenation: Bool
    public var respectBookStyles: Bool
    public var theme: ReaderTheme
    public var transition: PageTransition

    public init(
        fontFamily: String = "Georgia",
        fontSize: Double = 19,
        lineHeightMultiple: Double = 1.4,
        horizontalMargin: Double = 22,
        verticalMargin: Double = 20,
        justified: Bool = true,
        hyphenation: Bool = true,
        respectBookStyles: Bool = true,
        theme: ReaderTheme = .light,
        transition: PageTransition = .slide
    ) {
        self.fontFamily = fontFamily
        self.fontSize = fontSize
        self.lineHeightMultiple = lineHeightMultiple
        self.horizontalMargin = horizontalMargin
        self.verticalMargin = verticalMargin
        self.justified = justified
        self.hyphenation = hyphenation
        self.respectBookStyles = respectBookStyles
        self.theme = theme
        self.transition = transition
    }

    public static let availableFonts = ["Georgia", "Palatino", "Charter", "Times New Roman", "Helvetica Neue", "Menlo"]

    /// Ключ кэша пагинации: любое изменение здесь делает старые страницы невалидными.
    public func layoutSignature(columnSize: CGSize) -> String {
        let parts: [String] = [
            fontFamily, String(format: "%.1f", fontSize), String(format: "%.2f", lineHeightMultiple),
            String(format: "%.0f", columnSize.width), String(format: "%.0f", columnSize.height),
            justified ? "j" : "l", hyphenation ? "h" : "-", respectBookStyles ? "s" : "-",
            "engine1",
        ]
        return parts.joined(separator: "|")
    }
}
