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

    /// Вставленный перевод (ADR-050): тише основного текста, но читается — контраст
    /// к фону не ниже 4.5:1.
    public var translation: CGColor {
        switch self {
        case .light: CGColor(red: 0.36, green: 0.37, blue: 0.40, alpha: 1)
        case .sepia: CGColor(red: 0.42, green: 0.35, blue: 0.26, alpha: 1)
        case .dark: CGColor(red: 0.62, green: 0.63, blue: 0.66, alpha: 1)
        case .black: CGColor(red: 0.56, green: 0.57, blue: 0.60, alpha: 1)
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
        case .light: String(localized: "Светлая")
        case .sepia: String(localized: "Сепия")
        case .dark: String(localized: "Тёмная")
        case .black: String(localized: "Чёрная")
        }
    }
}

public enum PageTransition: String, Sendable, Codable, CaseIterable {
    case slide, cover, curl, fade, none

    public var title: String {
        switch self {
        case .slide: String(localized: "Сдвиг")
        case .cover: String(localized: "Наложение")
        case .curl: String(localized: "Загиб")
        case .fade: String(localized: "Растворение")
        case .none: String(localized: "Без анимации")
        }
    }

    public var symbol: String {
        switch self {
        case .slide: "arrow.left.and.right"
        case .cover: "square.stack"
        case .curl: "book.pages"
        case .fade: "circle.lefthalf.filled"
        case .none: "bolt"
        }
    }
}

/// Когда включать ночную тему.
public enum AutoTheme: String, Sendable, Codable, CaseIterable {
    case off
    /// Вместе с тёмным оформлением системы — а его система умеет включать по закату.
    case system
    /// По своему расписанию: с вечера до утра.
    case schedule

    public var title: String {
        switch self {
        case .off: String(localized: "Выключена")
        case .system: String(localized: "Как в системе")
        case .schedule: String(localized: "По расписанию")
        }
    }
}

/// Что делают тапы по краям страницы.
public enum TapZones: String, Sendable, Codable, CaseIterable {
    /// Слева — назад, справа — вперёд. Как в бумажной книге.
    case leftBackRightForward
    /// Оба края — вперёд: для чтения одной рукой; назад — свайпом.
    case bothForward
    /// Тапы не листают, только свайпы.
    case off

    public var title: String {
        switch self {
        case .leftBackRightForward: String(localized: "Слева назад, справа вперёд")
        case .bothForward: String(localized: "Оба края — вперёд")
        case .off: String(localized: "Только свайпы")
        }
    }
}

/// Буквица в начале главы (ADR-090).
public enum InitialLetterStyle: String, Sendable, Codable, CaseIterable {
    case off
    /// Опущенная: на несколько строк, текст обтекает её справа.
    case dropped
    /// Приподнятая: стоит на первой строке и поднимается над ней.
    case raised

    public var title: String {
        switch self {
        case .off: String(localized: "Нет")
        case .dropped: String(localized: "Опущенная")
        case .raised: String(localized: "Приподнятая")
        }
    }
}

/// Капитель в начале первого абзаца главы (ADR-090).
public enum OpeningSmallCaps: String, Sendable, Codable, CaseIterable {
    case off
    /// Первые слова — до первого знака препинания, не больше трёх.
    case words
    /// Вся первая строка.
    case line

    public var title: String {
        switch self {
        case .off: String(localized: "Нет")
        case .words: String(localized: "Первые слова")
        case .line: String(localized: "Первая строка")
        }
    }
}

/// Украшение под заголовком главы (ADR-090). Рисуется, в текст не входит.
public enum ChapterOrnament: String, Sendable, Codable, CaseIterable {
    case none, rule, asterism, fleuron

