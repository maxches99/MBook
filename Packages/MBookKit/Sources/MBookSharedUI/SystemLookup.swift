import SwiftUI
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif
#if canImport(Translation)
import Translation
#endif

// Системные словарь и перевод для экранов вне читалки (словарик): те же, что в
// меню выделения (ADR-026), — сторонних сервисов нет.

/// Системный лист перевода. С `onReplace` в листе есть кнопка «Заменить
/// переводом» — ею перевод попадает в карточку словарика.
public struct SystemTranslation: ViewModifier {
    @Binding var text: String?
    var onReplace: ((String) -> Void)?

    public init(text: Binding<String?>, onReplace: ((String) -> Void)? = nil) {
        _text = text
        self.onReplace = onReplace
    }

    public static var isAvailable: Bool {
        #if canImport(Translation)
        if #available(iOS 17.4, macOS 14.4, *) { return true }
        #endif
        return false
    }

    public func body(content: Content) -> some View {
        #if canImport(Translation)
        if #available(iOS 17.4, macOS 14.4, *) {
            content.translationPresentation(
                isPresented: Binding(get: { text != nil }, set: { if !$0 { text = nil } }),
                text: text ?? "",
                replacementAction: onReplace
            )
        } else {
            content
        }
        #else
        content
        #endif
    }
}

#if canImport(UIKit)
/// Системный словарь листом: показывает и «Словарь не найден» с кнопкой загрузки.
public struct DictionarySheet: UIViewControllerRepresentable {
    let term: String

    public init(term: String) {
        self.term = term
    }

    public func makeUIViewController(context: Context) -> UIReferenceLibraryViewController {
        UIReferenceLibraryViewController(term: term)
    }

    public func updateUIViewController(_ controller: UIReferenceLibraryViewController, context: Context) {}
}
#endif

enum SystemDictionary {
    #if os(macOS)
    /// На Mac — приложение «Словарь»: у SwiftUI нет поповера определения без NSView.
    @MainActor
    static func open(_ term: String) {
        let encoded = term.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? term
        if let url = URL(string: "dict://" + encoded) {
            NSWorkspace.shared.open(url)
        }
    }
    #endif
}
