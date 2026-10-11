import CoreTransferable
import MBookLibrary
import MBookOPDS
import Observation
import SwiftUI
import UniformTypeIdentifiers

extension UTType {
    /// Правила источников комиксов — `.mbookrules` (ADR-075). Объявлен в Info.plist
    /// приложений iOS и Mac как экспортируемый тип.
    public static let mbookRules = UTType(exportedAs: RuleSourcePackage.typeIdentifier, conformingTo: .json)
}

/// «Поделиться» правилами: файл `.mbookrules` строится, когда его берут.
public struct RuleSourcesFile: Transferable, Sendable {
    public let sources: [RuleSource]
    public let title: String?

    public init(sources: [RuleSource], title: String? = nil) {
        self.sources = sources
        self.title = title
    }

    public static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .mbookRules) { file in
            SentTransferredFile(try RuleSourcePackage.write(file.sources, title: file.title))
        }
    }
}

/// Пришедшие правила, ещё не добавленные: что в них и откуда.
struct RuleImportOffer: Identifiable {
    let id = UUID()
    let package: RuleSourcePackage
    /// Источники, которые уже есть, — на момент разбора.
    let existing: [RuleSource]
    /// Имя файла или адрес набора.
    let origin: String
    /// Набор по https — на него можно подписаться.
    let subscriptionURL: URL?
}

/// Правила, пришедшие в приложение файлом `.mbookrules` («Открыть в…», AirDrop,
/// «Файлы») или ссылкой `mbook://rules?url=…`: разобрать и показать, прежде чем
/// добавить. Ничего не добавляется без подтверждения.
@MainActor
@Observable
public final class RuleImportCenter {
    public static let shared = RuleImportCenter()

    private(set) var offer: RuleImportOffer?
    private(set) var errorMessage: String?
    /// Растёт после каждого добавления — список источников перечитывается.
    public private(set) var revision = 0
    private var queue: [RuleImportOffer] = []

    var store: RuleSourceStore { RuleSourceStore.shared(root: LibraryStore.defaultRoot()) }

    public var isPresenting: Bool { offer != nil || errorMessage != nil }

    /// `mbook://rules?url=https://…`
    public static func isRulesLink(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "mbook" && url.host()?.lowercased() == "rules"
    }

    public static func isRulesFile(_ url: URL) -> Bool { RuleSourcePackage.isPackage(url) }

    /// Файл читается сразу: входящие «Поделиться» убираются, как только импорт вернулся.
    public func receive(file url: URL) {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        do {
            let package = try RuleSourcePackage.parse(Data(contentsOf: url))
            Task { await enqueue(package, origin: url.lastPathComponent, subscriptionURL: nil) }
        } catch {
            errorMessage = "\(url.lastPathComponent): \(error.localizedDescription)"
        }
    }

    /// Ссылка `mbook://rules?url=…`: набор по https скачивается и показывается.
    public func receive(link url: URL) {
        let target = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
            .first { $0.name == "url" }?.value.flatMap(URL.init(string:))
        guard let target else {
            errorMessage = String(localized: "В ссылке нет адреса правил.")
            return
        }
        Task {
            do {
                queue.append(try await load(remote: target))
                next()
            } catch {
                errorMessage = "\(target.host() ?? target.absoluteString): \(error.localizedDescription)"
            }
        }
    }

    /// Набор по адресу — для ссылки и «Подписаться на набор правил».
    func load(remote url: URL) async throws -> RuleImportOffer {
        guard RuleSubscriptionClient.isAllowed(url) else { throw RuleSourcePackage.Failure.insecure }
        guard case .package(let package, _, _) = try await RuleSubscriptionClient().fetch(url) else {
            throw RuleSourcePackage.Failure.notRules
        }
        return RuleImportOffer(package: package, existing: await store.sources(), origin: url.absoluteString, subscriptionURL: url)
    }

    private func enqueue(_ package: RuleSourcePackage, origin: String, subscriptionURL: URL?) async {
        queue.append(RuleImportOffer(package: package, existing: await store.sources(), origin: origin, subscriptionURL: subscriptionURL))
        next()
    }

    private func next() {
        guard offer == nil, errorMessage == nil, !queue.isEmpty else { return }
        offer = queue.removeFirst()
    }

    func finish() {
        offer = nil
        errorMessage = nil
        next()
    }