    public var title: String {
        switch self {
        case .none: String(localized: "Без украшения")
        case .rule: String(localized: "Черта")
        case .asterism: "⁂"
        case .fleuron: "❦"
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
    public var tapZones: TapZones
    public var swipeToTurn: Bool
    /// Длительность анимации листания, секунды.
    public var transitionDuration: Double
    /// Приглушение страницы поверх системной яркости: ночью минимума экрана
    /// бывает мало. 0 — выключено, 0,7 — самое тёмное.
    public var dimming: Double
    /// Отступ первой строки абзаца, в кеглях; nil — как задумано в книге.
    public var paragraphIndent: Double?
    /// Добавочный интервал после абзаца, в кеглях: 0 — как в книге.
    public var paragraphSpacing: Double
    /// Висячая пунктуация: кавычки в начале строки и точки, запятые, дефисы в конце
    /// выносятся за край колонки — край текста выглядит ровным, как в хорошем наборе.
    public var hangingPunctuation: Bool
    /// Автосмена темы: днём — `theme`, ночью — `nightTheme`.
    public var autoTheme: AutoTheme
    public var nightTheme: ReaderTheme
    /// Ночь по расписанию: минуты от полуночи, начало и конец.
    public var nightStart: Int
    public var nightEnd: Int
    /// Тёплый оттенок страницы ночью (0 — нет, 1 — самый тёплый), как Night Shift,
    /// но только для книги. При выключенной автосмене — всегда.
    public var warmth: Double
    /// «Опорные буквы»: начало каждого слова полужирным — глаз цепляется за него
    /// и скользит по строке быстрее. Меняет ширину слов, поэтому — часть вёрстки.
    public var bionic: Bool
    /// Линейка: приглушить всё, кроме одной строки, и вести её по странице.
    public var readingRuler: Bool
    /// Гарнитура «как в книге»: там, где книга назвала свой шрифт (встроенный или
    /// родовой), набирать им; остальное — `fontFamily`. Действует только вместе с
    /// «уважать оформление книги». Выбор своей гарнитуры в списке это выключает.
    public var bookFonts: Bool
    /// Начало главы (ADR-090): буквица первого абзаца и её высота в строках (2–3).
    public var initialLetter: InitialLetterStyle
    public var initialLines: Int
    /// Капитель в начале первого абзаца главы.
    public var openingSmallCaps: OpeningSmallCaps
    /// Оформить начало главы: спуск на треть страницы, заголовок по центру,
    /// первый абзац без отступа.
    public var chapterOpening: Bool
    /// Украшение под заголовком — вместе с `chapterOpening`.
    public var chapterOrnament: ChapterOrnament
    /// Буквицы, которые размечены в самой книге (`span.dropcap`, `::first-letter`):
    /// показывать их, а не свою. Действует вместе с «уважать оформление книги».
    public var bookInitials: Bool
    /// Сноски: поповером по тапу или внизу страницы, как в бумажной книге (ADR-084).
    /// Внизу — часть вёрстки: место под сноски меняет разбивку на страницы.
    public var footnotePlacement: FootnotePlacement
    /// Вёрстка строк (ADR-105): жадная CoreText или типографская — Кнут — Пласс,
    /// микротипографика, переносы по словарям Ляна, стихи и капитель как в наборе.
    public var typesetting: Typesetting
    /// OpenType-фичи шрифта (ADR-105): старостильные цифры и лигатуры.
    public var oldstyleFigures: Bool
    public var ligatures: LigatureStyle
    /// Межбуквенный интервал (ADR-112), в долях кегля: 0 — как задумал шрифт.
    /// Часть вёрстки: меняет ширину слов, а с ней разбивку и переносы.
    public var letterSpacing: Double
    /// Добавка к пробелу между словами (ADR-112), в долях кегля: 0 — как в шрифте.
    /// При выключке по формату пробелы тянутся от этой, уже увеличенной ширины.
    public var wordSpacing: Double
    /// Цветные строки (ADR-112): строка переливается от одного оттенка к другому,
    /// и следующая начинается тем, которым кончилась предыдущая, — глаз не теряет
    /// строку при переходе. Красится при отрисовке, разбивку не меняет.
    public var lineGradient: Bool
    /// «Лёгкое чтение» (ADR-112): что было до включения и что поставил пресет —
    /// для возврата. nil — режим выключен.
    public var easyReading: EasyReading.Backup?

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
        transition: PageTransition = .slide,
        tapZones: TapZones = .leftBackRightForward,
        swipeToTurn: Bool = true,
        transitionDuration: Double = 0.25,
        dimming: Double = 0,
        paragraphIndent: Double? = nil,
        paragraphSpacing: Double = 0,
        hangingPunctuation: Bool = true,
        autoTheme: AutoTheme = .off,
        nightTheme: ReaderTheme = .black,
        nightStart: Int = 22 * 60,
        nightEnd: Int = 7 * 60,
        warmth: Double = 0,
        bionic: Bool = false,
        readingRuler: Bool = false,
        bookFonts: Bool = true,
        initialLetter: InitialLetterStyle = .off,
        initialLines: Int = 3,
        openingSmallCaps: OpeningSmallCaps = .off,
        chapterOpening: Bool = false,
        chapterOrnament: ChapterOrnament = .none,
        bookInitials: Bool = true,
        footnotePlacement: FootnotePlacement = .popover,
        typesetting: Typesetting = .typographic,
        oldstyleFigures: Bool = false,
        ligatures: LigatureStyle = .standard,
        letterSpacing: Double = 0,
        wordSpacing: Double = 0,
        lineGradient: Bool = false,
        easyReading: EasyReading.Backup? = nil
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
        self.tapZones = tapZones
        self.swipeToTurn = swipeToTurn
        self.transitionDuration = transitionDuration
        self.dimming = dimming
        self.paragraphIndent = paragraphIndent
        self.paragraphSpacing = paragraphSpacing
        self.hangingPunctuation = hangingPunctuation
        self.autoTheme = autoTheme
        self.nightTheme = nightTheme
        self.nightStart = nightStart
        self.nightEnd = nightEnd
        self.warmth = warmth
        self.bionic = bionic
        self.readingRuler = readingRuler
        self.bookFonts = bookFonts
        self.initialLetter = initialLetter
        self.initialLines = min(max(initialLines, 2), 3)
        self.openingSmallCaps = openingSmallCaps
        self.chapterOpening = chapterOpening
        self.chapterOrnament = chapterOrnament
        self.bookInitials = bookInitials
        self.footnotePlacement = footnotePlacement
        self.typesetting = typesetting
        self.oldstyleFigures = oldstyleFigures
        self.ligatures = ligatures
        self.letterSpacing = TextSpacing.clampLetter(letterSpacing)
        self.wordSpacing = TextSpacing.clampWord(wordSpacing)
        self.lineGradient = lineGradient
        self.easyReading = easyReading
    }

    /// Ночь ли сейчас — по выбранному способу автосмены.
    public func isNight(systemIsDark: Bool, now: Date, calendar: Calendar = .current) -> Bool {
        switch autoTheme {
        case .off: return false
        case .system: return systemIsDark
        case .schedule:
            let parts = calendar.dateComponents([.hour, .minute], from: now)
            let minute = (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
            // Ночь через полночь (22:00–7:00) и в пределах суток (1:00–5:00).
            return nightStart > nightEnd
                ? (minute >= nightStart || minute < nightEnd)
                : (minute >= nightStart && minute < nightEnd)
        }
    }

    /// Настройки, какими их видит страница сейчас: тема по времени суток и
    /// тёплый оттенок только ночью. Разбивку на страницы это не меняет.
    public func resolved(systemIsDark: Bool, now: Date = Date(), calendar: Calendar = .current) -> ReaderSettings {
        guard autoTheme != .off else { return self }
        var copy = self
        let night = isNight(systemIsDark: systemIsDark, now: now, calendar: calendar)
        if night { copy.theme = nightTheme }
        if !night { copy.warmth = 0 }
        return copy
    }

    /// Поля, которые решают, как текст ляжет на страницы. Тема, листание и зоны
    /// тапов сюда не входят: их смена не должна пересобирать главу.
    public struct Layout: Hashable, Sendable {
        let fontFamily: String
        let fontSize: Double
        let lineHeightMultiple: Double
        let horizontalMargin: Double
        let verticalMargin: Double
        let justified: Bool
        let hyphenation: Bool
        let respectBookStyles: Bool
        let paragraphIndent: Double?
        let paragraphSpacing: Double
        let hangingPunctuation: Bool
        let bionic: Bool
        let bookFonts: Bool
        let initialLetter: InitialLetterStyle
        let initialLines: Int
        let openingSmallCaps: OpeningSmallCaps
        let chapterOpening: Bool
        let chapterOrnament: ChapterOrnament
        let bookInitials: Bool
        let footnotePlacement: FootnotePlacement
        let typesetting: Typesetting
        let oldstyleFigures: Bool
        let ligatures: LigatureStyle
        let letterSpacing: Double
        let wordSpacing: Double
    }

    public var layout: Layout {
        Layout(
            fontFamily: fontFamily, fontSize: fontSize, lineHeightMultiple: lineHeightMultiple,
            horizontalMargin: horizontalMargin, verticalMargin: verticalMargin,
            justified: justified, hyphenation: hyphenation, respectBookStyles: respectBookStyles,
            paragraphIndent: paragraphIndent, paragraphSpacing: paragraphSpacing,
            hangingPunctuation: hangingPunctuation, bionic: bionic, bookFonts: bookFonts,
            initialLetter: initialLetter, initialLines: initialLines, openingSmallCaps: openingSmallCaps,
            chapterOpening: chapterOpening, chapterOrnament: chapterOrnament, bookInitials: bookInitials,
            footnotePlacement: footnotePlacement,
            typesetting: typesetting, oldstyleFigures: oldstyleFigures, ligatures: ligatures,
            letterSpacing: letterSpacing, wordSpacing: wordSpacing
        )
    }

    // Новые поля добавляются в сохранённые настройки без потерь: отсутствующий
    // ключ — значение по умолчанию, а не сброс всех настроек пользователя.
    private enum CodingKeys: String, CodingKey {
        case fontFamily, fontSize, lineHeightMultiple, horizontalMargin, verticalMargin
        case justified, hyphenation, respectBookStyles, theme, transition
        case tapZones, swipeToTurn, transitionDuration, dimming
        case paragraphIndent, paragraphSpacing, hangingPunctuation
        case autoTheme, nightTheme, nightStart, nightEnd, warmth
        case bionic, readingRuler
        case bookFonts
        case initialLetter, initialLines, openingSmallCaps, chapterOpening, chapterOrnament, bookInitials
        case footnotePlacement
        case typesetting, oldstyleFigures, ligatures
        case letterSpacing, wordSpacing, lineGradient, easyReading
    }

    public init(from decoder: Decoder) throws {
        let defaults = ReaderSettings()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        fontFamily = try c.decodeIfPresent(String.self, forKey: .fontFamily) ?? defaults.fontFamily
        fontSize = try c.decodeIfPresent(Double.self, forKey: .fontSize) ?? defaults.fontSize
        lineHeightMultiple = try c.decodeIfPresent(Double.self, forKey: .lineHeightMultiple) ?? defaults.lineHeightMultiple
        horizontalMargin = try c.decodeIfPresent(Double.self, forKey: .horizontalMargin) ?? defaults.horizontalMargin
        verticalMargin = try c.decodeIfPresent(Double.self, forKey: .verticalMargin) ?? defaults.verticalMargin
        justified = try c.decodeIfPresent(Bool.self, forKey: .justified) ?? defaults.justified
        hyphenation = try c.decodeIfPresent(Bool.self, forKey: .hyphenation) ?? defaults.hyphenation
        respectBookStyles = try c.decodeIfPresent(Bool.self, forKey: .respectBookStyles) ?? defaults.respectBookStyles
        theme = (try? c.decodeIfPresent(ReaderTheme.self, forKey: .theme)) ?? defaults.theme
        transition = (try? c.decodeIfPresent(PageTransition.self, forKey: .transition)) ?? defaults.transition
        tapZones = (try? c.decodeIfPresent(TapZones.self, forKey: .tapZones)) ?? defaults.tapZones
        swipeToTurn = try c.decodeIfPresent(Bool.self, forKey: .swipeToTurn) ?? defaults.swipeToTurn
        transitionDuration = try c.decodeIfPresent(Double.self, forKey: .transitionDuration) ?? defaults.transitionDuration
        dimming = min(max(try c.decodeIfPresent(Double.self, forKey: .dimming) ?? defaults.dimming, 0), 0.7)
        paragraphIndent = try c.decodeIfPresent(Double.self, forKey: .paragraphIndent)
        paragraphSpacing = try c.decodeIfPresent(Double.self, forKey: .paragraphSpacing) ?? defaults.paragraphSpacing
        hangingPunctuation = try c.decodeIfPresent(Bool.self, forKey: .hangingPunctuation) ?? defaults.hangingPunctuation
        autoTheme = (try? c.decodeIfPresent(AutoTheme.self, forKey: .autoTheme)) ?? defaults.autoTheme
        nightTheme = (try? c.decodeIfPresent(ReaderTheme.self, forKey: .nightTheme)) ?? defaults.nightTheme
        nightStart = try c.decodeIfPresent(Int.self, forKey: .nightStart) ?? defaults.nightStart
        nightEnd = try c.decodeIfPresent(Int.self, forKey: .nightEnd) ?? defaults.nightEnd
        warmth = min(max(try c.decodeIfPresent(Double.self, forKey: .warmth) ?? defaults.warmth, 0), 1)
        bionic = try c.decodeIfPresent(Bool.self, forKey: .bionic) ?? defaults.bionic
        readingRuler = try c.decodeIfPresent(Bool.self, forKey: .readingRuler) ?? defaults.readingRuler
        // Настройки до шрифтов книги: кто сменил гарнитуру, выбрал её явно — книга
        // её не перебивает. Кто оставил гарнитуру по умолчанию — получает «как в книге».
        bookFonts = try c.decodeIfPresent(Bool.self, forKey: .bookFonts) ?? (fontFamily == defaults.fontFamily)
        initialLetter = (try? c.decodeIfPresent(InitialLetterStyle.self, forKey: .initialLetter)) ?? defaults.initialLetter
        initialLines = min(max(try c.decodeIfPresent(Int.self, forKey: .initialLines) ?? defaults.initialLines, 2), 3)
        openingSmallCaps = (try? c.decodeIfPresent(OpeningSmallCaps.self, forKey: .openingSmallCaps)) ?? defaults.openingSmallCaps
        chapterOpening = try c.decodeIfPresent(Bool.self, forKey: .chapterOpening) ?? defaults.chapterOpening
        chapterOrnament = (try? c.decodeIfPresent(ChapterOrnament.self, forKey: .chapterOrnament)) ?? defaults.chapterOrnament
        bookInitials = try c.decodeIfPresent(Bool.self, forKey: .bookInitials) ?? defaults.bookInitials
        footnotePlacement = (try? c.decodeIfPresent(FootnotePlacement.self, forKey: .footnotePlacement)) ?? defaults.footnotePlacement
        typesetting = (try? c.decodeIfPresent(Typesetting.self, forKey: .typesetting)) ?? defaults.typesetting
        oldstyleFigures = try c.decodeIfPresent(Bool.self, forKey: .oldstyleFigures) ?? defaults.oldstyleFigures
        ligatures = (try? c.decodeIfPresent(LigatureStyle.self, forKey: .ligatures)) ?? defaults.ligatures
        letterSpacing = TextSpacing.clampLetter(try c.decodeIfPresent(Double.self, forKey: .letterSpacing) ?? defaults.letterSpacing)
        wordSpacing = TextSpacing.clampWord(try c.decodeIfPresent(Double.self, forKey: .wordSpacing) ?? defaults.wordSpacing)
        lineGradient = try c.decodeIfPresent(Bool.self, forKey: .lineGradient) ?? defaults.lineGradient
        easyReading = try? c.decodeIfPresent(EasyReading.Backup.self, forKey: .easyReading)
    }

    /// Версия вёрстки: меняется вместе с парсерами и сборкой строки — всё, что
    /// сдвигает разбивку, должно делать старый кэш пагинации недействительным.
    /// 9 — FB2 режется на главы по вложенным секциям (ADR-061): старые страницы
    /// лежат под чужими номерами глав.
    /// 10 — формулы MathML (ADR-073): `<math>` больше не текст, а заполнитель со
    /// скрытым текстом формулы; выключная формула — свой абзац.
    /// 11 — буквицы книги (ADR-090): абзац с `span.dropcap` или `::first-letter`
    /// верстается с буквицей, обтекание меняет разбивку.
    /// 12 — CSS книги полнее: селекторы потомка, ребёнка и по `id`, `rem` и `pt`,
    /// `!important`, `text-transform`; списки определений, подписи таблиц и абзацы в
    /// ячейках разбираются иначе — отступы и кегли у тех же по длине глав другие.
    /// 13 — кегль фрагмента из CSS книги (`<span style="font-size">`): у тех же глав
    /// другие высоты строк.
    /// 14 — пробелы сжатых строк типографской вёрстки сужаются шрифтом, а не `kern`
    /// (ADR-124): ширина округляется на 1/64 точки, разбивка длинных глав сдвигается.
    public static let engineVersion = 14
    /// Версия раскладки сносок внизу страницы (ADR-084): меняется вместе с её правилами.
    public static let footnoteLayoutVersion = 1

    public static let builtInFonts = ["Georgia", "Palatino", "Charter", "Iowan Old Style", "Times New Roman", "Helvetica Neue", "Verdana", "Menlo"]

    /// Встроенные гарнитуры, шрифты для лёгкого чтения из комплекта приложения
    /// (ADR-112) и добавленные читателем (FontLibrary).
    public static var availableFonts: [String] { builtInFonts + BundledFonts.shared.families + FontLibrary.shared.families }

    /// Ключ кэша пагинации: любое изменение здесь делает старые страницы невалидными.
    public func layoutSignature(columnSize: CGSize) -> String {
        let parts: [String] = [
            fontFamily, String(format: "%.1f", fontSize), String(format: "%.2f", lineHeightMultiple),
            String(format: "%.0f", columnSize.width), String(format: "%.0f", columnSize.height),
            justified ? "j" : "l", hyphenation ? "h" : "-", respectBookStyles ? "s" : "-",
            paragraphIndent.map { String(format: "i%.1f", $0) } ?? "i-", String(format: "p%.2f", paragraphSpacing),
            bionic ? "b" : "-",
            // Шрифты книги меняют ширину строк; сами файлы у книги постоянные,
            // а кэш и так заведён на книгу — хватает признака.
            respectBookStyles && bookFonts ? "f" : "-",
            openingSignature,
            "engine\(Self.engineVersion)",
        ]
        // Сноски внизу (ADR-084) — другие страницы. Поповер подписи не меняет:
        // кэш, посчитанный до этой настройки, остаётся годным.
        let footnotes = footnotePlacement == .bottom ? ["fn\(Self.footnoteLayoutVersion)"] : []
        return (parts + footnotes + typographySignature + spacingSignature).joined(separator: "|")
    }

    /// Начало главы (ADR-090): буквица, капитель, спуск и украшение меняют разбивку.
    /// Висячая пунктуация здесь — потому что от неё зависит, где стоит кавычка
    /// перед буквицей, а значит, и ширина обтекания.
    private var openingSignature: String {
        let initial = initialLetter == .off ? "-" : "\(initialLetter.rawValue.prefix(1))\(initialLines)"
        let caps = openingSmallCaps == .off ? "-" : String(openingSmallCaps.rawValue.prefix(1))
        let opening = chapterOpening ? "o" + String(chapterOrnament.rawValue.prefix(2)) : "-"
        let book = respectBookStyles && bookInitials ? "k" : "-"
        return "c" + initial + caps + opening + book + (hangingPunctuation ? "h" : "-")
    }
}
