import MBookReader
import MBookTypeset
import SwiftUI
#if canImport(Translation)
// Сессия перевода не Sendable, а живёт в замыкании `translationTask` на главном
// акторе; сама сессия переводит в своей очереди — так её и задумал Apple.
@preconcurrency import Translation
#endif

// MARK: - Чтение по методу Франка (ADR-050)

/// Хост системного переводчика для перевода под абзацем. `TranslationSession`
/// живёт только внутри `translationTask`, поэтому переводит вид: забирает работы
/// из очереди контроллера и отвечает на них. Вешается на экран читалки.
public struct InterlinearTranslationHost: ViewModifier {
    let controller: InterlinearController

    public init(controller: InterlinearController) {
        self.controller = controller
    }

    public func body(content: Content) -> some View {
        #if canImport(Translation)
        if #available(iOS 18.0, macOS 15.0, *) {
            content.modifier(SessionHost(broker: controller.broker))
        } else {
            content
        }
        #else
        content
        #endif
    }
}

/// Тот же хост для любой очереди переводов — у перевода комиксов (ADR-091) своя очередь.
public struct TranslationSessionHost: ViewModifier {
    let broker: InterlinearBroker

    public init(broker: InterlinearBroker) {
        self.broker = broker
    }

    public func body(content: Content) -> some View {
        #if canImport(Translation)
        if #available(iOS 18.0, macOS 15.0, *) {
            content.modifier(SessionHost(broker: broker))
        } else {
            content
        }
        #else
        content
        #endif
    }
}

#if canImport(Translation)
@available(iOS 18.0, macOS 15.0, *)
private struct SessionHost: ViewModifier {
    let broker: InterlinearBroker
    @State private var configuration: TranslationSession.Configuration?

    func body(content: Content) -> some View {
        content
            .translationTask(configuration) { session in
                await drain(session)
            }
            .onChange(of: broker.demand, initial: true) { restart() }
            .onAppear { broker.attach() }
            .onDisappear { broker.detach() }
    }

    /// Новая работа: та же пара языков — перезапустить сессию (если стоит), другая —
    /// новая конфигурация.
    private func restart() {
        guard let pair = broker.pair else { return }
        let source = pair.source.map { Locale.Language(identifier: $0) }
        let target = Locale.Language(identifier: pair.target)
        if var current = configuration, current.source == source, current.target == target {
            guard !broker.isDraining else { return }
            current.invalidate()
            configuration = current
        } else {
            // Другая пара языков, пока сессия занята: перенастроим после неё —
            // смена конфигурации оборвала бы идущий перевод (`drainFinished`).
            guard !broker.isDraining else { return }
            configuration = TranslationSession.Configuration(source: source, target: target)
        }
    }

    /// Переводить, пока есть работы этой пары. Языки не скачаны — система сама
    /// покажет запрос на загрузку при первом переводе (или по «Скачать языки»).
    @MainActor
    private func drain(_ session: TranslationSession) async {
        guard let pair = broker.pair else { return }
        broker.isDraining = true
        defer {
            broker.isDraining = false
            broker.drainFinished()
        }
        if broker.takePreparation() {
            try? await session.prepareTranslation()
        }
        while let job = broker.takeJob(for: pair) {
            let texts = job.texts
            do {
                let responses = try await session.translations(from: Self.requests(texts))
                var result: [String: String] = [:]
                for response in responses {
                    guard let id = response.clientIdentifier, let index = Int(id), job.texts.indices.contains(index) else { continue }
                    result[job.texts[index]] = response.targetText
                }
                broker.finish(job, with: result)
            } catch {
                broker.fail(job, error)
                // Сессию сняли (ушли с экрана, сменили языки) — остальное дождётся новой.
                if Task.isCancelled { return }
            }
        }
    }

    /// Номер куска — идентификатор запроса: по нему ответ находит свой исходник.
    private nonisolated static func requests(_ texts: [String]) -> [TranslationSession.Request] {
        texts.enumerated().map { index, text in
            TranslationSession.Request(sourceText: text, clientIdentifier: String(index))
        }
    }
}
#endif

/// Настройки перевода под абзацем для книги: вкл/выкл, язык, куда вставлять, вид.
public struct InterlinearSettingsView: View {
    let controller: InterlinearController
    @State private var languages: [String] = []
    @State private var availability: Availability?

    enum Availability: Equatable {
        case installed, downloadable, unsupported
    }

    public init(controller: InterlinearController) {
        self.controller = controller
    }

    private func binding<Value>(_ keyPath: WritableKeyPath<InterlinearSettings, Value>) -> Binding<Value> {
        Binding(
            get: { controller.settings[keyPath: keyPath] },
            set: { value in
                var settings = controller.settings
                settings[keyPath: keyPath] = value
                Task { await controller.update(settings) }
            }
        )
    }

