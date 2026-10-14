import Foundation
import MBookLibrary
import MBookReader
import Observation
import SwiftUI

/// Что сделать с новой версией книги, которая уже есть на полке (ADR-048).
public enum VersionChoice: String, Sendable, Hashable, CaseIterable, Identifiable {
    /// Файл новой — в прежнюю книгу: место, цитаты, статистика остаются; новая уходит.
    case update
    /// Новая не нужна — убрать её с полки.
    case keepExisting
    /// Оставить обе книги.
    case keepBoth

    public var id: String { rawValue }

    /// Что можно сделать при таком родстве — первое и предлагается.
    public static func options(for relation: VersionRelation) -> [VersionChoice] {
        switch relation {
        case .continuation: [.update, .keepBoth]
        case .same: [.keepExisting, .update, .keepBoth]
        case .older: [.keepExisting, .keepBoth]
        // Переписанное — не обязательно лучше: по умолчанию ничего не трогаем.
        case .revised: [.keepBoth, .update]
        }
    }

    func title(for offer: VersionOffer) -> String {
        switch (self, offer.relation) {
        case (.update, .continuation): String(localized: "Обновить до новой версии (\(offer.relation.summary))")
        case (.update, .same): String(localized: "Заменить файл новым")
        case (.update, _): String(localized: "Обновить до этой версии")
        case (.keepExisting, .older): String(localized: "Оставить только полную")
        case (.keepExisting, _): String(localized: "Оставить прежнюю")
        case (.keepBoth, _): String(localized: "Оставить обе")
        }
    }
}

/// Прежние версии только что добавленных книг. Импорт любым путём — выбор файлов,
/// «Открыть в…», перетаскивание, «Поделиться», каталоги, Calibre, ссылка — кладёт
/// книгу на полку и шлёт `libraryBookImported`; здесь новые книги копятся и
/// сравниваются с полкой пачкой, поэтому двадцать книг из Calibre — одно окно,
/// а не двадцать вопросов.
@MainActor
@Observable
public final class BookVersionCenter {
    /// Найденное и ещё не решённое.
    public private(set) var offers: [VersionOffer] = []
    /// Что сделано по кнопке «Применить» — показать в том же окне.
    public private(set) var report: String?
    /// Растёт после каждого применения — полке пора перечитаться.
    public private(set) var revision = 0
    public private(set) var isApplying = false
    /// Что изменилось в новой версии по сравнению с прежней (ADR-111) — по id новой книги.
    public private(set) var diffs: [UUID: VersionDiff] = [:]

    private let store: LibraryStore
    private var queue: [UUID] = []
    private var worker: Task<Void, Never>?
    private var observer: NSObjectProtocol?
    /// Сколько ждать тишины после импорта: пачка из «Файлов» или Calibre приходит подряд.
    private let settle: Duration

    public init(store: LibraryStore, settle: Duration = .seconds(1.5)) {
        self.store = store
        self.settle = settle
        observer = NotificationCenter.default.addObserver(forName: .libraryBookImported, object: nil, queue: .main) { [weak self] note in
            guard let id = note.userInfo?["bookID"] as? UUID else { return }
            MainActor.assumeIsolated { self?.enqueue(id) }
        }
    }

    /// Окно показывается, пока есть что решать или что сообщить.
    public var isPresenting: Bool { !offers.isEmpty || report != nil }

    /// Все пришедшие уведомления разобраны.
    var isIdle: Bool { worker == nil && queue.isEmpty }

    public func enqueue(_ bookID: UUID) {
        queue.append(bookID)
        guard worker == nil else { return }
        worker = Task { [weak self] in
            await self?.drain()
            self?.worker = nil
        }
    }

    private func drain() async {
        var found: [VersionOffer] = []
        while true {
            try? await Task.sleep(for: settle)
            if queue.isEmpty { break }
            let batch = queue
            queue.removeAll()
            for id in batch where !offers.contains(where: { $0.id == id }) {
                // Сравнение читает обе книги целиком — не на главном потоке.
                let store = store
                if let offer = await Task.detached(priority: .utility, operation: { await BookVersions.offer(for: id, in: store) }).value {
                    found.append(offer)
                    // Сводка «что изменилось» — у продолжения и другой редакции; ляжет в кэш
                    // по паре хешей, и обновление её не пересчитает.
                    if case .same = offer.relation {} else if case .older = offer.relation {} else {
                        diffs[id] = await Task.detached(priority: .utility) {
                            guard let old = try? await store.open(offer.existing), let new = try? await store.open(offer.incoming) else { return nil }
                            return await VersionMigration.diff(old: old, oldHash: offer.existing.contentHash,
                                                              new: new, newHash: offer.incoming.contentHash)
                        }.value as VersionDiff?
                    }
                }
            }
        }
        offers.append(contentsOf: found)
    }

