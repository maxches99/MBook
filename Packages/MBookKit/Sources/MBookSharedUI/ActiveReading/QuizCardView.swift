import MBookLibrary
import MBookReader
import SwiftUI

/// Плашка «Проверь себя» внизу страницы (ADR-110): глава дочитана, вопросы готовы.
/// Сама не раскрывается — чтение не прерывается; «Не сейчас» убирает её.
struct QuizPromptBanner: View {
    let title: String
    let count: Int
    let onStart: () -> Void
    let onLater: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "checkmark.bubble")
                .font(.title3)
                .foregroundStyle(.tint)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("Проверь себя")
                    .font(.subheadline.weight(.semibold))
                Text("«\(title)» · вопросов: \(count)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer(minLength: 4)
            Button("Начать", action: onStart)
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            Button(action: onLater) {
                Image(systemName: "xmark")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Не сейчас")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: 520)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .shadow(color: .black.opacity(0.12), radius: 10, y: 3)
        .padding(.horizontal, 16)
        .padding(.bottom, 56)
        .frame(maxHeight: .infinity, alignment: .bottom)
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }
}

/// Карточка с вопросами: по одному, ответ текстом или голосом, оценка модели с
/// объяснением, «Показать в тексте». Тот же вид — для повторения.
struct QuizCardView: View {
    let controller: ActiveReadingController
    let card: ActiveReadingController.Card
    let onShow: (TextAnchor) -> Void

    @State private var index = 0
    @State private var answers: [String: String] = [:]
    @State private var voiceUsed: Set<String> = []
    /// Сколько попыток было у вопроса, когда карточку открыли: так видно, что на
    /// него ответили именно сейчас (при повторении у вопроса уже есть попытки).
    @State private var startCounts: [String: Int]?
    /// Вопросы карточки — на момент открытия: при повторении отвеченный вопрос
    /// уходит со сроком вперёд, но его итог должен остаться на экране.
    @State private var ids: [String]?
    @State private var voice = VoiceAnswerRecorder()
    @FocusState private var focused: Bool

    private var records: [QuizRecord] {
        guard let ids else { return controller.records(for: card) }
        return ids.compactMap(controller.state.record)
    }
    private var isReview: Bool { card.reviewIDs != nil }

