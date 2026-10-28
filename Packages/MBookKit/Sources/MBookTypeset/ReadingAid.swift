import CoreGraphics
import CoreText
import Foundation
import MBookDomain

// Режим чтения для дислексии и слабого зрения (ADR-112): интервалы, цветные строки,
// пресет «Лёгкое чтение» и шрифты из комплекта приложения.

// MARK: - Интервалы

/// Межбуквенный и межсловный интервал. Ставятся в строку главы до разбиения на строки,
/// поэтому их видят и CoreText, и Кнут — Пласс (ширины слов и пробелов берутся из той же
/// строки), и переносы, и выключка.
///
/// - Межбуквенный — один `kern` на весь кусок одного шрифта. Мягкому переносу и
///   надстрочному знаку (ударение) CoreText ширины от него не даёт (проверено по смещениям
///   строки), так что дробить кусок не нужно — а дробление дорого: `kern`, нарезанный по
///   мягким переносам, строит типсеттер длинной главы в 10–15 раз дольше (тот же TrackRuns,
///   из-за которого ADR-105 отказался от межбуквенного `kern`).
/// - Межсловный — не `kern` на пробелах (так же дорого: 280 мс против 15 на 110 тыс. знаков),
///   а пробел шрифтом той же гарнитуры, растянутым по горизонтали (матрица шрифта): пробел
///   просто шире, выключка тянет его от новой ширины. Вместе с межбуквенным — 32 мс.
enum TextSpacing {
    /// Пределы — из WCAG 1.4.12: текст обязан выдерживать 0,12 кегля между буквами
    /// и 0,16 между словами; межсловный даём вдвое шире.
    static let letterRange: ClosedRange<Double> = 0...0.12
    static let wordRange: ClosedRange<Double> = 0...0.32

    static func clampLetter(_ value: Double) -> Double { clamp(value, letterRange) }
    static func clampWord(_ value: Double) -> Double { clamp(value, wordRange) }

    private static func clamp(_ value: Double, _ range: ClosedRange<Double>) -> Double {
        guard value.isFinite else { return range.lowerBound }
        return min(max(value, range.lowerBound), range.upperBound)
    }

    /// Растянутые пробелы по шрифту и добавке: у главы их несколько, а создаются на
    /// каждую главу заново — без кэша это тысячи одинаковых шрифтов.
    private static let wideSpaces = LockedBox<[String: CTFont]>([:])

    /// Шрифт для пробела, который шире обычного на `extra` точек.
    static func wideSpaceFont(_ font: CTFont, extra: CGFloat) -> CTFont {
        let key = "\(CTFontCopyPostScriptName(font))|\(CTFontGetSize(font))|\(extra)"
        if let cached = wideSpaces.read({ $0[key] }) { return cached }
        let space = SmallCaps.advance(of: 0x20, font: font) ?? CTFontGetSize(font) / 4
        guard space > 0.01 else { return font }
        var matrix = CTFontGetMatrix(font).scaledBy(x: 1 + extra / space, y: 1)
        let wide = CTFontCreateCopyWithAttributes(font, 0, &matrix, nil)
        wideSpaces.mutate { cache in
            if cache.count > 256 { cache.removeAll() }
            cache[key] = wide
        }
        return wide
    }

