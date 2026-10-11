import MBookDomain
import MBookLibrary
import MBookReader
import Observation
import SwiftUI

/// Поиск дубликатов в фоне (ADR-077): экран показывает прогресс и не ждёт.
/// Отпечатки книг кэшируются — второй поиск по той же полке почти мгновенный.
@MainActor
@Observable
final class DuplicateSearch {
    private(set) var groups: [DuplicateGroup]?
    private(set) var progress = 0.0
    private(set) var isScanning = false
    private var task: Task<Void, Never>?
    private let store: LibraryStore

    init(store: LibraryStore) {
        self.store = store
    }

    func start() {
        task?.cancel()
        isScanning = true
        progress = 0
        let store = store
        let report: @Sendable (Double) -> Void = { [weak self] value in
            Task { @MainActor in self?.progress = max(self?.progress ?? 0, value) }
        }
        task = Task { [weak self] in
            let scan = Task.detached(priority: .utility) { await DuplicateFinder(store: store).scan(progress: report) }
            let found = await withTaskCancellationHandler { await scan.value } onCancel: { scan.cancel() }
            guard !Task.isCancelled else { return }
            self?.groups = found
            self?.isScanning = false
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
        isScanning = false
    }

    /// Группа решена или помечена «Не дубликат» — уходит из списка, не дожидаясь нового поиска.
    func remove(_ group: DuplicateGroup) {
        groups?.removeAll { $0.id == group.id }
    }
}

/// «Дубликаты и старые версии» (ADR-077): точные копии файла, та же книга в другом
/// файле или формате и та же книга с новыми главами. «Оставить эту» удаляет
/// остальные, а цитаты, закладки, рукописные заметки, словарик, место чтения,
/// статистику и коллекции переносит в оставленную. Новая версия (дописанные главы)
/// обновляет прежнюю книгу своим файлом (ADR-048).
public struct DuplicatesView: View {
    let store: LibraryStore
    let onChange: () -> Void
    /// Открыт листом с полки (своя навигация и «Готово») или внутри «Хранилища».
    let isSheet: Bool
    @State private var search: DuplicateSearch
    /// Ждёт подтверждения: группа, книга, что остаётся, и что при этом будет.
    @State private var pending: Pending?
    @State private var preparing: UUID?
    @State private var merging: String?
    @State private var message: String?
    @Environment(\.dismiss) private var dismiss

    struct Pending: Identifiable {
        let group: DuplicateGroup
        let keep: DuplicateGroup.Entry
        let preview: DuplicateResolver.Preview
        var id: UUID { keep.id }
    }

    public init(store: LibraryStore, isSheet: Bool = true, onChange: @escaping () -> Void = {}) {
        self.store = store
        self.isSheet = isSheet
        self.onChange = onChange
        _search = State(initialValue: DuplicateSearch(store: store))
    }

    public var body: some View {
        if isSheet {
            NavigationStack {
                content
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Готово") { dismiss() } } }
            }
            #if os(macOS)
            .frame(minWidth: 560, minHeight: 480)
            #endif
        } else {
            content
        }
    }