    /// Добавить выбранное. `subscribe` — следить за набором (только набор по https).
    /// Возвращает отчёт для того же окна.
    func apply(
        _ offer: RuleImportOffer, choices: [Int: RuleImportResolution], subscribe: Bool, updates: UpdateCenter?
    ) async throws -> String {
        let existing = await store.sources()
        let pairs = offer.package.entries.compactMap { entry -> (RuleSource, RuleImportResolution)? in
            guard entry.isValid, let rules = entry.rules else { return nil }
            return (rules, choices[entry.id] ?? RuleImport.defaultResolution(for: rules, existing: existing))
        }
        let toSave = RuleImport.resolve(pairs, existing: existing)
        if !toSave.isEmpty { try await store.save(toSave) }
        for source in toSave { await updates?.resetHealth(source.id) }
        var lines: [String] = []
        let replaced = toSave.filter { saved in existing.contains { $0.id == saved.id } }.count
        if toSave.count - replaced > 0 { lines.append(String(localized: "Добавлено источников: \(toSave.count - replaced)")) }
        if replaced > 0 { lines.append(String(localized: "Заменено: \(replaced)")) }
        if subscribe, let url = offer.subscriptionURL, let updates {
            // Набор помнит все свои правила, и пропущенные тоже: пропущенное не вернётся
            // при обновлении, а оставленное своё будет считаться правленым.
            await updates.subscribeToRules(
                url: url, title: offer.package.title ?? url.host() ?? url.absoluteString, adopted: offer.package.sources
            )
            lines.append(String(localized: "Набор правил будет обновляться вместе с остальными обновлениями."))
        }
        if lines.isEmpty { lines.append(String(localized: "Ничего не добавлено.")) }
        revision += 1
        updates?.ruleRevision += 1
        return lines.joined(separator: "\n")
    }
}

extension View {
    /// Окно «Пришли правила источников». `suspended` — на экране другой лист или
    /// открыта книга: окно подождёт.
    public func ruleImportOffer(suspended: Bool) -> some View {
        modifier(RuleImportPresenter(suspended: suspended))
    }
}

private struct RuleImportPresenter: ViewModifier {
    let suspended: Bool
    @State private var center = RuleImportCenter.shared

    func body(content: Content) -> some View {
        content.sheet(isPresented: Binding(
            get: { center.isPresenting && !suspended },
            set: { if !$0 { center.finish() } }
        )) {
            NavigationStack {
                if let offer = center.offer {
                    RuleImportView(offer: offer) { center.finish() }
                } else if let error = center.errorMessage {
                    Form { Section { Text(error) } }
                        .formStyle(.grouped)
                        .navigationTitle("Правила не открылись")
                        .inlineNavigationTitle()
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) { Button("Готово") { center.finish() } }
                        }
                }
            }
            #if os(macOS)
            .frame(minWidth: 520, minHeight: 460)
            #endif
        }
    }
}

// MARK: - Предпросмотр

/// Что придёт с правилами: название, сайт, домены запросов, проверка правил;
/// совпавшие по `id` — заменить или оставить оба. Добавляется только по «Добавить».
struct RuleImportView: View {
    let offer: RuleImportOffer
    let onDone: () -> Void

    @State private var choices: [Int: RuleImportResolution] = [:]
    @State private var subscribe = true
    @State private var isWorking = false
    @State private var report: String?
    @State private var error: String?
    @Environment(UpdateCenter.self) private var updates: UpdateCenter?