    /// Интервалы в абзаце: в долях кегля каждого куска (заголовок шире, сноска уже).
    /// Картинки, формулы и буквица (у них свой `CTRunDelegate`) не трогаются.
    /// Уже стоящий `kern` (капитель уменьшенными прописными) сохраняется — добавка к нему.
    static func apply(to paragraph: NSMutableAttributedString, letter: Double, word: Double) {
        guard letter != 0 || word != 0, paragraph.length > 0 else { return }
        let length = paragraph.length
        let text = paragraph.string as NSString
        let fontKey = NSAttributedString.Key(kCTFontAttributeName as String)
        let kernKey = NSAttributedString.Key(kCTKernAttributeName as String)
        let delegateKey = NSAttributedString.Key(kCTRunDelegateAttributeName as String)
        var kerns: [(NSRange, CGFloat)] = []
        var spaces: [(NSRange, CTFont)] = []
        paragraph.enumerateAttributes(in: NSRange(location: 0, length: length)) { attributes, run, _ in
            guard attributes[delegateKey] == nil, attributes[formulaAttributeName] == nil,
                  attributes[initialAttributeName] == nil,
                  let value = attributes[fontKey], CFGetTypeID(value as CFTypeRef) == CTFontGetTypeID() else { return }
            let font = value as! CTFont
            let size = CTFontGetSize(font)
            if letter != 0 {
                let base = (attributes[kernKey] as? NSNumber).map { CGFloat($0.doubleValue) } ?? 0
                kerns.append((run, base + CGFloat(letter) * size))
            }
            if word != 0 {
                var wide: CTFont?
                for index in run.location..<NSMaxRange(run) {
                    let unit = text.character(at: index)
                    guard unit == 0x20 || unit == 0xA0 else { continue }
                    let made = wide ?? wideSpaceFont(font, extra: CGFloat(word) * size)
                    wide = made
                    spaces.append((NSRange(location: index, length: 1), made))
                }
            }
        }
        for (range, value) in kerns { paragraph.addAttribute(kernKey, value: value, range: range) }
        for (range, font) in spaces { paragraph.addAttribute(fontKey, value: font, range: range) }
    }
}

extension ReaderSettings {
    /// Часть ключа кэша пагинации (ADR-112). Без интервалов ключ прежний — кэш,
    /// посчитанный до этой настройки, остаётся годным.
    var spacingSignature: [String] {
        var parts: [String] = []
        if letterSpacing != 0 { parts.append(String(format: "ls%.3f", letterSpacing)) }
        if wordSpacing != 0 { parts.append(String(format: "ws%.3f", wordSpacing)) }
        return parts
    }

    /// Интервалы заданы — у главы длинная строка с `kern`, и кадры ей нужны через
    /// типсеттер без предела длины (см. `TypesetChapter.makeFramesetter`).
    var hasSpacing: Bool { letterSpacing != 0 || wordSpacing != 0 }
}

// MARK: - Цветные строки

/// Цвет строк страницы (ADR-112): строка переливается от одного опорного оттенка к
/// следующему, а следующая строка начинается тем, которым кончилась эта. Опорные —
/// по кругу: цвет текста → тёплый → цвет текста → холодный. Считается при отрисовке
/// по строкам кадра, как подсветка выделений, — в строку главы не вшивается, так что
/// смена темы или выключение не требуют перевёрстки.
public enum LineTint {
    /// Опорные оттенки темы. Контраст каждого к фону — не ниже 7:1 (проверено тестом,
    /// с серединами переходов), то есть с запасом над 4,5:1 из ARCHITECTURE §10.
    public static func anchors(_ theme: ReaderTheme) -> [CGColor] {
        let warm: CGColor
        let cool: CGColor
        switch theme {
        case .light:
            warm = CGColor(red: 0.64, green: 0.15, blue: 0.10, alpha: 1)
            cool = CGColor(red: 0.10, green: 0.28, blue: 0.68, alpha: 1)
        case .sepia:
            warm = CGColor(red: 0.58, green: 0.16, blue: 0.08, alpha: 1)
            cool = CGColor(red: 0.08, green: 0.25, blue: 0.55, alpha: 1)
        case .dark:
            warm = CGColor(red: 0.98, green: 0.68, blue: 0.56, alpha: 1)
            cool = CGColor(red: 0.58, green: 0.76, blue: 1.0, alpha: 1)
        case .black:
            warm = CGColor(red: 0.93, green: 0.60, blue: 0.50, alpha: 1)
            cool = CGColor(red: 0.52, green: 0.70, blue: 0.98, alpha: 1)
        }
        return [theme.foreground, warm, theme.foreground, cool]
    }