    /// Применить решения. Чего нет в `choices` — выбор по умолчанию.
    public func apply(_ choices: [UUID: VersionChoice]) async {
        guard !isApplying else { return }
        isApplying = true
        defer { isApplying = false }
        var updated = 0, removed = 0, kept = 0
        var failures: [String] = []
        var lostQuotes = 0
        var changedQuotes = 0
        for offer in offers {
            let choice = choices[offer.id] ?? VersionChoice.options(for: offer.relation)[0]
            do {
                switch choice {
                case .update:
                    // Две новые версии одной книги в пачке: прежнюю могла уже заменить первая.
                    guard let existing = await currentExisting(for: offer) else { kept += 1; continue }
                    let result = try await BookVersionUpdater(store: store).update(existing, with: offer.incoming.id)
                    lostQuotes += result.lostHighlights
                    changedQuotes += result.changedHighlights
                    updated += 1
                case .keepExisting:
                    if let incoming = await store.book(id: offer.incoming.id) { await store.delete(incoming) }
                    removed += 1
                case .keepBoth:
                    kept += 1
                }
            } catch {
                failures.append("«\(offer.incoming.title)»: \(error.localizedDescription)")
            }
        }
        offers.removeAll()
        revision += 1
        // Одно решение — всё видно и так; пачка — короткий отчёт.
        diffs.removeAll()
        guard updated + removed + kept > 1 || !failures.isEmpty || lostQuotes > 0 || changedQuotes > 0 else { return }
        var lines: [String] = []
        if updated > 0 { lines.append(String(localized: "Обновлено книг: \(updated)")) }
        if removed > 0 { lines.append(String(localized: "Лишних копий убрано: \(removed)")) }
        if kept > 0 { lines.append(String(localized: "Оставлено рядом: \(kept)")) }
        if lostQuotes > 0 { lines.append(String(localized: "Цитат не нашлось в новом тексте: \(lostQuotes) — они на прежних местах")) }
        if changedQuotes > 0 {
            lines.append(String(localized: "Цитат, чей текст изменён или удалён в новой версии: \(changedQuotes) — они помечены и стоят там, где был текст"))
        }
        lines += failures
        report = lines.joined(separator: "\n")
    }

    /// Ничего не менять — все новые книги остаются рядом с прежними.
    public func keepAll() {
        offers.removeAll()
        diffs.removeAll()
        report = nil
    }

    public func clearReport() {
        report = nil
    }

    private func currentExisting(for offer: VersionOffer) async -> UUID? {
        if await store.book(id: offer.existing.id) != nil { return offer.existing.id }
        return await BookVersions.offer(for: offer.incoming.id, in: store)?.existing.id
    }
}

// MARK: - Окно

extension View {
    /// Предложения обновить книгу до новой версии. `suspended` — на экране другой
    /// лист или открыта книга: окно подождёт, пока читатель вернётся на полку.
    public func bookVersionOffers(_ center: BookVersionCenter?, suspended: Bool) -> some View {
        sheet(isPresented: Binding(
            get: { (center?.isPresenting ?? false) && !suspended },
            set: { if !$0, let center, !center.isApplying { center.keepAll() } }
        )) {
            if let center { BookVersionsSheet(center: center) }
        }
    }
}

/// Одна книга — вопрос с кнопками; несколько — список с выбором у каждой и «Применить».
struct BookVersionsSheet: View {
    let center: BookVersionCenter
    @State private var choices: [UUID: VersionChoice] = [:]

