import MBookLibrary
import SwiftUI
import UniformTypeIdentifiers

/// История чтения из Goodreads, StoryGraph, LiveLib: выбрать CSV, посмотреть,
/// что совпало с полкой, что уйдёт в «Хочу прочитать» и в историю, решить
/// конфликты — и только потом переносить.
public struct ReadingImportView: View {
    let store: LibraryStore
    let onDone: () -> Void

    @State private var isPicking = false
    @State private var fileName: String?
    @State private var plan: ReadingImportPlan?
    @State private var replacing: Set<String> = []
    @State private var shelvesAsCollections = false
    @State private var isApplying = false
    @State private var report: LibraryStore.ReadingImportReport?
    @State private var error: String?
    @Environment(\.dismiss) private var dismiss

    public init(store: LibraryStore, onDone: @escaping () -> Void = {}) {
        self.store = store
        self.onDone = onDone
    }

    public var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("Файл") {
                        Button(fileName ?? String(localized: "Выбрать CSV…")) { isPicking = true }
                            .disabled(isApplying)
                    }
                } footer: {
                    Text("Goodreads: «My Books» → «Import and export» → «Export Library». StoryGraph: «Manage Account» → «Export StoryGraph Library». У LiveLib своего экспорта нет — подойдёт CSV из livelib-backup. Файл только читается.")
                }
                if let error {
                    Section { Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
                }
                if let plan, report == nil {
                    preview(plan)
                }
                if let report {
                    Section("Готово") {
                        LabeledContent("Книг на полке обновлено", value: "\(report.updatedBooks)")
                        LabeledContent("В «Хочу прочитать»", value: "\(report.wishlist)")
                        LabeledContent("В историю без файла", value: "\(report.history)")
                        if report.collections > 0 { LabeledContent("Новых коллекций", value: "\(report.collections)") }
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("История чтения")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(report == nil ? String(localized: "Отмена") : String(localized: "Готово")) { close() }
                        .disabled(isApplying)
                }
                if let plan, report == nil {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Перенести") { Task { await apply(plan) } }
                            .disabled(isApplying || (plan.isEmpty && !(shelvesAsCollections && !plan.shelves.isEmpty)))
                    }
                }
            }
            .fileImporter(isPresented: $isPicking, allowedContentTypes: Self.types) { result in
                switch result {
                case .success(let url): Task { await open(url) }
                case .failure(let failure): error = failure.localizedDescription
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 520, minHeight: 480)
        #endif
    }

    static let types: [UTType] = [.commaSeparatedText, .tabSeparatedText, .plainText, .text, .data]

    @ViewBuilder
    private func preview(_ plan: ReadingImportPlan) -> some View {
        Section {
            LabeledContent("Совпало с полкой", value: "\(plan.matched.count)")
            LabeledContent("Заполнится пустое", value: "\(plan.fills.count)")
            LabeledContent("Конфликты", value: "\(plan.conflicts.count)")
            LabeledContent("Новых в «Хочу прочитать»", value: "\(plan.wishlist.count)")
            LabeledContent("В историю (прочитано без файла)", value: "\(plan.history.count)")
            if plan.alreadyKnown > 0 {
                LabeledContent("Уже перенесено раньше", value: "\(plan.alreadyKnown)")
            }
            if !plan.skipped.isEmpty {
                LabeledContent("Пропущено", value: "\(plan.skipped.count)")
            }
            if !plan.shelves.isEmpty {
                Toggle("Прочие полки — коллекциями (\(plan.shelves.count))", isOn: $shelvesAsCollections)
            }
        } header: {
            Text(plan.service.title)
        } footer: {
            Text("Прочитанные книги без файла считаются в цели на год, «Итогах года» и числе книг, но не во времени чтения. Оценки переводятся в пять звёзд, половинки — вверх.")
        }
        if !plan.conflicts.isEmpty {
            Section {
                ForEach(plan.conflicts) { change in
                    Toggle(isOn: Binding(
                        get: { replacing.contains(change.id) },
                        set: { if $0 { replacing.insert(change.id) } else { replacing.remove(change.id) } }
                    )) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(title(of: change, in: plan)).font(.subheadline.weight(.medium))
                            Text("\(fieldName(change.field)): \(change.current ?? "—") → \(change.incoming)")
                                .font(.caption).foregroundStyle(.secondary).lineLimit(3)
                        }
                    }
                }
            } header: {
                Text("Уже заполнено в MBook")
            } footer: {
                Text("Без галочки остаётся как в MBook. С галочкой — возьмётся из файла.")
            }
        }
        if !plan.fills.isEmpty {
            Section {
                DisclosureGroup("Заполнится у книг полки (\(plan.fills.count))") {
                    ForEach(plan.fills) { change in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(title(of: change, in: plan)).font(.subheadline)
                            Text("\(fieldName(change.field)): \(change.incoming)").font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        }
                    }
                }
            }
        }
        if !plan.wishlist.isEmpty {
            Section {
                DisclosureGroup("В «Хочу прочитать» (\(plan.wishlist.count))") {
                    ForEach(plan.wishlist) { item in
                        bookLine(item.title, item.authorLine)
                    }
                }
            }
        }
        if !plan.history.isEmpty {
            Section {
                DisclosureGroup("В историю (\(plan.history.count))") {
                    ForEach(plan.history) { entry in
                        bookLine(entry.title, [entry.authorLine, entry.finishedAt.map { $0.formatted(date: .abbreviated, time: .omitted) }]
                            .compactMap { $0 }.joined(separator: " · "))
                    }
                }
            }
        }
    }

    private func bookLine(_ title: String, _ subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.subheadline).lineLimit(2)
            Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
    }

    private func title(of change: ReadingImportPlan.Change, in plan: ReadingImportPlan) -> String {
        plan.matched.first { $0.book.id == change.bookID }?.book.title ?? ""
    }

    private func fieldName(_ field: ReadingImportPlan.Field) -> String {
        switch field {
        case .finished: String(localized: "Прочитана")
        case .rating: String(localized: "Оценка")
        case .review: String(localized: "Отзыв")
        }
    }

    private func open(_ url: URL) async {
        error = nil
        plan = nil
        replacing = []
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        do {
            let data = try Data(contentsOf: url)
            let export = try ReadingExport.parse(data, fileName: url.lastPathComponent)
            fileName = url.lastPathComponent
            plan = await store.planReadingImport(export)
        } catch {
            fileName = url.lastPathComponent
            self.error = error.localizedDescription
        }
    }

    private func apply(_ plan: ReadingImportPlan) async {
        isApplying = true
        defer { isApplying = false }
        do {
            report = try await store.applyReadingImport(plan, replacing: replacing, shelvesAsCollections: shelvesAsCollections)
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func close() {
        onDone()
        dismiss()
    }
}

/// Прочитанное без файла: что пришло из других сервисов. Удалить запись —
/// она уйдёт из цели и «Итогов года» на всех устройствах.
public struct ReadingHistoryView: View {
    let store: LibraryStore
    @State private var entries: [ReadingHistoryEntry] = []

    public init(store: LibraryStore) {
        self.store = store
    }

    public var body: some View {
        List {
            ForEach(entries) { entry in
                VStack(alignment: .leading, spacing: 3) {
                    Text(entry.title).font(.subheadline.weight(.medium)).lineLimit(2)
                    HStack(spacing: 8) {
                        Text(entry.authorLine).lineLimit(1)
                        if let rating = entry.rating {
                            Text(String(repeating: "★", count: rating)).foregroundStyle(.orange)
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    Text([entry.finishedAt.map { $0.formatted(date: .long, time: .omitted) } ?? String(localized: "дата неизвестна"), entry.source]
                        .joined(separator: " · "))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
                .swipeActions(edge: .trailing) {
                    Button("Удалить", systemImage: "trash", role: .destructive) { Task { await delete([entry.id]) } }
                }
                .contextMenu {
                    Button("Удалить", systemImage: "trash", role: .destructive) { Task { await delete([entry.id]) } }
                }
            }
        }
        .overlay {
            if entries.isEmpty {
                ContentUnavailableView("Истории нет", systemImage: "clock.arrow.circlepath",
                                       description: Text("Перенесите её из Goodreads, StoryGraph или LiveLib: «История из других сервисов…» среди способов добавить книги."))
            }
        }
        .navigationTitle("Прочитано без файла")
        .task { await load() }
    }

    private func load() async {
        entries = await store.readingHistory().sorted { ($0.finishedAt ?? .distantPast) > ($1.finishedAt ?? .distantPast) }
    }

    private func delete(_ ids: Set<UUID>) async {
        try? await store.deleteReadingHistory(ids)
        await load()
    }
}
