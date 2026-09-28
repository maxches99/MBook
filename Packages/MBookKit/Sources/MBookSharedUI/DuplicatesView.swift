import MBookLibrary
import MBookReader
import SwiftUI

/// «Дубликаты»: похожие книги группами — оставить одну, остальные слить в неё.
/// Новая версия (дописанные главы) помечена «новая версия, +N глав»: «Оставить
/// эту» у неё обновляет прежнюю книгу её файлом (ADR-048) — место чтения и
/// статистика остаются у прежней.
public struct DuplicatesView: View {
    let store: LibraryStore
    let onChange: () -> Void
    @State private var groups: [[BookRecord]]?
    /// Новая версия → прежняя, из которой она выросла.
    @State private var versions: [UUID: VersionOffer] = [:]
    @State private var merging: UUID?
    @State private var message: String?
    @Environment(\.dismiss) private var dismiss

    public init(store: LibraryStore, onChange: @escaping () -> Void) {
        self.store = store
        self.onChange = onChange
    }

    public var body: some View {
        NavigationStack {
            Group {
                if let groups {
                    if groups.isEmpty {
                        ContentUnavailableView("Дубликатов нет", systemImage: "checkmark.seal",
                                               description: Text("Книг с одинаковым названием и автором на полке не нашлось."))
                    } else {
                        list(groups)
                    }
                } else {
                    ProgressView()
                }
            }
            .navigationTitle("Дубликаты")
            .inlineNavigationTitle()
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Готово") { dismiss() } } }
            .task { await reload() }
        }
        #if os(macOS)
        .frame(minWidth: 520, minHeight: 440)
        #endif
    }

    private func list(_ groups: [[BookRecord]]) -> some View {
        Form {
            if let message {
                Section { Text(message).font(.footnote).foregroundStyle(.secondary) }
            }
            ForEach(groups, id: \.first?.id) { group in
                Section {
                    ForEach(group) { book in
                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(book.title).lineLimit(2)
                                Text(details(book)).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if merging == book.id {
                                ProgressView()
                            } else {
                                Button("Оставить эту") { Task { await keep(book, of: group) } }
                                    .buttonStyle(.bordered)
                                    .disabled(merging != nil)
                            }
                        }
                    }
                } footer: {
                    Text("Остальные удалятся, а цитаты, закладки, место чтения, коллекции и отзыв переедут в оставленную.")
                }
            }
        }
        .formStyle(.grouped)
    }

    private func details(_ book: BookRecord) -> String {
        var parts = [book.format.rawValue.uppercased(), ByteCountFormatter.string(fromByteCount: Int64(book.fileSize), countStyle: .file)]
        if let offer = versions[book.id] {
            parts.insert(String(localized: "новая версия, \(offer.relation.summary)"), at: 0)
        } else if versions.values.contains(where: { $0.existing.id == book.id }) {
            parts.insert(String(localized: "прежняя версия"), at: 0)
        }
        if book.progression > 0.001 { parts.append(String(localized: "прочитано \(Int(book.progression * 100))%")) }
        if book.sourceURL != nil { parts.append(String(localized: "по ссылке")) }
        parts.append(String(localized: "добавлена \(book.addedAt.formatted(date: .abbreviated, time: .omitted))"))
        return parts.joined(separator: " · ")
    }

    private func keep(_ book: BookRecord, of group: [BookRecord]) async {
        merging = book.id
        defer { merging = nil }
        var moved = 0
        var lost = 0
        // Новая версия: её файл — прежней книге, остальные сливаются уже в неё.
        var survivor = book.id
        if let offer = versions[book.id] {
            do {
                lost += try await BookVersionUpdater(store: store).update(offer.existing.id, with: book.id).lostHighlights
                survivor = offer.existing.id
            } catch {
                message = "«\(book.title)»: \(error.localizedDescription)"
            }
        }
        for other in group where other.id != book.id && other.id != survivor {
            do {
                let result = try await BookMerger(store: store).merge(keep: survivor, remove: other.id)
                moved += result.movedHighlights
                lost += result.lostHighlights
            } catch {
                message = "«\(other.title)»: \(error.localizedDescription)"
            }
        }
        message = String(localized: "Оставлена «\(book.title)». Цитат перенесено: \(moved)") + (lost > 0 ? String(localized: ", не нашлось в тексте: \(lost).") : ".")
        onChange()
        await reload()
    }

    private func reload() async {
        let found = Duplicates.groups(await store.books())
        groups = found
        var pairs: [UUID: VersionOffer] = [:]
        for group in found {
            pairs.merge(await BookVersions.relations(in: group, store: store)) { first, _ in first }
        }
        versions = pairs
    }
}