    public var body: some View {
        Form {
            Section {
                Toggle("Перевод под абзацами", isOn: binding(\.isEnabled))
                LabeledContent("Язык книги", value: Self.name(of: controller.sourceLanguage) ?? String(localized: "Определит система"))
            } footer: {
                Text("Метод Франка: после каждого абзаца или предложения — его перевод, мельче и другим цветом. Переводит система на устройстве, по главам, в фоне; готовое хранится до следующего раза.")
            }

            Section {
                Picker("Язык перевода", selection: binding(\.targetLanguage)) {
                    ForEach(languageChoices, id: \.self) { code in
                        Text(Self.name(of: code) ?? code).tag(code)
                    }
                }
                Picker("Куда вставлять", selection: binding(\.granularity)) {
                    ForEach(TranslationGranularity.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                Picker("Вид перевода", selection: binding(\.appearance)) {
                    ForEach(InterlinearAppearance.allCases, id: \.self) { Text($0.title).tag($0) }
                }
            }
            .disabled(!controller.settings.isEnabled)

            if controller.settings.isEnabled {
                Section {
                    statusRow
                    switch availability {
                    case .installed?:
                        Text("Языки скачаны: перевод идёт без сети.").foregroundStyle(.secondary)
                    case .downloadable?:
                        Button("Скачать языки") { controller.downloadLanguages() }
                    case .unsupported?:
                        Text("Эту пару языков системный перевод не поддерживает.").foregroundStyle(.secondary)
                    case nil:
                        EmptyView()
                    }
                } footer: {
                    Text("Поиск, цитаты, закладки и словарик работают по оригиналу. Выделенный перевод можно скопировать или скрыть; тап по «⋯» показывает его снова.")
                }
            }
        }
        .formStyle(.grouped)
        .task { await loadLanguages() }
        .task(id: controller.settings.targetLanguage) { await checkAvailability() }
        .onChange(of: controller.status) { Task { await checkAvailability() } }
    }

    @ViewBuilder
    private var statusRow: some View {
        switch controller.status {
        case .off:
            EmptyView()
        case .sameLanguage:
            Label("Книга уже на этом языке", systemImage: "equal.circle")
        case .translating(let done, let total):
            if total > 0 {
                ProgressView(value: Double(done), total: Double(total)) {
                    Text("Перевожу главу…")
                } currentValueLabel: {
                    Text("\(done) из \(total)")
                }
            } else {
                Label("Готовлю главу к переводу…", systemImage: "hourglass")
            }
        case .ready:
            Label("Глава переведена", systemImage: "checkmark.circle")
        case .failed(let message):
            Label(message, systemImage: "exclamationmark.triangle")
        }
    }

    /// Языки, которые умеет системный перевод, и выбранный — даже если его нет в списке.
    private var languageChoices: [String] {
        var codes = languages
        if !codes.contains(controller.settings.targetLanguage) { codes.insert(controller.settings.targetLanguage, at: 0) }
        return codes
    }

    private func loadLanguages() async {
        #if canImport(Translation)
        if #available(iOS 18.0, macOS 15.0, *) {
            let codes = Set(await Self.supportedLanguages())
            languages = codes.sorted { (Self.name(of: $0) ?? $0) < (Self.name(of: $1) ?? $1) }
        }
        #endif
    }

    private func checkAvailability() async {
        #if canImport(Translation)
        if #available(iOS 18.0, macOS 15.0, *), let source = controller.sourceLanguage {
            availability = await Self.availability(from: source, to: controller.settings.targetLanguage)
            return
        }
        #endif
        availability = nil
    }

    #if canImport(Translation)
    // Системные объекты перевода не Sendable: создаём и спрашиваем их вне главного актора.
    @available(iOS 18.0, macOS 15.0, *)
    private nonisolated static func supportedLanguages() async -> [String] {
        await LanguageAvailability().supportedLanguages.map(\.minimalIdentifier)
    }

    @available(iOS 18.0, macOS 15.0, *)
    private nonisolated static func availability(from source: String, to target: String) async -> Availability? {
        let status = await LanguageAvailability().status(
            from: Locale.Language(identifier: source),
            to: Locale.Language(identifier: target)
        )
        switch status {
        case .installed: return .installed
        case .supported: return .downloadable
        case .unsupported: return .unsupported
        @unknown default: return nil
        }
    }
    #endif

    static func name(of code: String?) -> String? {
        guard let code else { return nil }
        return Locale.current.localizedString(forIdentifier: code)?.capitalized(with: Locale.current)
    }
}
