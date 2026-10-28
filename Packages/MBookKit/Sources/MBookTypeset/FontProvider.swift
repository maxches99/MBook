import CoreText
import Foundation
import MBookDomain

/// Создание CTFont — операция недешёвая, а запрашиваются одни и те же несколько
/// вариантов на всю книгу. Кэш обязателен и общий на процесс: каждый новый шрифт —
/// синхронный запрос к демону шрифтов по XPC, а главы верстаются параллельно
/// (текущая, соседние, индексация). С кэшем на сборщик каждая глава заново
/// спрашивала демона, и параллельная вёрстка вставала в очередь к нему.
/// `CTFont` неизменяем и потокобезопасен.
///
/// Создание — под одним замком: одновременные первые запросы к демону шрифтов из
/// нескольких потоков на macOS зависают намертво (восемь параллельных тестов
/// корпуса вставали в `XTCopyFontWithName` навсегда), а по одному он отвечает
/// мгновенно. Каждый шрифт создаётся один раз, так что замок почти не ждут.
final class FontProvider {
    private static let shared = LockedBox<[Key: CTFont]>([:])
    /// Общий с регистрацией шрифтов книг: тот же демон, та же беда с параллельностью.
    private static let creation = EmbeddedFontStore.coreTextLock

    private struct Key: Hashable {
        let family: String
        let book: BookFontFamily?
        let size: Double
        let bold: Bool
        let italic: Bool
        let monospaced: Bool
    }

    private var cache: [Key: CTFont] = [:]

    /// Системные гарнитуры для родовых семейств CSS — есть и на iOS, и на macOS.
    static func systemFamily(for family: BookFontFamily) -> String? {
        switch family {
        case .serif: "Times New Roman"
        case .sansSerif: "Helvetica Neue"
        case .monospace: "Menlo"
        case .embedded, .reader: nil
        }
    }

    /// `family` — гарнитура читателя; `book` — шрифт, который просит книга (уже
    /// с учётом настроек: nil — книга не просит или читатель выбрал свой).
    func font(family: String, book: BookFontFamily? = nil, size: Double, weight: FontWeight, italic: Bool, monospaced: Bool) -> CTFont {
        // Код остаётся моноширинным, что бы ни просила книга; «шрифт читателя» —
        // то же, что без книги: один ключ кэша на оба случая.
        let book: BookFontFamily? = monospaced || book == .reader ? nil : book
        let key = Key(family: family, book: book, size: size, bold: weight == .bold, italic: italic, monospaced: monospaced)
        if let cached = cache[key] { return cached }
        if let shared = Self.shared.value[key] {
            cache[key] = shared
            return shared
        }
        // Шрифт из комплекта (ADR-112) — спросить до замка: первое обращение к комплекту
        // регистрирует его файлы под тем же замком.
        let resolvedFamily = book.flatMap(Self.systemFamily) ?? family
        let bundled = !monospaced && BundledFonts.shared.contains(family: resolvedFamily)
        let cascade = bundled ? BundledFonts.shared.fallbackFamily(for: resolvedFamily) : nil
        Self.creation.lock()
        defer { Self.creation.unlock() }
        // Пока ждали замок, этот шрифт мог создать другой поток.
        if let shared = Self.shared.value[key] {
            cache[key] = shared
            return shared
        }

        var traits: CTFontSymbolicTraits = []
        if key.bold { traits.insert(.traitBold) }
        if italic { traits.insert(.traitItalic) }

        if case .embedded(let faces)? = book, let font = Self.embeddedFont(faces, size: size, bold: key.bold, italic: italic) {
            cache[key] = font
            Self.shared.mutate { $0[key] = font }
            return font
        }
        let family = book.flatMap(Self.systemFamily) ?? family
        let baseName = monospaced ? "Menlo" : family
        // Свой шрифт ищем по семейству: имя семейства — не PostScript-имя, и
        // CTFontCreateWithName по нему подставил бы системный шрифт.
        if !monospaced, bundled || FontLibrary.shared.contains(family: family) {
            var attributes: [CFString: Any] = [
                kCTFontFamilyNameAttribute: family,
                kCTFontTraitsAttribute: [kCTFontSymbolicTrait: traits.rawValue],
            ]
            // Шрифт без кириллицы (ADR-112): русские буквы — запасным шрифтом того же
            // начертания, а не тем, что подставит система.
            if let cascade {
                attributes[kCTFontCascadeListAttribute] = [CTFontDescriptorCreateWithAttributes([
                    kCTFontFamilyNameAttribute: cascade,
                    kCTFontTraitsAttribute: [kCTFontSymbolicTrait: traits.rawValue],
                ] as CFDictionary)]
            }
            let descriptor = CTFontDescriptorCreateWithAttributes(attributes as CFDictionary)
            let font = CTFontCreateWithFontDescriptor(descriptor, size, nil)
            cache[key] = font
            Self.shared.mutate { $0[key] = font }
            return font
        }
        let base = CTFontCreateWithName(baseName as CFString, size, nil)

        let font: CTFont
        if traits.isEmpty {
            font = base
        } else {
            font = CTFontCreateCopyWithSymbolicTraits(base, size, nil, traits, traits) ?? base
        }
        cache[key] = font
        Self.shared.mutate { $0[key] = font }
        return font
    }