    /// Начало и конец строки `line` (номер строки на странице, с нуля).
    public static func colors(line: Int, theme: ReaderTheme) -> (start: CGColor, end: CGColor) {
        let anchors = anchors(theme)
        let index = ((line % anchors.count) + anchors.count) % anchors.count
        return (anchors[index], anchors[(index + 1) % anchors.count])
    }

    /// Цвет в точке строки: `fraction` 0 — начало, 1 — конец.
    public static func color(line: Int, fraction: CGFloat, theme: ReaderTheme) -> CGColor {
        let (start, end) = colors(line: line, theme: theme)
        return mix(start, end, min(max(fraction, 0), 1))
    }

    static func mix(_ a: CGColor, _ b: CGColor, _ t: CGFloat) -> CGColor {
        let x = rgb(a)
        let y = rgb(b)
        return CGColor(
            red: x.0 + (y.0 - x.0) * t, green: x.1 + (y.1 - x.1) * t, blue: x.2 + (y.2 - x.2) * t,
            alpha: a.alpha + (b.alpha - a.alpha) * t
        )
    }

    static func rgb(_ color: CGColor) -> (CGFloat, CGFloat, CGFloat) {
        let c = color.components ?? [0, 0, 0, 1]
        return c.count >= 3 ? (c[0], c[1], c[2]) : (c[0], c[0], c[0])
    }

    /// Контраст по WCAG 2: (L1 + 0,05) / (L2 + 0,05).
    public static func contrast(_ a: CGColor, _ b: CGColor) -> Double {
        func channel(_ v: CGFloat) -> Double {
            let v = Double(v)
            return v <= 0.03928 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
        }
        func luminance(_ color: CGColor) -> Double {
            let (r, g, b) = rgb(color)
            return 0.2126 * channel(r) + 0.7152 * channel(g) + 0.0722 * channel(b)
        }
        let la = luminance(a)
        let lb = luminance(b)
        return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)
    }

    /// Переход строки: градиент от начала к концу по ширине строки.
    static func gradient(line: Int, theme: ReaderTheme) -> CGGradient? {
        let (start, end) = colors(line: line, theme: theme)
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let colors = [start, end].map { $0.converted(to: space, intent: .defaultIntent, options: nil) ?? $0 }
        return CGGradient(colorsSpace: space, colors: colors as CFArray, locations: [0, 1])
    }
}

// MARK: - «Лёгкое чтение»

/// Пресет одной кнопкой (ADR-112): гарнитура с хорошей различимостью букв, кегль и
/// интерлиньяж побольше, интервалы, левый край без выключки и без переносов, цветные
/// строки. Включение запоминает прежнее; выключение возвращает его — кроме того, что
/// читатель успел поменять сам, пока режим был включён: его правка остаётся.
public enum EasyReading {
    public static let minimumFontSize = 21.0
    public static let minimumLineHeight = 1.6
    public static let letterSpacing = 0.06
    public static let wordSpacing = 0.16

    /// Поля, которые трогает пресет.
    public struct Look: Codable, Hashable, Sendable {
        public var fontFamily: String
        public var bookFonts: Bool
        public var fontSize: Double
        public var lineHeightMultiple: Double
        public var letterSpacing: Double
        public var wordSpacing: Double
        public var justified: Bool
        public var hyphenation: Bool
        public var lineGradient: Bool
    }

    /// Что было до включения и что поставил пресет.
    public struct Backup: Codable, Hashable, Sendable {
        public let before: Look
        public let applied: Look
    }

    /// Гарнитура пресета: первый шрифт для лёгкого чтения из комплекта, у которого
    /// есть кириллица; если такого нет — первый из комплекта (кириллицу ему подставит
    /// запасной шрифт, см. `BundledFonts.fallbackFamily`); если комплекта нет — Verdana,
    /// она есть на iOS и macOS и с кириллицей.
    public static var preferredFont: String {
        BundledFonts.shared.preferredFamily ?? BundledFonts.systemFallback
    }

