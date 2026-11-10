import MBookReader
import SwiftUI

// MARK: - Комментарий к классике в окне книги (ADR-120)

/// Реалии одним модификатором для iPhone, iPad и Mac: карточка слова, объяснение
/// модели, листы «Реалии книги», «Табель о рангах» и настройки, предложение
/// включить. Читалкам остаётся точки на странице, тап и пункт меню.
public struct RealiaHost: ViewModifier {
    let controller: RealiaController
    let isDark: Bool
    /// Предложение спрятано на этот заход: само уходит через полминуты, «Не надо» — навсегда.
    @State private var suggestionHidden = false

    public init(controller: RealiaController, isDark: Bool) {
        self.controller = controller
        self.isDark = isDark
    }

    public func body(content: Content) -> some View {
        content
            .overlay { suggestion }
            .animation(.easeOut(duration: 0.2), value: controller.shouldSuggest)
            .sheet(item: Binding(get: { controller.card }, set: { controller.card = $0 })) { card in
                RealiaSheetFrame(title: card.entry.title, onClose: { controller.card = nil }) {
                    RealiaCardContent(controller: controller, card: card, onHide: { controller.hide(card.entry.id) })
                }
                .preferredColorScheme(isDark ? .dark : .light)
            }
            .sheet(item: Binding(get: { controller.sheet }, set: { controller.sheet = $0 })) { sheet in
                RealiaSheetFrame(title: sheet.title, onClose: { controller.sheet = nil }) {
                    switch sheet {
                    case .list: RealiaListView(controller: controller)
                    case .ladder: RankLadderScreen(controller: controller, highlight: nil)
                    case .settings: RealiaSettingsView(controller: controller)
                    }
                }
                .preferredColorScheme(isDark ? .dark : .light)
            }
            .sheet(item: Binding(get: { controller.explanation }, set: { controller.explanation = $0 })) { explanation in
                RealiaSheetFrame(title: explanation.word, onClose: { controller.explanation = nil }) {
                    RealiaExplanationView(controller: controller)
                }
                .preferredColorScheme(isDark ? .dark : .light)
            }
    }

    @ViewBuilder
    private var suggestion: some View {
        if controller.shouldSuggest, !suggestionHidden {
            RealiaSuggestionBanner(
                onEnable: { controller.setEnabled(true) },
                onDecline: { controller.dismissSuggestion() }
            )
            .task {
                try? await Task.sleep(for: .seconds(30))
                withAnimation(.easeOut(duration: 0.2)) { suggestionHidden = true }
            }
        }
    }
}

extension RealiaController.Sheet {
    var title: String {
        switch self {
        case .list: String(localized: "Реалии книги")
        case .ladder: String(localized: "Табель о рангах")
        case .settings: String(localized: "Реалии и чины")
        }
    }
}

/// Лист с заголовком и «Готово»: на iPhone — с половины экрана, на Mac — окно листа.
struct RealiaSheetFrame<Content: View>: View {
    let title: String
    let onClose: () -> Void
    @ViewBuilder let content: Content

    var body: some View {
        NavigationStack {
            content
                .navigationTitle(title)
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) { Button("Готово", action: onClose) }
                }
        }
        #if os(iOS)
        .presentationDetents([.medium, .large])
        #else
        .frame(minWidth: 460, minHeight: 540)
        #endif
    }
}

/// «Похоже на русскую классику — размечать реалии?» Один раз, без настойчивости.
struct RealiaSuggestionBanner: View {
    let onEnable: () -> Void
    let onDecline: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Комментарий к классике", systemImage: "text.book.closed")
                .font(.subheadline.weight(.semibold))
            Text("Похоже, это русская классика. Старые слова — чины, деньги, меры, одежду — можно отметить точками: тап по слову покажет пояснение и пересчёт. Включить можно и позже в меню книги.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Не надо", action: onDecline)
                    .buttonStyle(.borderless)
                Button("Включить", action: onEnable)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
            }
        }
        .padding(14)
        .frame(maxWidth: 520)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .shadow(color: .black.opacity(0.12), radius: 10, y: 3)
        .padding(.horizontal, 16)
        .padding(.bottom, 56)
        .frame(maxHeight: .infinity, alignment: .bottom)
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }
}
