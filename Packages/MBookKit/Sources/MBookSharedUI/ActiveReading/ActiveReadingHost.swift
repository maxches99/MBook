import MBookLibrary
import MBookReader
import SwiftUI

/// Активное чтение в окне книги (ADR-110) — одним модификатором для iPhone, iPad
/// и Mac: плашка и карточка «Проверь себя», предложение по жанру, лист с
/// вопросами и картой, слежение за главами. Читалкам остаётся пункт меню.
public struct ActiveReadingHost: ViewModifier {
    let controller: ActiveReadingController
    @Binding var sheet: ActiveReadingSheet.Tab?
    /// Тёмная тема страницы — листу.
    let isDark: Bool
    /// Предложение спрятано на этот заход: само уходит через полминуты, а
    /// «Не надо» — навсегда.
    @State private var suggestionHidden = false

    public init(controller: ActiveReadingController, sheet: Binding<ActiveReadingSheet.Tab?>, isDark: Bool) {
        self.controller = controller
        _sheet = sheet
        self.isDark = isDark
    }

    public func body(content: Content) -> some View {
        content
            .overlay { overlay }
            .animation(.easeOut(duration: 0.2), value: controller.card)
            .animation(.easeOut(duration: 0.2), value: controller.shouldSuggest)
            .sheet(item: $sheet) { tab in
                ActiveReadingSheet(controller: controller, tab: tab, onClose: { sheet = nil }, onShow: { anchor in
                    sheet = nil
                    controller.show(anchor)
                })
                #if os(iOS)
                .presentationDetents([.medium, .large])
                #endif
                .preferredColorScheme(isDark ? .dark : .light)
            }
            // Книга открылась — состояние с диска, движок, вопросы текущей главы заранее.
            .onChange(of: controller.reader.chapter == nil, initial: true) { _, missing in
                guard !missing, !controller.isLoaded else { return }
                controller.onReviewChanged = { [store = controller.reader.store] in
                    Task { await ComprehensionReminder.reschedule(store) }
                }
                Task { await controller.load() }
            }
            .onChange(of: controller.reader.position) { controller.positionChanged() }
            .onChange(of: controller.reader.position.spineIndex) { old, new in controller.chapterChanged(from: old, to: new) }
            .onDisappear { controller.stop() }
    }

    @ViewBuilder
    private var overlay: some View {
        if let card = controller.card {
            if card.expanded {
                QuizCardView(controller: controller, card: card) { anchor in
                    withAnimation(.easeOut(duration: 0.18)) { controller.collapseCard() }
                    controller.show(anchor)
                }
                .id(card.id)
            } else {
                QuizPromptBanner(
                    title: card.reviewIDs == nil ? (controller.state.chapter(card.spine)?.title ?? controller.title(card.spine))
                        : String(localized: "Повторение"),
                    count: controller.records(for: card).filter { card.reviewIDs != nil || $0.isOpen }.count,
                    onStart: { withAnimation(.easeOut(duration: 0.18)) { controller.expandCard() } },
                    onLater: { withAnimation(.easeOut(duration: 0.18)) { controller.closeCard() } }
                )
            }
        } else if controller.shouldSuggest, !suggestionHidden {
            SuggestionBanner(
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

/// «Похоже на нон-фикшн — включить активное чтение?» Один раз, без настойчивости.
struct SuggestionBanner: View {
    let onEnable: () -> Void
    let onDecline: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Активное чтение", systemImage: "brain.head.profile")
                .font(.subheadline.weight(.semibold))
            Text("Похоже, это нон-фикшн. В конце главы — три вопроса по ней и карта аргументов, а то, что не далось, вернётся на повторение. Можно включить и позже в меню книги.")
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