    var body: some View {
        NavigationStack {
            Group {
                if let report = center.report {
                    reportView(report)
                } else if center.offers.count == 1, let offer = center.offers.first {
                    single(offer)
                } else {
                    batch
                }
            }
            .navigationTitle(title)
            .inlineNavigationTitle()
            .toolbar {
                if center.report != nil {
                    ToolbarItem(placement: .confirmationAction) { Button("Готово") { center.clearReport() } }
                } else if center.offers.count > 1 {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Оставить все") { center.keepAll() }.disabled(center.isApplying)
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Применить") { Task { await center.apply(choices) } }.disabled(center.isApplying)
                    }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 480, minHeight: center.offers.count > 1 ? 420 : 300)
        #else
        .presentationDetents(center.offers.count > 1 ? [.large] : [.medium, .large])
        #endif
        .interactiveDismissDisabled(center.isApplying)
    }

    private var title: String {
        if center.report != nil { return String(localized: "Готово") }
        if center.offers.count == 1, let offer = center.offers.first { return Self.headline(offer.relation) }
        return String(localized: "Эти книги уже есть на полке")
    }

    static func headline(_ relation: VersionRelation) -> String {
        switch relation {
        case .continuation: String(localized: "Новая версия книги")
        case .older: String(localized: "У вас уже есть более полная версия")
        case .same: String(localized: "Эта книга уже есть на полке")
        case .revised: String(localized: "Другая версия книги")
        }
    }

    static func explanation(_ offer: VersionOffer) -> String {
        switch offer.relation {
        case .continuation:
            String(localized: "На полке уже есть «\(offer.existing.title)». В новой версии \(offer.relation.summary). Место чтения, закладки, цитаты, заметки, статистика, коллекции и отзыв останутся.")
        case .older:
            String(localized: "На полке уже есть «\(offer.existing.title)» — в ней больше текста, чем в добавленном файле.")
        case .same:
            String(localized: "Текст тот же, что у «\(offer.existing.title)» на полке, — другой файл или формат.")
        case .revised:
            String(localized: "Похоже на «\(offer.existing.title)», но главы не совпадают: текст переписан или это другая редакция. Цитаты при обновлении ищутся по тексту.")
        }
    }

    private func single(_ offer: VersionOffer) -> some View {
        Form {
            Section {
                Text(Self.explanation(offer))
                row(offer)
            }
            if let diff = center.diffs[offer.id], !diff.details.isEmpty {
                Section("Что изменилось") {
                    ForEach(diff.details, id: \.self) { Text($0).font(.callout) }
                }
            }
            Section {
                ForEach(VersionChoice.options(for: offer.relation)) { choice in
                    Button {
                        Task { await center.apply([offer.id: choice]) }
                    } label: {
                        Text(choice.title(for: offer))
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .fontWeight(choice == VersionChoice.options(for: offer.relation)[0] ? .semibold : .regular)
                    .disabled(center.isApplying)
                }
            } footer: {
                if center.isApplying { ProgressView() }
            }
        }
        .formStyle(.grouped)
    }

    private var batch: some View {
        Form {
            Section {
                Text("Для каждой выбрано, что сделать, — поправьте, если нужно, и нажмите «Применить».")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            ForEach(center.offers) { offer in
                Section {
                    row(offer)
                    Picker(Self.headline(offer.relation), selection: Binding(
                        get: { choices[offer.id] ?? VersionChoice.options(for: offer.relation)[0] },
                        set: { choices[offer.id] = $0 }
                    )) {
                        ForEach(VersionChoice.options(for: offer.relation)) { Text($0.title(for: offer)).tag($0) }
                    }
                    .disabled(center.isApplying)
                }
            }
            if center.isApplying { Section { ProgressView() } }
        }
        .formStyle(.grouped)
    }

    private func row(_ offer: VersionOffer) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(offer.incoming.title).lineLimit(2)
            Text(details(offer)).font(.caption).foregroundStyle(.secondary)
        }
    }

    private func details(_ offer: VersionOffer) -> String {
        var parts = [center.diffs[offer.id]?.headline ?? offer.relation.summary, offer.incoming.format.rawValue.uppercased()]
        if offer.existing.progression > 0.001 {
            parts.append(String(localized: "на полке прочитано \(Int(offer.existing.progression * 100))%"))
        }
        return parts.joined(separator: " · ")
    }

    private func reportView(_ report: String) -> some View {
        Form { Section { Text(report) } }.formStyle(.grouped)
    }
}