    var body: some View {
        Form {
            if let report {
                Section { Text(report) }
            } else {
                Section {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(offer.package.title ?? String(localized: "Правила источников комиксов")).font(.headline)
                        Text(offer.origin).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                } footer: {
                    Text("Правила говорят приложению, какие страницы открывать на сайте и где на них картинки. Добавляйте правила только из источников, которым доверяете.")
                }
                ForEach(offer.package.entries) { entry in
                    Section { entryRows(entry) }
                }
                if offer.subscriptionURL != nil, updates != nil {
                    Section {
                        Toggle("Следить за обновлениями набора", isOn: $subscribe)
                    } footer: {
                        Text("Новые версии правил будут применяться сами, если вы их не правили; поправленные — только с вашего согласия.")
                    }
                }
                if let error {
                    Section { Text(error).foregroundStyle(.red).font(.footnote) }
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle(report == nil ? String(localized: "Правила источников") : String(localized: "Готово"))
        .inlineNavigationTitle()
        .toolbar {
            if report != nil {
                ToolbarItem(placement: .confirmationAction) { Button("Готово", action: onDone) }
            } else {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Не добавлять", action: onDone).disabled(isWorking)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Добавить") { Task { await apply() } }
                        .disabled(isWorking || !hasAnything)
                }
            }
        }
        .interactiveDismissDisabled(isWorking)
    }

    @ViewBuilder
    private func entryRows(_ entry: RuleSourcePackage.Entry) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(entry.label).font(.subheadline.weight(.semibold))
            if let rules = entry.rules {
                Text(rules.baseURL.absoluteString).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                Text("Запросы пойдут на: \(rules.requestHosts.joined(separator: ", "))")
                    .font(.caption)
                if let version = rules.version {
                    Text("Версия \(version)\(rules.updated.map { " · \($0)" } ?? "")").font(.caption).foregroundStyle(.secondary)
                }
            }
            if let problem = entry.problem {
                Label(problem, systemImage: "xmark.octagon").font(.caption).foregroundStyle(.red)
            } else {
                Label("Правила разбираются", systemImage: "checkmark.seal").font(.caption).foregroundStyle(.green)
            }
        }
        .padding(.vertical, 2)
        if entry.isValid, let rules = entry.rules {
            if let old = offer.existing.first(where: { $0.id == rules.id }) {
                Picker(selection: binding(entry, rules)) {
                    Text("Заменить").tag(RuleImportResolution.replace)
                    Text("Оставить оба").tag(RuleImportResolution.keepBoth)
                    Text("Не добавлять").tag(RuleImportResolution.skip)
                } label: {
                    Text(old.fingerprint == rules.fingerprint
                         ? String(localized: "Такие же правила уже есть")
                         : String(localized: "Уже есть «\(old.title)»"))
                }
            } else {
                Toggle("Добавить", isOn: Binding(
                    get: { binding(entry, rules).wrappedValue != .skip },
                    set: { choices[entry.id] = $0 ? .add : .skip }
                ))
            }
        }
    }

    private func binding(_ entry: RuleSourcePackage.Entry, _ rules: RuleSource) -> Binding<RuleImportResolution> {
        Binding(
            get: { choices[entry.id] ?? RuleImport.defaultResolution(for: rules, existing: offer.existing) },
            set: { choices[entry.id] = $0 }
        )
    }

    private var hasAnything: Bool {
        let any = offer.package.entries.contains { entry in
            guard entry.isValid, let rules = entry.rules else { return false }
            return binding(entry, rules).wrappedValue != .skip
        }
        return any || (offer.subscriptionURL != nil && subscribe && updates != nil)
    }

    private func apply() async {
        isWorking = true
        defer { isWorking = false }
        do {
            report = try await RuleImportCenter.shared.apply(
                offer, choices: choices, subscribe: subscribe && offer.subscriptionURL != nil, updates: updates
            )
        } catch {
            self.error = error.localizedDescription
        }
    }
}

/// «Подписаться на набор правил…»: адрес JSON по https, потом тот же предпросмотр.
struct RuleSubscribeView: View {
    let onDone: () -> Void

    @State private var address = ""
    @State private var offer: RuleImportOffer?
    @State private var isLoading = false
    @State private var error: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            if let offer {
                RuleImportView(offer: offer) {
                    onDone()
                    dismiss()
                }
            } else {
                Form {
                    Section {
                        TextField("https://…/rules.json", text: $address)
                            .autocorrectionDisabled()
                            .urlKeyboard()
                            .onSubmit { Task { await load() } }
                    } header: {
                        Text("Адрес набора правил")
                    } footer: {
                        Text("JSON со списком правил, у каждого — версия и дата. Набор проверяется вместе с остальными обновлениями. Только https.")
                    }
                    if let error {
                        Section { Text(error).foregroundStyle(.red).font(.footnote) }
                    }
                }
                .formStyle(.grouped)
                .navigationTitle("Набор правил")
                .inlineNavigationTitle()
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Отмена") { dismiss() } }
                    ToolbarItem(placement: .confirmationAction) {
                        if isLoading {
                            ProgressView()
                        } else {
                            Button("Загрузить") { Task { await load() } }
                                .disabled(URL(string: address.trimmingCharacters(in: .whitespaces)) == nil)
                        }
                    }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 520, minHeight: 420)
        #endif
    }

    private func load() async {
        guard let url = URL(string: address.trimmingCharacters(in: .whitespaces)) else { return }
        isLoading = true
        error = nil
        defer { isLoading = false }
        do {
            offer = try await RuleImportCenter.shared.load(remote: url)
        } catch {
            self.error = error.localizedDescription
        }
    }
}
