import MBookTypeset
import SwiftUI
import UniformTypeIdentifiers

/// Гарнитура: встроенные и свои шрифты, добавление TTF/OTF и удаление своего.
/// Одна и та же на iPhone и Mac.
public struct FontFamilyRows: View {
    @Binding var settings: ReaderSettings
    @State private var isImporting = false
    @State private var error: String?
    /// Перерисовать список после установки: библиотека шрифтов не наблюдаемая.
    @State private var revision = 0

    public init(settings: Binding<ReaderSettings>) {
        _settings = settings
    }

    /// «Как в книге» в списке несёт пустая строка: выбрать её — включить шрифты
    /// книги, оставив прежнюю гарнитуру для текста, где книга шрифт не назвала.
    private var selection: Binding<String> {
        Binding(
            get: { settings.bookFonts ? "" : settings.fontFamily },
            set: { family in
                if family.isEmpty {
                    settings.bookFonts = true
                } else {
                    settings.bookFonts = false
                    settings.fontFamily = family
                }
            }
        )
    }

    public var body: some View {
        Picker("Гарнитура", selection: selection) {
            Text("Как в книге").tag("")
            Divider()
            ForEach(ReaderSettings.builtInFonts, id: \.self) { Text($0).font(.custom($0, size: 15)).tag($0) }
            // Шрифты для лёгкого чтения из комплекта приложения (ADR-112).
            let bundled = BundledFonts.shared.families
            if !bundled.isEmpty {
                Divider()
                ForEach(bundled, id: \.self) { Text($0).font(.custom($0, size: 15)).tag($0) }
            }
            let own = FontLibrary.shared.families
            if !own.isEmpty {
                Divider()
                ForEach(own, id: \.self) { Text($0).font(.custom($0, size: 15)).tag($0) }
            }
        }
        .id(revision)
        Button("Добавить шрифт…", systemImage: "plus") { isImporting = true }
            .fileImporter(isPresented: $isImporting, allowedContentTypes: Self.fontTypes, allowsMultipleSelection: true) { result in
                guard case .success(let urls) = result else { return }
                var added: [String] = []
                for url in urls {
                    do { added += try FontLibrary.shared.install(from: url) } catch { self.error = error.localizedDescription }
                }
                revision += 1
                if let first = added.first {
                    settings.fontFamily = first
                    settings.bookFonts = false
                }
            }
            .alert("Шрифт не добавился", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
                Button("Понятно", role: .cancel) {}
            } message: { Text(error ?? "") }
        if !settings.bookFonts, FontLibrary.shared.contains(family: settings.fontFamily) {
            Button("Удалить «\(settings.fontFamily)»", systemImage: "trash", role: .destructive) {
                FontLibrary.shared.remove(family: settings.fontFamily)
                settings.fontFamily = ReaderSettings().fontFamily
                revision += 1
            }
        }
    }

    static var fontTypes: [UTType] {
        [.font] + FontLibrary.fileExtensions.compactMap { UTType(filenameExtension: $0) }
    }
}

/// Абзацы: красная строка, интервал, висячая пунктуация.
public struct ParagraphSettingsSection: View {
    @Binding var settings: ReaderSettings

    public init(settings: Binding<ReaderSettings>) {
        _settings = settings
    }

    /// Отступ «как в книге» — это nil; в Picker его несёт -1.
    private var indent: Binding<Double> {
        Binding(get: { settings.paragraphIndent ?? -1 }, set: { settings.paragraphIndent = $0 < 0 ? nil : $0 })
    }

    public var body: some View {
        Section {
            Picker("Красная строка", selection: indent) {
                Text("Как в книге").tag(-1.0)
                Text("Без отступа").tag(0.0)
                Text("1 кегль").tag(1.0)
                Text("1,5 кегля").tag(1.5)
                Text("2 кегля").tag(2.0)
            }
            Stepper(value: $settings.paragraphSpacing, in: 0...1.5, step: 0.25) {
                LabeledContent("Интервал между абзацами",
                               value: settings.paragraphSpacing == 0 ? String(localized: "как в книге") : settings.paragraphSpacing.formatted() + String(localized: " кегля"))
            }
            Toggle("Висячая пунктуация", isOn: $settings.hangingPunctuation)
        } header: {
            Text("Абзацы")
        } footer: {
            Text("Висячая пунктуация выносит кавычки, точки и запятые за край строки: край текста выглядит ровным, как в книжном наборе.")
        }
    }
}

/// Начало главы (ADR-090): буквица, капитель, спуск и украшение под заголовком.
public struct ChapterOpeningSection: View {
    @Binding var settings: ReaderSettings

