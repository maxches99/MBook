import MBookReader
import SwiftUI

/// Меню «Слушать»: «Отметить момент» (⌘⇧D, ADR-117) — закладка на том, что звучит
/// (аудиокнига, «читать и слушать», чтение вслух), и по настройке заметка голосом;
/// во время диктовки то же сочетание её заканчивает.
public struct MomentCommands: Commands {
    public init() {}

    public var body: some Commands {
        CommandMenu("Слушать") {
            MomentMenuItems()
        }
    }
}

/// Пункты — отдельным видом: так меню следит за состоянием диктовки.
private struct MomentMenuItems: View {
    var body: some View {
        let center = MomentCenter.shared
        Button(center.isDictating ? String(localized: "Закончить заметку") : String(localized: "Отметить момент")) {
            Task { await center.mark(source: .keyboard) }
        }
        .keyboardShortcut("d", modifiers: [.command, .shift])
        .disabled(!center.hasHost && !center.isDictating)
        Button("Отменить заметку") { center.cancelDictation() }
            .disabled(!center.isDictating)
    }
}