    static func look(over settings: ReaderSettings, font: String) -> Look {
        Look(
            fontFamily: font, bookFonts: false,
            fontSize: max(settings.fontSize, minimumFontSize),
            lineHeightMultiple: max(settings.lineHeightMultiple, minimumLineHeight),
            letterSpacing: max(settings.letterSpacing, letterSpacing),
            wordSpacing: max(settings.wordSpacing, wordSpacing),
            justified: false, hyphenation: false, lineGradient: true
        )
    }
}

extension ReaderSettings {
    public var isEasyReading: Bool { easyReading != nil }

    var look: EasyReading.Look {
        get {
            EasyReading.Look(
                fontFamily: fontFamily, bookFonts: bookFonts, fontSize: fontSize, lineHeightMultiple: lineHeightMultiple,
                letterSpacing: letterSpacing, wordSpacing: wordSpacing, justified: justified, hyphenation: hyphenation,
                lineGradient: lineGradient
            )
        }
        set {
            fontFamily = newValue.fontFamily
            bookFonts = newValue.bookFonts
            fontSize = newValue.fontSize
            lineHeightMultiple = newValue.lineHeightMultiple
            letterSpacing = TextSpacing.clampLetter(newValue.letterSpacing)
            wordSpacing = TextSpacing.clampWord(newValue.wordSpacing)
            justified = newValue.justified
            hyphenation = newValue.hyphenation
            lineGradient = newValue.lineGradient
        }
    }

    /// Включить «Лёгкое чтение». Уже включено — ничего не меняется.
    public func withEasyReading(font: String = EasyReading.preferredFont) -> ReaderSettings {
        guard easyReading == nil else { return self }
        var copy = self
        let applied = EasyReading.look(over: self, font: font)
        copy.easyReading = EasyReading.Backup(before: look, applied: applied)
        copy.look = applied
        return copy
    }

    /// Выключить и вернуть прежнее. Поле, которое читатель поменял сам при включённом
    /// режиме (оно уже не равно поставленному пресетом), остаётся как есть.
    public func withoutEasyReading() -> ReaderSettings {
        guard let backup = easyReading else { return self }
        var copy = self
        copy.easyReading = nil
        let now = look
        let before = backup.before
        let applied = backup.applied
        func pick<T: Equatable>(_ current: T, _ set: T, _ old: T) -> T { current == set ? old : current }
        var restored = now
        restored.fontFamily = pick(now.fontFamily, applied.fontFamily, before.fontFamily)
        restored.bookFonts = pick(now.bookFonts, applied.bookFonts, before.bookFonts)
        restored.fontSize = pick(now.fontSize, applied.fontSize, before.fontSize)
        restored.lineHeightMultiple = pick(now.lineHeightMultiple, applied.lineHeightMultiple, before.lineHeightMultiple)
        restored.letterSpacing = pick(now.letterSpacing, applied.letterSpacing, before.letterSpacing)
        restored.wordSpacing = pick(now.wordSpacing, applied.wordSpacing, before.wordSpacing)
        restored.justified = pick(now.justified, applied.justified, before.justified)
        restored.hyphenation = pick(now.hyphenation, applied.hyphenation, before.hyphenation)
        restored.lineGradient = pick(now.lineGradient, applied.lineGradient, before.lineGradient)
        copy.look = restored
        return copy
    }

    public func togglingEasyReading(font: String = EasyReading.preferredFont) -> ReaderSettings {
        isEasyReading ? withoutEasyReading() : withEasyReading(font: font)
    }
}

// MARK: - Шрифты из комплекта

/// Шрифты для лёгкого чтения, которые едут в комплекте приложения (ADR-112): файлы
/// TTF/OTF в `MBookTypeset/Resources/Fonts`, только под свободной лицензией (OFL).
/// Регистрируются на процесс при первом обращении; в списке гарнитур стоят рядом со
/// встроенными. Какие семейства в комплекте — решают сами файлы: что лежит в папке, то
/// и есть, без списка в коде. Папка может быть пустой — тогда пресет берёт Verdana.
public final class BundledFonts: @unchecked Sendable {
    public static let shared = BundledFonts(
        directory: Bundle.module.resourceURL?.appendingPathComponent("Fonts", isDirectory: true)
    )