    public init(settings: Binding<ReaderSettings>) {
        _settings = settings
    }

    public var body: some View {
        Section {
            Picker("Буквица", selection: $settings.initialLetter) {
                ForEach(InitialLetterStyle.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            if settings.initialLetter != .off {
                Picker("Высота буквицы", selection: $settings.initialLines) {
                    Text("2 строки").tag(2)
                    Text("3 строки").tag(3)
                }
            }
            Picker("Капитель", selection: $settings.openingSmallCaps) {
                ForEach(OpeningSmallCaps.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            Toggle("Оформить начало главы", isOn: $settings.chapterOpening)
            if settings.chapterOpening {
                Picker("Под заголовком", selection: $settings.chapterOrnament) {
                    ForEach(ChapterOrnament.allCases, id: \.self) { Text($0.title).tag($0) }
                }
            }
            if settings.respectBookStyles {
                Toggle("Буквицы книги", isOn: $settings.bookInitials)
            }
        } header: {
            Text("Начало главы")
        } footer: {
            Text("Буквица и капитель — у первого абзаца после заголовка и эпиграфа. Оформление начала главы опускает её на треть страницы, ставит заголовок по центру и убирает отступ первой строки. «Буквицы книги» — те, что размечены в самой книге: показывать их вместо своей.")
        }
    }
}

/// Сноски: поповером по тапу или внизу страницы (ADR-084).
public struct FootnoteSettingsSection: View {
    @Binding var settings: ReaderSettings

    public init(settings: Binding<ReaderSettings>) {
        _settings = settings
    }

    public var body: some View {
        Section {
            Picker("Сноски", selection: $settings.footnotePlacement) {
                ForEach(FootnotePlacement.allCases, id: \.self) { Text($0.title).tag($0) }
            }
        } header: {
            Text("Сноски")
        } footer: {
            Text("Внизу страницы — как в бумажной книге: под короткой линейкой, мелким кеглем. Длинная сноска продолжается на следующей странице. Тап по сноске открывает её целиком.")
        }
    }
}

/// Фокус: опорные буквы и линейка.
public struct FocusSettingsSection: View {
    @Binding var settings: ReaderSettings

    public init(settings: Binding<ReaderSettings>) {
        _settings = settings
    }

    public var body: some View {
        Section {
            Toggle("Опорные буквы", isOn: $settings.bionic)
            Toggle("Линейка", isOn: $settings.readingRuler)
        } header: {
            Text("Фокус")
        } footer: {
            #if os(macOS)
            Text("Опорные буквы — начало слова полужирным: глаз быстрее идёт по строке. Линейка приглушает всё, кроме одной строки; ведётся стрелками ↑ и ↓, с края листает страницу.")
            #else
            Text("Опорные буквы — начало слова полужирным: глаз быстрее идёт по строке. Линейка приглушает всё, кроме одной строки; ведётся свайпом вверх и вниз, с края листает страницу.")
            #endif
        }
    }
}

/// Лёгкое чтение (ADR-112): пресет одной кнопкой, интервалы и цветные строки.
/// Одна и та же на iPhone и Mac.
public struct EasyReadingSection: View {
    @Binding var settings: ReaderSettings

    public init(settings: Binding<ReaderSettings>) {
        _settings = settings
    }

    private var easyReading: Binding<Bool> {
        Binding(
            get: { settings.isEasyReading },
            set: { on in settings = on ? settings.withEasyReading() : settings.withoutEasyReading() }
        )
    }

    private func spacing(_ value: Double) -> String {
        value == 0 ? String(localized: "обычный") : value.formatted(.percent.precision(.fractionLength(0)))
    }

    public var body: some View {
        Section {
            Toggle("Лёгкое чтение", isOn: easyReading)
            Stepper(value: $settings.letterSpacing, in: 0...0.12, step: 0.01) {
                LabeledContent("Между буквами", value: spacing(settings.letterSpacing))
            }
            Stepper(value: $settings.wordSpacing, in: 0...0.32, step: 0.04) {
                LabeledContent("Между словами", value: spacing(settings.wordSpacing))
            }
            Toggle("Цветные строки", isOn: $settings.lineGradient)
        } header: {
            Text("Лёгкое чтение")
        } footer: {
            Text("Лёгкое чтение ставит шрифт с хорошо различимыми буквами, кегль и интервалы крупнее, левый край без выключки и переносов и цветные строки; выключение возвращает прежние настройки, кроме тех, что вы поменяли сами. Интервалы — в долях кегля. Цветные строки переливаются от оттенка к оттенку: конец строки и начало следующей одного цвета, глаз не теряет строку.")
        }
    }
}
