import SwiftUI

// Общие экраны (каталоги, статистика) живут на iPhone, iPad и Mac. Модификаторы,
// которых нет на одной из платформ, — здесь, чтобы не рассыпать #if по вьюхам.

extension View {
    /// Заголовок в строке навигации, а не крупным: на Mac — как есть.
    func inlineNavigationTitle() -> some View {
        #if os(iOS)
        navigationBarTitleDisplayMode(.inline)
        #else
        self
        #endif
    }

    /// Поле адреса или логина: без автозаглавных, клавиатура для URL.
    func urlKeyboard() -> some View {
        #if os(iOS)
        keyboardType(.URL).textInputAutocapitalization(.never)
        #else
        self
        #endif
    }
}

extension SearchFieldPlacement {
    /// Поле поиска, которое не прячется при прокрутке.
    static var alwaysVisible: SearchFieldPlacement {
        #if os(iOS)
        .navigationBarDrawer(displayMode: .always)
        #else
        .automatic
        #endif
    }
}

extension Color {
    static var platformSecondaryBackground: Color {
        #if os(iOS)
        Color(uiColor: .secondarySystemBackground)
        #else
        Color(nsColor: .controlBackgroundColor)
        #endif
    }
}
