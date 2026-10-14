import MBookLibrary
import MBookReader
import MBookTypeset
import SwiftUI

/// Экран калибровки (ADR-106): вступление → отрывки с вопросами → итог.
/// На iPhone и iPad — на весь экран (строка той же длины, что в книге), на Mac — лист.
struct CalibrationView: View {
    let settings: ReaderSettings
    /// Применить набор к настройкам этого устройства.
    let apply: (TypographySet) -> Void
    @State private var controller: CalibrationController
    @State private var source: CalibrationSource
    @State private var book: BookRecord?
    @State private var applied = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    private let store = LibraryStore()

    init(context: TypographyContext, settings: ReaderSettings, apply: @escaping (TypographySet) -> Void) {
        self.settings = settings
        self.apply = apply
        _controller = State(initialValue: CalibrationController(context: context))
        _source = State(initialValue: .builtIn(CalibrationLibrary.defaultLanguage(preferred: Locale.preferredLanguages)))
    }

    /// Тема страницы: ночью — ночная, днём — дневная.
    private var theme: ReaderTheme {
        controller.context == .night ? settings.nightTheme : settings.theme
    }

    var body: some View {
        NavigationStack {
            content
                .navigationTitle("Подбор вёрстки")
                .inlineNavigationTitle()
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Закрыть") {
                            if case .reading = controller.phase { controller.interrupt() }
                            dismiss()
                        }
                    }
                }
        }
        .task { book = await CalibrationSources.currentBook(store: store) }
        .onChange(of: scenePhase) { _, phase in
            // Ушли из приложения посреди отрывка — время уже не чтения.
            if phase != .active, case .reading = controller.phase { controller.interrupt() }
        }
    }

    @ViewBuilder private var content: some View {
        switch controller.phase {
        case .intro: intro
        case .preparing: ProgressView("Готовим отрывки…").frame(maxWidth: .infinity, maxHeight: .infinity)
        case .reading(let passage, let step): reading(passage, step)
        case .questions(let passage, _, _): questions(passage)
        case .paused: paused
        case .result(let result): resultView(result)
        }
    }

    // MARK: - Вступление

    private var intro: some View {
        Form {
            Section {
                Label(controller.context.title, systemImage: controller.context.symbol).font(.headline)
                Text("Покажем короткие отрывки в разной вёрстке — кегль, интерлиньяж, поля, гарнитура — и замерим, как быстро вы читаете. После отрывка — пара вопросов на понимание и оценка «удобно ли». Подбор идёт шагами от ваших нынешних настроек, а не перебором: 5–8 минут. Можно прервать и продолжить позже.")
                    .foregroundStyle(.secondary)
                if controller.context == .night {
                    Text("Ночной набор лучше подбирать вечером: страница — в ночной теме.")
                        .foregroundStyle(.secondary)
                }
            }
            Section("Тексты") {
                Picker("Отрывки", selection: $source) {
                    Text(CalibrationSource.builtIn("ru").title).tag(CalibrationSource.builtIn("ru"))
                    Text(CalibrationSource.builtIn("en").title).tag(CalibrationSource.builtIn("en"))
                    if let book {
                        Text(CalibrationSource.book(book.id, title: book.title).title)
                            .tag(CalibrationSource.book(book.id, title: book.title))
                    }
                }
                if case .book = source {
                    Text("Отрывки — следующие страницы книги с места чтения. Вопросы к ним пишет модель на устройстве; если её нет — только темп и удобство.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            if let error = controller.error {
                Section { Text(error).foregroundStyle(.red) }
            }
            Section {
                if controller.hasSavedSession {
                    Button("Продолжить начатую") { controller.resume() }
                    Button("Начать заново", role: .destructive) {
                        controller.discard()
                        Task { await controller.begin(settings: settings, source: source, store: store) }
                    }
                } else {
                    Button("Начать") { Task { await controller.begin(settings: settings, source: source, store: store) } }
                }
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - Отрывок

    private func reading(_ passage: CalibrationPassage, _ step: CalibrationPlanner.Step) -> some View {
        let session = controller.session
        let set = session?.grid.set(for: step.variant) ?? TypographySet(settings)
        return VStack(spacing: 0) {
            progressBar(step.isWarmup ? String(localized: "Разминка") : nil)
            CalibrationPassageView(text: passage.text, language: passage.language, set: set, settings: settings, theme: theme)
                .id(passage.id)
            HStack {
                Button("Пауза", systemImage: "pause") { controller.interrupt() }
                Spacer()
                Text(passage.source).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                Button("Прочитал") { controller.doneReading() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.return, modifiers: [])
            }
            .padding()
        }
    }

    private func progressBar(_ note: String?) -> some View {
        let progress = controller.progress
        return HStack {
            Text("Отрывок \(progress.done + 1)")
            if let note { Text(note).foregroundStyle(.secondary) }
            Spacer()
            if progress.minutes > 0 { Text("осталось ~\(progress.minutes) мин").foregroundStyle(.secondary) }
        }
        .font(.footnote)
        .padding(.horizontal)
        .padding(.vertical, 8)
    }

    // MARK: - Вопросы

    private func questions(_ passage: CalibrationPassage) -> some View {
        Form {
            ForEach(Array(passage.questions.enumerated()), id: \.offset) { index, question in
                Section(question.text) {
                    Picker(question.text, selection: Binding(
                        get: { controller.choices[index] ?? -1 },
                        set: { controller.choices[index] = $0 }
                    )) {
                        ForEach(Array(question.options.enumerated()), id: \.offset) { option, text in
                            Text(text).tag(option)
                        }
                        Text("Не помню").tag(question.options.count)
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                }
            }
            Section("Читать было удобно?") {
                HStack {
                    ForEach(CalibrationComfort.allCases, id: \.self) { value in
                        Button {
                            controller.comfort = value
                        } label: {
                            Label(value.title, systemImage: value.symbol).frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .tint(controller.comfort == value ? .accentColor : .secondary)
                    }
                }
            }
            Section {
                Button("Дальше") { controller.submit() }
                    .disabled(controller.comfort == nil || passage.questions.indices.contains { controller.choices[$0] == nil })
                    .keyboardShortcut(.return, modifiers: [])
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - Пауза

    private var paused: some View {
        VStack(spacing: 16) {
            Image(systemName: "pause.circle").font(.system(size: 48)).foregroundStyle(.secondary)
            Text("Пауза").font(.title2.weight(.semibold))
            Text("Прерванный отрывок не учитывается — этот вариант покажется ещё раз с другим текстом.")
                .multilineTextAlignment(.center).foregroundStyle(.secondary)
            Button("Продолжить") { controller.continueAfterPause() }.buttonStyle(.borderedProminent)
            Button("Закончить сейчас") { controller.finishEarly() }
            Button("Продолжить позже") { dismiss() }
        }
        .padding()
        .frame(maxWidth: 420)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Итог

    private func resultView(_ result: CalibrationResult) -> some View {
        let report = result.report
        return Form {
            Section {
                Text(report.headline).font(.headline)
                ForEach(report.details, id: \.self) { Text($0) }
                Text(report.footnote).font(.footnote).foregroundStyle(.secondary)
            }
            Section("Ваш набор") {
                LabeledContent("Было", value: report.start.summary)
                LabeledContent("Стало", value: report.result.summary)
            }
            Section {
                CalibrationPassageView(
                    text: CalibrationLibrary.passages(language: "ru").first?.text ?? "",
                    language: "ru", set: report.result, settings: settings, theme: theme
                )
                .frame(height: 220)
                .listRowInsets(EdgeInsets())
            }
            Section {
                if applied {
                    Label("Применено", systemImage: "checkmark.circle").foregroundStyle(.green)
                } else if !report.isUnchanged || controller.context == .night {
                    Button(controller.context == .night ? String(localized: "Включать ночью") : String(localized: "Применить")) {
                        adopt(result)
                    }
                    .buttonStyle(.borderedProminent)
                }
                if controller.context == .night, settings.autoTheme == .off {
                    Text("Ночной набор работает вместе с автосменой темы: включите её в оформлении.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Button("Готово") { dismiss() }
            }
        }
        .formStyle(.grouped)
    }

    private func adopt(_ result: CalibrationResult) {
        TypographyCalibration.shared.adopt(result.report.result, for: controller.context, result: result.id)
        if controller.context != .night {
            apply(result.report.result)
            CalibrationPresets.save(result.report.result, context: controller.context, base: settings)
        }
        TypographyCalibration.shared.note(settings.applying(result.report.result))
        applied = true
    }
}

/// Набор попадает в профиль пресетом «Мой набор · iPhone» (ADR-074): так он есть и на
/// других устройствах, а применить его можно одним касанием.
enum CalibrationPresets {
    static func name(for context: TypographyContext) -> String {
        String(localized: "Мой набор · \(context.title)")
    }

    static func save(_ set: TypographySet, context: TypographyContext, base: ReaderSettings) {
        let name = name(for: context)
        Task {
            let existing = await ReaderPresetStore.shared.presets().first { $0.name == name }
            let preset = ReaderPreset(id: existing?.id ?? UUID(), name: name, settings: base.applying(set))
            try? await ReaderPresetStore.shared.save(preset)
        }
    }
}
