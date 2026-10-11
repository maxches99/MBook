import MBookReader
import MBookTypeset
import SwiftUI

/// Быстрое чтение по слову (ADR-079): слово в центре, опорная буква цветом на одной
/// и той же вертикали. Тап — пауза и пуск, свайп — на фразу назад или вперёд,
/// удержание — абзац с текущим словом. С клавиатуры (Mac, iPad): пробел, стрелки
/// ←/→ — фразы, ↑/↓ и +/− — темп, Esc — выход. Шрифт и тема — читателя.
public struct RapidReadingView: View {
    let controller: RapidReadingController
    let settings: ReaderSettings
    let onClose: () -> Void
    @FocusState private var focused: Bool

    public init(controller: RapidReadingController, settings: ReaderSettings, onClose: @escaping () -> Void) {
        self.controller = controller
        self.settings = settings
        self.onClose = onClose
    }

    private var theme: ReaderTheme { settings.theme }
    private var foreground: Color { Color(cgColor: theme.foreground) }
    private var background: Color { Color(cgColor: theme.background) }
    /// Опорная буква: красноватая, как принято в таких читалках; на тёмных темах светлее.
    private var accent: Color {
        theme.isDarkContent ? Color(red: 1.0, green: 0.45, blue: 0.40) : Color(red: 0.80, green: 0.12, blue: 0.12)
    }
    /// Вертикаль опорной буквы — левее середины: после неё у слова остаётся больше букв.
    private static let focusLine: CGFloat = 0.42

    private var wordSize: CGFloat { CGFloat(min(max(settings.fontSize * 1.9, 30), 64)) }