    // MARK: - Шрифт формул (ADR-073)

    /// Гарнитура формул: STIX Two Math (есть в macOS) — с математическими
    /// алфавитами и знаками; иначе STIX General (есть в iOS), иначе Times. Проверяем
    /// по PostScript-имени: CTFontCreateWithName молча подставляет другой шрифт.
    static let mathFace: (name: String, hasMathAlphabets: Bool) = {
        creation.lock()
        defer { creation.unlock() }
        for (name, alphabets) in [("STIXTwoMath-Regular", true), ("STIXGeneral-Regular", false)] {
            let font = CTFontCreateWithName(name as CFString, 12, nil)
            if CTFontCopyPostScriptName(font) as String == name { return (name, alphabets) }
        }
        return ("TimesNewRomanPSMT", false)
    }()

    /// Шрифт формул нужного кегля. Жирный и курсив — начертанием, если у шрифта
    /// нет математических алфавитов (или знака нет в них — кириллица).
    func mathFont(size: Double, bold: Bool = false, italic: Bool = false) -> CTFont {
        let face = Self.mathFace
        let key = Key(family: "#math:" + face.name, book: nil, size: size, bold: bold, italic: italic, monospaced: false)
        if let cached = cache[key] { return cached }
        if let shared = Self.shared.value[key] {
            cache[key] = shared
            return shared
        }
        Self.creation.lock()
        defer { Self.creation.unlock() }
        if let shared = Self.shared.value[key] {
            cache[key] = shared
            return shared
        }
        let base = CTFontCreateWithName(face.name as CFString, size, nil)
        var traits: CTFontSymbolicTraits = []
        if bold { traits.insert(.traitBold) }
        if italic { traits.insert(.traitItalic) }
        let font = traits.isEmpty ? base : (CTFontCreateCopyWithSymbolicTraits(base, size, nil, traits, traits) ?? base)
        cache[key] = font
        Self.shared.mutate { $0[key] = font }
        return font
    }

    /// Начертание встроенного шрифта: сначала точное по `@font-face`, иначе ближайшее
    /// (курсив важнее жирного — его видно сильнее). Если нужного начертания в книге
    /// нет, просим его у CoreText по признакам; не нашлось — берём ближайшее как есть.
    /// nil — шрифт не зарегистрирован (книга закрыта, файл битый): тогда шрифт читателя.
    private static func embeddedFont(_ faces: [EmbeddedFontFace], size: Double, bold: Bool, italic: Bool) -> CTFont? {
        let store = EmbeddedFontStore.shared
        let candidates = faces.filter { store.contains($0.key) }
        guard let face = candidates.min(by: { distance($0, bold, italic) < distance($1, bold, italic) }),
              let descriptor = store.descriptor(for: face.key) else { return nil }
        let font = CTFontCreateWithFontDescriptor(descriptor, size, nil)
        guard face.bold != bold || face.italic != italic else { return font }
        var traits: CTFontSymbolicTraits = []
        if bold { traits.insert(.traitBold) }
        if italic { traits.insert(.traitItalic) }
        return CTFontCreateCopyWithSymbolicTraits(font, size, nil, traits, [.traitBold, .traitItalic]) ?? font
    }

    private static func distance(_ face: EmbeddedFontFace, _ bold: Bool, _ italic: Bool) -> Int {
        (face.italic == italic ? 0 : 2) + (face.bold == bold ? 0 : 1)
    }
}
