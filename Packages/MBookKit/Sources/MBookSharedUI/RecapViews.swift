import MBookReader
import SwiftUI

/// «Что было раньше»: пересказ прочитанного, коротко или подробно, или одной главы.
/// Модель на устройстве; только до текущей страницы.
public struct RecapSheet: View {
    let controller: RecapController
    /// Начать сразу — пришли с карточки «Вы не открывали книгу…» (ADR-089).
    let autoStart: Bool
    let onAsk: (() -> Void)?
    @State private var mode: RecapMode
    @Environment(\.dismiss) private var dismiss

    /// `mode` — с какой подробности начать: с карточки после перерыва — «Подробно».
    public init(controller: RecapController, autoStart: Bool = false, mode: RecapMode = .brief, onAsk: (() -> Void)? = nil) {
        self.controller = controller
        self.autoStart = autoStart
        self.onAsk = onAsk
        _mode = State(initialValue: mode)
    }

    public var body: some View {
        NavigationStack {
            Group {
                if controller.availability.isAvailable {
                    content
                } else {
                    RecapUnavailableView(controller: controller)
                }
            }
            .navigationTitle("Что было раньше")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Готово") {
                        controller.cancel()
                        dismiss()
                    }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 480, idealWidth: 560, minHeight: 480, idealHeight: 620)
        #endif
        .task {
            await controller.refresh()
            await controller.loadChapters()
            if autoStart, controller.availability.isAvailable, !controller.isWorking, controller.text.isEmpty {
                controller.recap(mode: mode)
            }
        }
    }

    private var content: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                controls
                status
                if !controller.text.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(controller.subject).font(.headline)
                        Text(controller.text)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                RecapFootnote(controller: controller)
            }
            .padding()
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("Подробность", selection: $mode) {
                Text("Коротко").tag(RecapMode.brief)
                Text("Подробно").tag(RecapMode.detailed)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            HStack {
                Button {
                    controller.recap(mode: mode)
                } label: {
                    Label("Напомнить", systemImage: "clock.arrow.circlepath")
                }
                .buttonStyle(.borderedProminent)
                .disabled(controller.isWorking)
                Menu {
                    ForEach(controller.readChapters) { item in
                        Button(item.title) { controller.recapChapter(item) }
                    }
                } label: {
                    Label("О главе…", systemImage: "list.bullet")
                }
                .disabled(controller.isWorking || controller.readChapters.isEmpty)
                .fixedSize()
                Spacer()
                if let onAsk {
                    Button(action: onAsk) {
                        Label("Спросить", systemImage: "questionmark.bubble")
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var status: some View {
        switch controller.phase {
        case .working:
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text(controller.stageText).font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button("Отменить", role: .cancel) { controller.cancel() }
            }
        case .failed(let message):
            Label(message, systemImage: "exclamationmark.triangle")
                .font(.callout)
                .foregroundStyle(.secondary)
        case .idle where controller.text.isEmpty:
            Text("Пересказ всего, что вы прочитали до этой страницы, — без единого слова о том, что дальше. В первый раз модель читает книгу по главам, это может занять несколько минут; дальше — быстро.")
                .font(.callout)
                .foregroundStyle(.secondary)
        default:
            EmptyView()
        }
    }
}

/// Вопрос по книге: переписка, ответы — только по прочитанному.
public struct BookQuestionsView: View {
    let controller: RecapController
    let autoSend: Bool
    @State private var draft: String
    @FocusState private var focused: Bool
    @Environment(\.dismiss) private var dismiss

    /// `question` — готовый вопрос из меню выделения; `autoSend` — задать сразу.
    public init(controller: RecapController, question: String = "", autoSend: Bool = false) {
        self.controller = controller
        self.autoSend = autoSend
        _draft = State(initialValue: question)
    }

    public var body: some View {
        NavigationStack {
            Group {
                if controller.availability.isAvailable {
                    chat
                } else {
                    RecapUnavailableView(controller: controller)
                }
            }
            .navigationTitle("Вопрос по книге")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Готово") { dismiss() }
                }
                if !controller.messages.isEmpty {
                    ToolbarItem(placement: .automatic) {
                        Button("Очистить", systemImage: "trash") { controller.clearMessages() }
                            .disabled(controller.isAnswering)
                    }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 480, idealWidth: 560, minHeight: 480, idealHeight: 620)
        #endif
        .task {
            await controller.refresh()
            if autoSend, controller.availability.isAvailable, !draft.isEmpty {
                send()
            } else {
                focused = true
            }
        }
    }

    private var chat: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 14) {
                        if controller.messages.isEmpty {
                            Text("Спросите о героях и событиях: «Кто такой …?», «Почему …?». Ответ — только по тексту до этой страницы; чего там нет, модель так и скажет.")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                        ForEach(controller.messages) { message in
                            bubble(message).id(message.id)
                        }
                        RecapFootnote(controller: controller)
                    }
                    .padding()
                }
                .onChange(of: controller.messages.last?.answer) {
                    if let last = controller.messages.last { proxy.scrollTo(last.id, anchor: .bottom) }
                }
            }
            Divider()
            HStack(spacing: 8) {
                TextField("Ваш вопрос", text: $draft, axis: .vertical)
                    .lineLimit(1...4)
                    .textFieldStyle(.roundedBorder)
                    .focused($focused)
                    .onSubmit(send)
                    .submitLabel(.send)
                if controller.isAnswering {
                    Button { controller.stopAnswer() } label: { Image(systemName: "stop.circle.fill").font(.title2) }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Остановить")
                } else {
                    Button(action: send) { Image(systemName: "arrow.up.circle.fill").font(.title2) }
                        .buttonStyle(.plain)
                        .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .accessibilityLabel("Спросить")
                }
            }
            .padding(12)
        }
    }

    private func bubble(_ message: RecapController.Message) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Spacer(minLength: 40)
                Text(message.question)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Color.accentColor.opacity(0.15), in: RoundedRectangle(cornerRadius: 12))
                    .textSelection(.enabled)
            }
            Group {
                if message.answer.isEmpty, !message.isDone {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(controller.answerStage == .writing ? "Отвечаю…" : "Ищу в прочитанном…")
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Text(message.answer)
                        .foregroundStyle(message.isError ? .secondary : .primary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.trailing, 40)
        }
    }

    private func send() {
        let question = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty, !controller.isAnswering else { return }
        draft = ""
        controller.ask(question)
    }
}

/// Мелкая приписка: откуда ответ и на каком языке.
struct RecapFootnote: View {
    let controller: RecapController

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Только по прочитанному — до этой страницы. Отвечает модель Apple Intelligence на устройстве; она может ошибаться.")
            if let language = controller.answerLanguage {
                Text("Ответ — на языке: \(RecapLanguages.displayName(language)). Язык интерфейса модель пока не поддерживает.")
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }
}

/// Почему не работает — и что сделать.
struct RecapUnavailableView: View {
    let controller: RecapController

    var body: some View {
        ContentUnavailableView {
            Label("Недоступно", systemImage: "sparkles")
        } description: {
            Text(controller.availability.message)
        } actions: {
            Button("Проверить снова") { Task { await controller.refresh() } }
        }
    }
}
