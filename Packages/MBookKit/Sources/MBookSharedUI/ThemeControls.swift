import MBookTypeset
import SwiftUI

/// Тёплый оттенок поверх страницы: умножение на янтарный. Белое желтеет, чёрное
/// остаётся чёрным — на тёмной теме оттенок почти не заметен, и так и надо.
public struct WarmthOverlay: View {
    let warmth: Double

    public init(warmth: Double) {
        self.warmth = warmth
    }

    public var body: some View {
        Color(red: 1.0, green: 0.62, blue: 0.25)
            .opacity(min(max(warmth, 0), 1) * 0.45)
            .blendMode(.multiply)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// Автосмена темы: когда включать ночную, какую, и тёплый оттенок.
public struct ThemeScheduleSection: View {
    @Binding var settings: ReaderSettings

    public init(settings: Binding<ReaderSettings>) {
        _settings = settings
    }

    private func time(_ keyPath: WritableKeyPath<ReaderSettings, Int>) -> Binding<Date> {
        Binding(
            get: {
                let minutes = settings[keyPath: keyPath]
                return Calendar.current.date(bySettingHour: minutes / 60, minute: minutes % 60, second: 0, of: Date()) ?? Date()
            },
            set: { date in
                let parts = Calendar.current.dateComponents([.hour, .minute], from: date)
                settings[keyPath: keyPath] = (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
            }
        )
    }

    public var body: some View {
        Section {
            Picker("Ночная тема", selection: $settings.autoTheme) {
                ForEach(AutoTheme.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            if settings.autoTheme != .off {
                Picker("Ночью", selection: $settings.nightTheme) {
                    ForEach(ReaderTheme.allCases, id: \.self) { Text($0.title).tag($0) }
                }
            }
            if settings.autoTheme == .schedule {
                DatePicker("С", selection: time(\.nightStart), displayedComponents: .hourAndMinute)
                DatePicker("До", selection: time(\.nightEnd), displayedComponents: .hourAndMinute)
            }
            LabeledContent(settings.autoTheme == .off ? String(localized: "Тёплый оттенок") : String(localized: "Тёплый оттенок ночью")) {
                HStack {
                    Image(systemName: "sun.max").foregroundStyle(.secondary)
                    Slider(value: $settings.warmth, in: 0...1).accessibilityLabel("Тёплый оттенок")
                    Image(systemName: "sunset").foregroundStyle(.orange)
                }
            }
        } header: {
            Text("Время суток")
        } footer: {
            Text(footer)
        }
    }

    private var footer: String {
        switch settings.autoTheme {
        case .off: String(localized: "Тема выбирается вручную. Тёплый оттенок убирает синий свет со страницы — вечером глазам спокойнее.")
        case .system: String(localized: "Днём — выбранная тема, ночью — «\(settings.nightTheme.title)», вместе с тёмным оформлением системы. В настройках экрана его можно включать по закату.")
        case .schedule: String(localized: "Днём — выбранная тема, ночью — «\(settings.nightTheme.title)». Тёплый оттенок — только ночью.")
        }
    }
}