    private var content: some View {
        Group {
            if let groups = search.groups {
                if groups.isEmpty {
                    ContentUnavailableView("Дубликатов нет", systemImage: "checkmark.seal",
                                           description: Text("Одинаковых файлов, одной книги в разных форматах и старых версий на полке не нашлось."))
                } else {
                    list(groups)
                }
            } else {
                VStack(spacing: 12) {
                    ProgressView(value: search.progress)
                        .frame(maxWidth: 280)
                    Text("Сравниваю книги…").foregroundStyle(.secondary)
                    Text("Тексты сравниваются только у похожих книг, один раз — потом из кэша.")
                        .font(.footnote).foregroundStyle(.tertiary).multilineTextAlignment(.center)
                }
                .padding()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationTitle("Дубликаты и старые версии")
        .inlineNavigationTitle()
        .task { if search.groups == nil, !search.isScanning { search.start() } }
        .onDisappear { search.cancel() }
        .confirmationDialog(confirmTitle, isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
                            titleVisibility: .visible, presenting: pending) { pending in
            Button(String(localized: "Оставить и удалить: \(pending.preview.removed)"), role: .destructive) {
                Task { await resolve(pending) }
            }
            Button("Отмена", role: .cancel) {}
        } message: { pending in
            Text(confirmMessage(pending))
        }
    }

    private func list(_ groups: [DuplicateGroup]) -> some View {
        Form {
            Section {
                let freed = groups.reduce(Int64(0)) { $0 + $1.freedBytes(keeping: $1.suggested) }
                LabeledContent("Групп", value: "\(groups.count)")
                LabeledContent("Можно освободить", value: freed.formatted(.byteCount(style: .file)))
                if search.isScanning { ProgressView(value: search.progress) }
                if let message { Text(message).font(.footnote).foregroundStyle(.secondary) }
            } footer: {
                Text("«Оставить эту» удаляет остальные книги группы. Цитаты, закладки, рукописные заметки, словарик, место чтения, статистика и коллекции переезжают в оставленную.")
            }
            ForEach(groups) { group in
                Section {
                    ForEach(group.entries) { entry in
                        row(entry, in: group)
                    }
                    Button("Не дубликат", systemImage: "hand.raised") { Task { await dismissGroup(group) } }
                        .disabled(merging != nil)
                } header: {
                    Text(kindTitle(group.kind))
                } footer: {
                    Text(kindFooter(group))
                }
            }
        }
        .formStyle(.grouped)
    }

    private func row(_ entry: DuplicateGroup.Entry, in group: DuplicateGroup) -> some View {
        HStack(alignment: .top, spacing: 12) {
            DuplicateCover(record: entry.record, store: store)
            VStack(alignment: .leading, spacing: 3) {
                Text(entry.record.title).lineLimit(2)
                if let note = noteTitle(entry.note) {
                    Text(note).font(.caption.weight(.semibold)).foregroundStyle(noteColor(entry.note))
                }
                Text(details(entry)).font(.caption).foregroundStyle(.secondary)
                if let notes = notesLine(entry) {
                    Label(notes, systemImage: "quote.bubble").font(.caption).foregroundStyle(.secondary)
                }
                if entry.id == group.suggested {
                    Text("Лучше оставить эту").font(.caption2).foregroundStyle(.tint)
                }
            }
            Spacer(minLength: 8)
            if preparing == entry.id || merging == group.id && pending == nil && preparing == nil {
                ProgressView().controlSize(.small)
            } else {
                Button("Оставить эту") { Task { await prepare(entry, in: group) } }
                    .buttonStyle(.bordered)
                    .disabled(merging != nil || preparing != nil)
            }
        }
        .padding(.vertical, 2)
    }

    // MARK: - Подписи

    private func kindTitle(_ kind: DuplicateKind) -> String {
        switch kind {
        case .exact: String(localized: "Один и тот же файл")
        case .sameBook: String(localized: "Та же книга в разных файлах")
        case .newerVersion: String(localized: "Та же книга с новыми главами")
        }
    }

    private func kindFooter(_ group: DuplicateGroup) -> String {
        let freed = group.freedBytes(keeping: group.suggested).formatted(.byteCount(style: .file))
        switch group.kind {
        case .exact: return String(localized: "Копии одного файла. Освободится \(freed).")
        case .sameBook: return String(localized: "Совпали название и автор, ISBN или источник. Освободится до \(freed).")
        case .newerVersion: return String(localized: "Одна копия — начало другой. Оставьте полную: место чтения и заметки переедут в неё. Освободится \(freed).")
        }
    }

    private func noteTitle(_ note: DuplicateGroup.Entry.Note) -> String? {
        switch note {
        case .copy: String(localized: "тот же файл")
        case .otherFile: nil
        case .fullest(let added) where added > 0:
            String(localized: "полная версия, \(VersionRelation.continuation(addedChapters: added).summary)")
        case .fullest: String(localized: "полная версия")
        case .earlier(let missing):
            String(localized: "ранняя версия, \(VersionRelation.older(missingChapters: missing).summary)")
        }
    }

    private func noteColor(_ note: DuplicateGroup.Entry.Note) -> Color {
        switch note {
        case .fullest: .green
        case .earlier: .orange
        default: .secondary
        }
    }

    private func details(_ entry: DuplicateGroup.Entry) -> String {
        let book = entry.record
        var parts = [book.format.title, entry.bytes.formatted(.byteCount(style: .file))]
        if let chapters = entry.chapters { parts.append(String(localized: "глав: \(chapters)")) }
        parts.append(String(localized: "добавлена \(book.addedAt.formatted(date: .abbreviated, time: .omitted))"))
        if book.progression > 0.001 { parts.append(String(localized: "прочитано \(Int(book.progression * 100))%")) }
        if book.isOffloaded { parts.append(String(localized: "в iCloud")) }
        if book.sourceURL != nil { parts.append(String(localized: "по ссылке")) }
        return parts.joined(separator: " · ")
    }

    private func notesLine(_ entry: DuplicateGroup.Entry) -> String? {
        var parts: [String] = []
        if entry.highlights > 0 { parts.append(String(localized: "цитат: \(entry.highlights)")) }
        if entry.bookmarks > 0 { parts.append(String(localized: "закладок: \(entry.bookmarks)")) }
        if entry.inks > 0 { parts.append(String(localized: "рукописных: \(entry.inks)")) }
        if entry.words > 0 { parts.append(String(localized: "слов: \(entry.words)")) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private var confirmTitle: String {
        guard let pending else { return "" }
        return String(localized: "Оставить «\(pending.keep.record.title)»?")
    }

    private func confirmMessage(_ pending: Pending) -> String {
        let preview = pending.preview
        var lines = [String(localized: "Остальные книги группы удалятся, освободится \(preview.freedBytes.formatted(.byteCount(style: .file))).")]
        if preview.notes > 0 { lines.append(String(localized: "Заметок переедет: \(preview.notes).")) }
        if preview.lostHighlights > 0 {
            lines.append(String(localized: "Цитат без такого текста в оставленной: \(preview.lostHighlights) — встанут приблизительно, по доле книги."))
        }
        if preview.placeApproximate {
            lines.append(String(localized: "В удаляемой читали дальше, но текст там другой: место чтения перенесётся приблизительно."))
        } else if preview.placeMoves {
            lines.append(String(localized: "В удаляемой читали дальше — место чтения перенесётся туда же по тексту."))
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - Действия

    private func prepare(_ entry: DuplicateGroup.Entry, in group: DuplicateGroup) async {
        preparing = entry.id
        let preview = await DuplicateResolver(store: store).preview(keep: entry.id, in: group)
        preparing = nil
        pending = Pending(group: group, keep: entry, preview: preview)
    }

    private func resolve(_ pending: Pending) async {
        merging = pending.group.id
        defer { merging = nil }
        let report = await DuplicateResolver(store: store).resolve(keep: pending.keep.id, in: pending.group)
        var text = String(localized: "Оставлена «\(pending.keep.record.title)», удалено книг: \(report.removed), освобождено \(report.freedBytes.formatted(.byteCount(style: .file))).")
        if report.lostHighlights > 0 { text += " " + String(localized: "Цитат не нашлось в тексте: \(report.lostHighlights).") }
        if report.placeApproximate { text += " " + String(localized: "Место чтения перенесено приблизительно.") }
        if !report.failures.isEmpty { text += "\n" + report.failures.joined(separator: "\n") }
        message = text
        search.remove(pending.group)
        onChange()
    }

    private func dismissGroup(_ group: DuplicateGroup) async {
        try? await store.dismissDuplicates(group.ids)
        search.remove(group)
    }
}

/// Маленькие обложки списка дубликатов — свой кэш, полке он не мешает.
private let duplicateCovers = CoverCache(costLimit: 8 << 20, countLimit: 120, maxPixel: 180)

private struct DuplicateCover: View {
    let record: BookRecord
    let store: LibraryStore
    @State private var image: CGImage?

    var body: some View {
        ZStack {
            if let image {
                Color.clear.overlay { Image(decorative: image, scale: 1).resizable().aspectRatio(contentMode: .fill) }
            } else {
                LinearGradient(colors: [.indigo.opacity(0.8), .teal.opacity(0.7)], startPoint: .topLeading, endPoint: .bottomTrailing)
                    .overlay(Image(systemName: record.format.isAudio ? "headphones" : "book.closed").foregroundStyle(.white))
            }
        }
        .frame(width: 40, height: 58)
        .clipShape(RoundedRectangle(cornerRadius: 4))
        .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(.quaternary))
        .task(id: record.id) { image = await duplicateCovers.image(for: record, store: store) }
        .accessibilityHidden(true)
    }
}