    var body: some View {
        ZStack {
            Color.black.opacity(0.2)
                .ignoresSafeArea()
                .onTapGesture { focused = false }
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 0) {
                header
                    .padding([.horizontal, .top], 20)
                    .padding(.bottom, 10)
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if index < records.count {
                            question(records[index])
                        } else {
                            summary
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.bottom, 20)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .scrollBounceBehavior(.basedOnSize)
            }
            .frame(maxWidth: 560)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .shadow(color: .black.opacity(0.18), radius: 20, y: 6)
            .padding(.horizontal, 16)
            .padding(.vertical, 40)
            .accessibilityAddTraits(.isModal)
        }
        .transition(.opacity)
        .onAppear {
            if startCounts == nil {
                let all = controller.records(for: card)
                ids = (isReview ? all.filter { $0.card?.isDue(on: Date()) ?? false } : all).map(\.id)
                startCounts = Dictionary(records.map { ($0.id, $0.attempts.count) }, uniquingKeysWith: { a, _ in a })
                // Глава: начать с первого неотвеченного.
                if !isReview, let first = records.firstIndex(where: \.isOpen) { index = first }
            }
        }
        .onDisappear { voice.cancel() }
        #if os(macOS)
        .onExitCommand(perform: close)
        #endif
    }

    // MARK: - Шапка

    private var header: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 4) {
                Text(isReview ? String(localized: "Повторение") : String(localized: "Проверь себя"))
                    .font(.title3.weight(.semibold))
                Group {
                    if isReview {
                        Text("Вопросы, которые в прошлый раз не дались")
                    } else {
                        Text(controller.state.chapter(card.spine)?.title ?? controller.title(card.spine))
                    }
                }
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(2)
                if index < records.count, records.count > 1 {
                    Text("Вопрос \(index + 1) из \(records.count)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 8)
            Button(action: close) {
                Image(systemName: "xmark")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Закрыть")
        }
    }

    // MARK: - Вопрос

    @ViewBuilder
    private func question(_ record: QuizRecord) -> some View {
        Text(record.question.kind.title.uppercased())
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.tint)
        Text(record.question.text)
            .font(.headline)
            .fixedSize(horizontal: false, vertical: true)

        if let attempt = answeredHere(record) {
            result(record, attempt)
        } else if let pending = controller.selfGrade[record.id] {
            selfGrade(record, answer: pending.answer)
        } else if controller.grading.contains(record.id) {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Проверяю ответ…").font(.callout).foregroundStyle(.secondary)
            }
        } else {
            if isReview {
                DisclosureGroup("Перечитать абзац") {
                    sourceText(record.question.source)
                }
                .font(.callout)
            }
            answerField(record)
        }
    }

    private func answeredHere(_ record: QuizRecord) -> QuizAttempt? {
        guard let start = startCounts?[record.id], record.attempts.count > start else { return nil }
        return record.attempts.last
    }

    private func answerField(_ record: QuizRecord) -> some View {
        let binding = Binding(
            get: { voice.isListening ? voice.text : (answers[record.id] ?? "") },
            set: { answers[record.id] = $0 }
        )
        let text = (answers[record.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .bottom, spacing: 8) {
                TextField("Ваш ответ", text: binding, axis: .vertical)
                    .lineLimit(2...6)
                    .textFieldStyle(.roundedBorder)
                    .focused($focused)
                    .disabled(voice.isListening)
                Button {
                    Task { await toggleVoice(record) }
                } label: {
                    Image(systemName: voice.isListening ? "stop.circle.fill" : "mic")
                        .font(.title3)
                        .symbolEffect(.pulse, isActive: voice.isListening)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(voice.isListening ? String(localized: "Остановить диктовку") : String(localized: "Ответить голосом"))
                .disabled(voice.phase == .preparing)
            }
            switch voice.phase {
            case .preparing:
                Text("Готовлю распознавание речи…").font(.caption).foregroundStyle(.secondary)
            case .listening:
                Text("Слушаю — говорите ответ. Речь распознаётся на устройстве.").font(.caption).foregroundStyle(.secondary)
            case .failed(let message):
                Text(message).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            case .idle:
                EmptyView()
            }
            HStack {
                Button("Пропустить") {
                    if !isReview { controller.skip(record.id) }
                    advance()
                }
                .buttonStyle(.borderless)
                Spacer()
                Button("Проверить") {
                    focused = false
                    controller.submit(record.id, answer: text, byVoice: voiceUsed.contains(record.id))
                }
                .buttonStyle(.borderedProminent)
                .disabled(text.isEmpty || voice.isListening)
                .keyboardShortcut(.defaultAction)
            }
        }
    }

    private func toggleVoice(_ record: QuizRecord) async {
        if voice.isListening {
            let heard = await voice.stop()
            if !heard.isEmpty {
                let typed = answers[record.id]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                answers[record.id] = typed.isEmpty ? heard : typed + " " + heard
                voiceUsed.insert(record.id)
            }
        } else {
            focused = false
            await voice.start(language: controller.state.language)
        }
    }

    private func result(_ record: QuizRecord, _ attempt: QuizAttempt) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(attempt.answer)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Label(attempt.verdict.title, systemImage: attempt.verdict.symbol)
                .font(.callout.weight(.semibold))
                .foregroundStyle(attempt.verdict.color)
            if !attempt.explanation.isEmpty {
                Text(attempt.explanation)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if attempt.verdict != .correct {
                VStack(alignment: .leading, spacing: 4) {
                    Text("По тексту").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    Text(record.question.answer).font(.callout).fixedSize(horizontal: false, vertical: true)
                }
                if isReview { sourceText(record.question.source) }
                Text(record.card.map { _ in String(localized: "Вопрос вернётся на повторение — сначала завтра.") } ?? "")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if isReview, let due = record.card?.due {
                Text("Следующее повторение — \(due.formatted(date: .abbreviated, time: .omitted)).")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            HStack {
                Button {
                    onShow(record.question.anchor)
                } label: {
                    Label("Показать в тексте", systemImage: "text.magnifyingglass")
                }
                .buttonStyle(.bordered)
                Spacer()
                Button(index + 1 < records.count ? String(localized: "Дальше") : String(localized: "Готово"), action: advance)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
    }

    private func selfGrade(_ record: QuizRecord, answer: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(answer).font(.callout).foregroundStyle(.secondary)
            Text(controller.availability.isAvailable
                 ? String(localized: "Модель не смогла оценить ответ. Сравните сами:")
                 : String(localized: "Модели на устройстве нет — сравните ответ с текстом сами:"))
                .font(.caption)
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 4) {
                Text("По тексту").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                Text(record.question.answer).font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            sourceText(record.question.source)
            HStack {
                ForEach(QuizVerdict.allCases, id: \.self) { verdict in
                    Button(verdict.title) { controller.gradeSelf(record.id, verdict: verdict) }
                        .buttonStyle(.bordered)
                        .tint(verdict.color)
                }
            }
        }
    }

    private func sourceText(_ text: String) -> some View {
        Text(text)
            .font(.system(.callout, design: .serif))
            .foregroundStyle(.primary.opacity(0.85))
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: - Итог

    private var summary: some View {
        let answered = records.compactMap(answeredHere)
        let correct = answered.filter { $0.verdict == .correct }.count
        let missed = answered.count - correct
        return VStack(alignment: .leading, spacing: 10) {
            if answered.isEmpty {
                Text("Вопросы пропущены. К ним можно вернуться из «Активного чтения».")
                    .font(.callout)
            } else {
                Text("Верно \(correct) из \(answered.count)")
                    .font(.headline)
                if missed > 0 {
                    Text("Неусвоенное вернётся на повторение: завтра, потом через неделю — с абзацем, где был ответ.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            HStack {
                Spacer()
                Button("Готово", action: close)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
    }

    private func advance() {
        voice.cancel()
        withAnimation(.easeOut(duration: 0.15)) { index += 1 }
    }

    private func close() {
        voice.cancel()
        withAnimation(.easeOut(duration: 0.18)) { controller.closeCard() }
    }
}

extension QuizVerdict {
    var symbol: String {
        switch self {
        case .correct: "checkmark.circle.fill"
        case .partial: "circle.lefthalf.filled"
        case .wrong: "xmark.circle.fill"
        }
    }

    var color: Color {
        switch self {
        case .correct: .green
        case .partial: .orange
        case .wrong: .red
        }
    }
}
