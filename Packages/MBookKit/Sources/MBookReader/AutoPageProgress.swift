import MBookDomain
import SwiftUI

/// Тонкая полоска автолистания: какая доля времени страницы прошла. Для
/// VoiceOver её нет — о режиме говорит плашка с кнопками.
public struct AutoPageProgress: View {
    let autoPage: AutoPageController
    let color: Color
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(autoPage: AutoPageController, color: Color) {
        self.autoPage = autoPage
        self.color = color
    }

    public var body: some View {
        // «Уменьшение движения» и экономия энергии: полоска не течёт, а раз в
        // секунду встаёт на ближайшую десятую — без плавного движения по краю текста.
        // Иначе — десять кадров в секунду: полоске в два пункта частота экрана
        // (до 120 Гц) не нужна, а батарею она держит всю страницу (ADR-122).
        let stepped = reduceMotion || EnergySaver.isConstrained
        TimelineView(.animation(minimumInterval: stepped ? 1 : 0.1, paused: autoPage.state != .running)) { context in
            let fraction = autoPage.progress(at: context.date)
            let shown = stepped ? (fraction * 10).rounded(.down) / 10 : fraction
            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Capsule().fill(color.opacity(0.1))
                    Capsule().fill(color.opacity(autoPage.state == .running ? 0.4 : 0.2))
                        .frame(width: proxy.size.width * shown)
                }
            }
        }
        .frame(height: 2)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