    /// Порядок предпочтения для пресета: сначала шрифты, сделанные для различимости
    /// букв, потом — для начинающих читать.
    public static let preference = [
        "Atkinson Hyperlegible Next", "Atkinson Hyperlegible", "Andika", "OpenDyslexic", "Lexend",
    ]
    /// Запасной шрифт, если в комплекте нет ни одного, и для кириллицы у шрифта без неё.
    public static let systemFallback = "Verdana"
    /// Буквы, по которым решаем, есть ли у шрифта кириллица.
    static let cyrillicProbe = "АБВГДЕЁЖЗИЙКЛМНОПРСТУФХЦЧШЩЪЫЬЭЮЯабвгдеёжзийклмнопрстуфхцчшщъыьэюя"

    private let directory: URL?
    private let lock = NSLock()
    private var loaded: [String: Bool]?

    init(directory: URL?) {
        self.directory = directory
    }

    /// Семейство → есть ли кириллица. Первое обращение регистрирует файлы.
    private var registry: [String: Bool] {
        lock.lock()
        defer { lock.unlock() }
        if let loaded { return loaded }
        var families: [String: Bool] = [:]
        let files = directory.flatMap { try? FileManager.default.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil) } ?? []
        // Регистрация — под тем же замком, что и создание шрифтов (`FontProvider`):
        // параллельные первые запросы к демону шрифтов на macOS зависают. Поэтому
        // `FontProvider` спрашивает комплект до того, как возьмёт этот замок.
        EmbeddedFontStore.coreTextLock.lock()
        defer { EmbeddedFontStore.coreTextLock.unlock() }
        do {
            for file in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent })
            where FontLibrary.fileExtensions.contains(file.pathExtension.lowercased()) {
                let descriptors = (CTFontManagerCreateFontDescriptorsFromURL(file as CFURL) as? [CTFontDescriptor]) ?? []
                guard !descriptors.isEmpty else { continue }
                var error: Unmanaged<CFError>?
                _ = CTFontManagerRegisterFontsForURL(file as CFURL, .process, &error)
                for descriptor in descriptors {
                    guard let family = CTFontDescriptorCopyAttribute(descriptor, kCTFontFamilyNameAttribute) as? String else { continue }
                    let font = CTFontCreateWithFontDescriptor(descriptor, 12, nil)
                    let covers = Self.covers(font, Self.cyrillicProbe)
                    families[family] = (families[family] ?? false) || covers
                }
            }
        }
        loaded = families
        return families
    }

    /// Семейства из комплекта по алфавиту.
    public var families: [String] {
        registry.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    public func contains(family: String) -> Bool { registry[family] != nil }

    /// Есть ли у семейства из комплекта кириллица; nil — такого семейства в комплекте нет.
    public func coversCyrillic(_ family: String) -> Bool? { registry[family] }

    /// Гарнитура для пресета (см. `EasyReading.preferredFont`).
    public var preferredFamily: String? {
        let registry = registry
        let ordered = Self.preference.filter { registry[$0] != nil }
            + registry.keys.filter { !Self.preference.contains($0) }.sorted()
        return ordered.first { registry[$0] == true } ?? ordered.first
    }

    /// Чем набирать кириллицу, если у семейства её нет: шрифт из комплекта с кириллицей,
    /// иначе Verdana. nil — у семейства кириллица есть.
    public func fallbackFamily(for family: String) -> String? {
        let registry = registry
        guard registry[family] == false else { return nil }
        return Self.preference.first { registry[$0] == true }
            ?? registry.keys.sorted().first { registry[$0] == true }
            ?? Self.systemFallback
    }

    static func covers(_ font: CTFont, _ text: String) -> Bool {
        let set = CTFontCopyCharacterSet(font) as CharacterSet
        return text.unicodeScalars.allSatisfy { set.contains($0) }
    }
}