    public var body: some View {
        ZStack {
            background.ignoresSafeArea()
            VStack(spacing: 0) {
                topBar
                Spacer(minLength: 0)
                stage
                    .frame(height: wordSize * 3.2)
                Text(statusLine)
                    .font(.footnote)
                    .foregroundStyle(foreground.opacity(0.55))
                    .multilineTextAlignment(.center)
                    .padding(.top, 12)
                    .padding(.horizontal, 24)
                    .frame(minHeight: 44, alignment: .top)
                Spacer(minLength: 0)
                bottomBar
            }
            if controller.showsContext { contextCard }
            if settings.warmth > 0 { WarmthOverlay(warmth: settings.warmth).ignoresSafeArea() }
            if settings.dimming > 0 {
                Color.black.opacity(settings.dimming).ignoresSafeArea()
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { controller.togglePause() }
        .onLongPressGesture(minimumDuration: 0.35, maximumDistance: 24) {
            controller.showContext(true)
        } onPressingChanged: { pressing in
            if !pressing { controller.showContext(false) }
        }
        .simultaneousGesture(
            DragGesture(minimumDistance: 30).onEnded { value in
                let dx = value.translation.width
                guard abs(dx) > abs(value.translation.height), abs(dx) > 40 else { return }
                // Как листание: палец влево — вперёд.
                Task { await controller.stepPhrase(forward: dx < 0) }
            }
        )
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onKeyPress(.space) {
            controller.togglePause()
            return .handled
        }
        .onKeyPress(.leftArrow) {
            Task { await controller.stepPhrase(forward: false) }
            return .handled
        }
        .onKeyPress(.rightArrow) {
            Task { await controller.stepPhrase(forward: true) }
            return .handled
        }
        .onKeyPress(.upArrow) {
            controller.adjustSpeed(faster: true)
            return .handled
        }
        .onKeyPress(.downArrow) {
            controller.adjustSpeed(faster: false)
            return .handled
        }
        .onKeyPress(characters: CharacterSet(charactersIn: "+=-_−")) { press in
            controller.adjustSpeed(faster: press.characters == "+" || press.characters == "=")
            return .handled
        }
        .onKeyPress(.escape) {
            onClose()
            return .handled
        }
        .onAppear { focused = true }
        .preferredColorScheme(theme.isDarkContent ? .dark : .light)
    }

    // MARK: - Слово

    @ViewBuilder
    private var stage: some View {
        ZStack {
            guides
            if controller.state == .loading {
                ProgressView()
            } else if let frame = controller.frame {
                switch frame.kind {
                case .word:
                    word(frame)
                case .heading:
                    Text(frame.text)
                        .font(.custom(settings.fontFamily, size: wordSize * 0.8).weight(.semibold))
                        .foregroundStyle(foreground)
                        .multilineTextAlignment(.center)
                        .lineLimit(3)
                        .minimumScaleFactor(0.5)
                        .padding(.horizontal, 28)
                        .background(background)
                case .skipped(let kind):
                    Label(kind.title, systemImage: kind.symbol)
                        .font(.callout.weight(.medium))
                        .foregroundStyle(foreground.opacity(0.7))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(foreground.opacity(0.08), in: Capsule())
                        .background(background, in: Capsule())
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(controller.frame.map(accessibilityText) ?? "")
        .accessibilityAddTraits(.updatesFrequently)
    }

    /// Две тонкие линии над и под словом с засечкой на вертикали опорной буквы.
    private var guides: some View {
        Canvas { context, size in
            let x = size.width * Self.focusLine
            let color = foreground.opacity(0.18)
            for y in [size.height * 0.18, size.height * 0.82] {
                var line = Path()
                line.move(to: CGPoint(x: 24, y: y))
                line.addLine(to: CGPoint(x: size.width - 24, y: y))
                context.stroke(line, with: .color(color), lineWidth: 1)
                var tick = Path()
                let toward = y < size.height / 2 ? CGFloat(1) : -1
                tick.move(to: CGPoint(x: x, y: y))
                tick.addLine(to: CGPoint(x: x, y: y + toward * size.height * 0.1))
                context.stroke(tick, with: .color(accent.opacity(0.5)), lineWidth: 1.5)
            }
        }
        .accessibilityHidden(true)
    }

    /// Слово тремя кусками: до опорной буквы, она сама, после. Буква — серединой на
    /// вертикали; слово, которое не влезает по ту или другую сторону, ужимается.
    private func word(_ frame: RapidFrame) -> some View {
        let parts = frame.parts
        let family = settings.fontFamily
        let base = wordSize
        let foreground = foreground
        let accent = accent
        return Canvas { context, size in
            func resolve(_ size: CGFloat) -> [GraphicsContext.ResolvedText] {
                let font = Font.custom(family, size: size)
                return [
                    context.resolve(Text(parts.before).font(font).foregroundStyle(foreground)),
                    context.resolve(Text(parts.focus).font(font).foregroundStyle(accent)),
                    context.resolve(Text(parts.after).font(font).foregroundStyle(foreground)),
                ]
            }
            let unbounded = CGSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
            var texts = resolve(base)
            var widths = texts.map { $0.measure(in: unbounded).width }
            let x = size.width * Self.focusLine
            let margin: CGFloat = 16
            let left = (x - margin) / max(widths[0] + widths[1] / 2, 1)
            let right = (size.width - margin - x) / max(widths[2] + widths[1] / 2, 1)
            let scale = min(1, left, right)
            if scale < 1 {
                texts = resolve(base * scale)
                widths = texts.map { $0.measure(in: unbounded).width }
            }
            let y = size.height / 2
            let start = x - widths[1] / 2
            context.draw(texts[0], at: CGPoint(x: start - widths[0], y: y), anchor: .leading)
            context.draw(texts[1], at: CGPoint(x: start, y: y), anchor: .leading)
            context.draw(texts[2], at: CGPoint(x: start + widths[1], y: y), anchor: .leading)
        }
    }

    private func accessibilityText(_ frame: RapidFrame) -> String {
        switch frame.kind {
        case .word, .heading: frame.text
        case .skipped(let kind): kind.title
        }
    }

    // MARK: - Панели

    private var topBar: some View {
        HStack(spacing: 12) {
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 15, weight: .semibold))
                    .frame(width: 34, height: 34)
                    .background(.thinMaterial, in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Выйти из быстрого чтения")
            .help("Выйти из быстрого чтения (Esc)")
            Text(controller.chapterTitle)
                .font(.subheadline)
                .foregroundStyle(foreground.opacity(0.6))
                .lineLimit(1)
                .frame(maxWidth: .infinity)
            // Противовес кнопке слева: заголовок — по центру.
            Color.clear.frame(width: 34, height: 34)
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
    }

    private var bottomBar: some View {
        VStack(spacing: 14) {
            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Capsule().fill(foreground.opacity(0.1))
                    Capsule().fill(foreground.opacity(0.35))
                        .frame(width: proxy.size.width * controller.progress)
                }
            }
            .frame(height: 2)
            .accessibilityHidden(true)

            HStack(spacing: 14) {
                Button { controller.togglePause() } label: {
                    Image(systemName: controller.state == .running ? "pause.fill" : "play.fill")
                        .font(.system(size: 18, weight: .semibold))
                        .frame(width: 44, height: 44)
                        .background(.thinMaterial, in: Circle())
                }
                .buttonStyle(.plain)
                .disabled(controller.reachedEnd || controller.state == .loading)
                .accessibilityLabel(controller.state == .running ? String(localized: "Пауза") : String(localized: "Продолжить"))
                .help(controller.state == .running ? String(localized: "Пауза (пробел)") : String(localized: "Продолжить (пробел)"))

                Button { controller.adjustSpeed(faster: false) } label: { Image(systemName: "tortoise") }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Медленнее")
                    .help("Медленнее (−)")
                Slider(
                    value: Binding(
                        get: { Double(controller.wordsPerMinute) },
                        set: { controller.setSpeed(Int(($0 / 10).rounded()) * 10) }
                    ),
                    in: Double(RapidTiming.wordsPerMinuteRange.lowerBound)...Double(RapidTiming.wordsPerMinuteRange.upperBound)
                )
                .accessibilityLabel("Темп")
                .accessibilityValue(String(localized: "\(controller.wordsPerMinute) слов в минуту"))
                Button { controller.adjustSpeed(faster: true) } label: { Image(systemName: "hare") }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Быстрее")
                    .help("Быстрее (+)")
                Text(String(localized: "\(controller.wordsPerMinute) сл/мин"))
                    .font(.footnote.monospacedDigit())
                    .foregroundStyle(foreground.opacity(0.7))
                    .frame(minWidth: 72, alignment: .trailing)
                    .accessibilityHidden(true)
            }
            .foregroundStyle(foreground)
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 16)
        .frame(maxWidth: 640)
    }

    /// Подсказка под словом: на паузе — как управлять, в конце — что книга кончилась.
    private var statusLine: String {
        if controller.reachedEnd { return String(localized: "Конец книги") }
        guard controller.state == .paused, !controller.showsContext else {
            if controller.state == .running, controller.paceFromStats, controller.progress < 0.02 {
                return String(localized: "Темп — по вашей статистике чтения")
            }
            return ""
        }
        #if os(macOS)
        return String(localized: "Пробел — дальше · ← → — по фразам · + − — темп · Esc — выход")
        #else
        return String(localized: "Тап — дальше · свайп — по фразам · удержание — весь абзац")
        #endif
    }

    /// Удержание: абзац с текущим словом, слово подсвечено.
    @ViewBuilder
    private var contextCard: some View {
        if let context = controller.context {
            ScrollView {
                Text(highlighted(context.text, range: context.range))
                    .font(.custom(settings.fontFamily, size: CGFloat(settings.fontSize)))
                    .foregroundStyle(foreground)
                    .lineSpacing(CGFloat(settings.fontSize * (settings.lineHeightMultiple - 1)))
                    .padding(20)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxWidth: 640, maxHeight: 420)
            .fixedSize(horizontal: false, vertical: true)
            .background(background, in: RoundedRectangle(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(foreground.opacity(0.12)))
            .shadow(color: .black.opacity(0.15), radius: 18, y: 6)
            .padding(20)
            .allowsHitTesting(false)
            .accessibilityLabel(context.text)
        }
    }

    private func highlighted(_ text: String, range: NSRange) -> AttributedString {
        var result = AttributedString(text)
        guard let swiftRange = Range(range, in: text),
              let lower = AttributedString.Index(swiftRange.lowerBound, within: result),
              let upper = AttributedString.Index(swiftRange.upperBound, within: result) else { return result }
        result[lower..<upper].backgroundColor = Color(cgColor: theme.searchHighlight)
        result[lower..<upper].foregroundColor = foreground
        return result
    }
}

extension RapidSkip {
    /// Что пропущено — на плашке.
    public var title: String {
        switch self {
        case .footnote: String(localized: "Сноска")
        case .image: String(localized: "Картинка")
        case .table: String(localized: "Таблица")
        case .formula: String(localized: "Формула")
        }
    }

    public var symbol: String {
        switch self {
        case .footnote: "asterisk"
        case .image: "photo"
        case .table: "tablecells"
        case .formula: "function"
        }
    }
}
