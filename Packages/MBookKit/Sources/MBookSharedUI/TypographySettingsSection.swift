import MBookTypeset
import SwiftUI

/// Вёрстка строк и OpenType-фичи шрифта (ADR-105). Одна и та же на iPhone и Mac.
public struct TypographySettingsSection: View {
    @Binding var settings: ReaderSettings

    public init(settings: Binding<ReaderSettings>) {
        _settings = settings
    }

    public var body: some View {
        Section {
            Picker("Вёрстка", selection: $settings.typesetting) {
                ForEach(Typesetting.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            Toggle("Старостильные цифры", isOn: $settings.oldstyleFigures)
            Picker("Лигатуры", selection: $settings.ligatures) {
                ForEach(LigatureStyle.allCases, id: \.self) { Text($0.title).tag($0) }
            }
        } header: {
            Text("Набор")
        } footer: {
            Text("Типографская вёрстка подбирает переносы строк сразу для всего абзаца, а не строка за строкой: пробелы ровнее, переносов подряд меньше. Буквы в строке чуть сжимаются или растягиваются, чтобы не было дыр; стихи — с висячим отступом, строфа не рвётся между страницами. Старостильные цифры и лигатуры — если они есть в шрифте.")
        }
    }
}
