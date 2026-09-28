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
        // «Уменьшение движения»: полоска не течёт, а раз в секунду встаёт на
        // ближайшую десятую — без плавного движения по краю текста.
        TimelineView(.animation(minimumInterval: reduceMotion ? 1 : nil, paused: autoPage.state != .running)) { context in
            let fraction = autoPage.progress(at: context.date)
            let shown = reduceMotion ? (fraction * 10).rounded(.down) / 10 : fraction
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
