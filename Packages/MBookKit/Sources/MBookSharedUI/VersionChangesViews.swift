import Foundation
import MBookDomain
import MBookLibrary
import MBookReader
import SwiftUI

// «Что изменилось в новой версии» (ADR-111): поповер «было» у полосы на полях,
// лист в читалке с лентой изменений, «‹ изменение 3 из 12 ›» над подвалом и блок в
// карточке книги. Одни и те же вьюхи на iOS и Mac.

enum VersionChangeText {
    /// Текст с подсвеченными кусками: вставленное — зелёной подложкой, удалённое —
    /// красной и зачёркнутым.
    static func attributed(_ text: String, marks: [NSRange], removed: Bool) -> AttributedString {
        let ns = text as NSString
        var result = AttributedString()
        var cursor = 0
        for mark in marks.sorted(by: { $0.location < $1.location }) where mark.location >= cursor && NSMaxRange(mark) <= ns.length {
            if mark.location > cursor {
                result += AttributedString(ns.substring(with: NSRange(location: cursor, length: mark.location - cursor)))
            }
            var piece = AttributedString(ns.substring(with: mark))
            piece.backgroundColor = removed ? Color.red.opacity(0.22) : Color.green.opacity(0.25)
            if removed { piece.strikethroughStyle = .single }
            result += piece
            cursor = NSMaxRange(mark)
        }
        if cursor < ns.length { result += AttributedString(ns.substring(from: cursor)) }
        return result
    }

    static func title(_ kind: VersionParagraphChange.Kind?) -> String {
        switch kind {
        case .modified?: String(localized: "Абзац изменён")
        case .rewritten?: String(localized: "Абзац переписан")
        case .inserted?: String(localized: "Новый абзац")
        case .deleted?: String(localized: "Абзац удалён")
        case .minor?: String(localized: "Мелкая правка")
        case nil: String(localized: "Новая глава")
        }
    }
}

/// Поповер у полосы: что было на этом месте в прежней версии.
public struct VersionChangePopover: View {
    let change: VersionParagraphChange?
    let onNext: (() -> Void)?

    public init(change: VersionParagraphChange?, onNext: (() -> Void)? = nil) {
        self.change = change
        self.onNext = onNext
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Text(VersionChangeText.title(change?.kind)).font(.headline)
                if let change, change.kind != .inserted, let old = change.old {
                    Text("Было:").font(.caption).foregroundStyle(.secondary)
                    Text(VersionChangeText.attributed(old, marks: change.oldMarks.map { NSRange(location: $0.start, length: $0.length) },
                                                      removed: true))
                        .textSelection(.enabled)
                } else if change == nil {
                    Text("Этой главы не было в прежней версии.").foregroundStyle(.secondary)
                } else {
                    Text("Этого абзаца не было в прежней версии.").foregroundStyle(.secondary)
                }
                if let onNext {
                    Button("Следующее изменение", action: onNext).font(.callout)
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// «‹ Изменение 3 из 12 › ×» над подвалом, пока читают изменения.
public struct VersionChangeNavigator: View {
    let model: ReaderViewModel

    public init(model: ReaderViewModel) {
        self.model = model
    }

    public var body: some View {
        HStack(spacing: 14) {
            Button { Task { await model.goToAdjacentChange(forward: false) } } label: { Image(systemName: "chevron.left") }
                .accessibilityLabel("Предыдущее изменение")
            if let position = model.changePosition {
                Text(position.index > 0 ? String(localized: "Изменение \(position.index) из \(position.count)")
                     : String(localized: "Изменений: \(position.count)"))
                    .font(.footnote.monospacedDigit())
            }
            Button { Task { await model.goToAdjacentChange(forward: true) } } label: { Image(systemName: "chevron.right") }
                .accessibilityLabel("Следующее изменение")
            Button { model.versionChanges.isNavigating = false } label: { Image(systemName: "xmark") }
                .accessibilityLabel("Закончить просмотр изменений")
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(.regularMaterial, in: Capsule())
    }
}

/// Лист «Что изменилось» в читалке: сводка, настройки пометок, лента изменений.
public struct VersionChangesReaderSheet: View {
    @Bindable var changes: VersionChangesReader
    let model: ReaderViewModel
    let onClose: () -> Void
    @State private var feed: [VersionFeedItem]?
    @State private var confirmsForget = false

    public init(model: ReaderViewModel, onClose: @escaping () -> Void) {
        self.model = model
        changes = model.versionChanges
        self.onClose = onClose
    }

    public var body: some View {
        NavigationStack {
            List {
                if let diff = changes.diff {
                    Section {
                        Text(diff.headline).font(.headline)
                        ForEach(diff.details, id: \.self) { Text($0).font(.callout) }
                    } footer: {
                        Text("Сравнение с прежней версией от \(diff.createdAt.formatted(date: .abbreviated, time: .omitted)).")
                    }
                    Section {
                        Button {
                            onClose()
                            Task { await model.goToFirstChange() }
                        } label: { Label("Читать с первого изменения", systemImage: "arrow.right.to.line") }
                            .disabled(changes.stops.isEmpty)
                        Toggle("Пометки на полях", isOn: $changes.showsMarks)
                        Toggle("Мелкие правки (пунктуация)", isOn: $changes.showsMinor)
                    }
                    feedSection
                    if !diff.removed.isEmpty {
                        Section("Удалённые главы") {
                            ForEach(diff.removed) { chapter in
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(chapter.title.isEmpty ? String(localized: "Глава \(chapter.oldSpine + 1)") : chapter.title)
                                    Text(chapter.preview).font(.caption).foregroundStyle(.secondary).lineLimit(3)
                                }
                            }
                        }
                    }
                    Section {
                        Button("Убрать пометки об изменениях", role: .destructive) { confirmsForget = true }
                    }
                } else {
                    Text("Сведений об изменениях нет.").foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Что изменилось")
            .inlineNavigationTitle()
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Готово", action: onClose) } }
            .task(id: changes.showsMinor) { feed = await model.changeFeed() }
            .confirmationDialog("Убрать пометки об изменениях?", isPresented: $confirmsForget, titleVisibility: .visible) {
                Button("Убрать", role: .destructive) {
                    Task { await changes.forget() }
                    onClose()
                }
            } message: {
                Text("Сводка и полосы на полях пропадут. Текст книги и ваши цитаты не изменятся.")
            }
        }
        #if os(macOS)
        .frame(minWidth: 520, minHeight: 560)
        #endif
    }

    @ViewBuilder
    private var feedSection: some View {
        Section("Только изменения") {
            if let feed {
                if feed.isEmpty { Text("Нечего показать.").foregroundStyle(.secondary) }
                ForEach(feed) { item in
                    Button {
                        onClose()
                        model.versionChanges.isNavigating = true
                        Task { await model.go(toChange: item.stop) }
                    } label: {
                        VersionFeedRow(item: item)
                    }
                    .buttonStyle(.plain)
                }
            } else {
                ProgressView()
            }
        }
    }
}

struct VersionFeedRow: View {
    let item: VersionFeedItem

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(item.chapterTitle).font(.caption.weight(.semibold)).lineLimit(1)
                Spacer()
                Text(VersionChangeText.title(item.kind)).font(.caption).foregroundStyle(.secondary)
            }
            if let before = item.before {
                Text(before).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            if !item.text.isEmpty {
                Text(VersionChangeText.attributed(item.text, marks: item.kind == .rewritten ? [] : item.marks, removed: false))
                    .font(.callout).lineLimit(8)
            }
            if let old = item.old {
                Text("Было: ").font(.caption).foregroundStyle(.secondary)
                    + Text(VersionChangeText.attributed(old, marks: item.kind == .rewritten ? [] : item.oldMarks, removed: true)).font(.caption)
            }
            if let after = item.after {
                Text(after).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }
}

// MARK: - Карточка книги

/// Блок «Что изменилось в новой версии» — в карточке книги (iOS) и в листе (Mac).
public struct VersionChangesSection: View {
    let record: BookRecord
    let store: LibraryStore
    /// Открыть книгу на этом месте.
    let onGo: (ReadingLocator) -> Void
    @State private var changes: BookVersionChanges?

    public init(record: BookRecord, store: LibraryStore, onGo: @escaping (ReadingLocator) -> Void) {
        self.record = record
        self.store = store
        self.onGo = onGo
    }

    public var body: some View {
        Group {
            if let diff = changes?.diff {
                Section {
                    Text(diff.headline).font(.subheadline.weight(.semibold))
                    ForEach(diff.details, id: \.self) { Text($0).font(.callout) }
                    if let first = Self.firstChange(diff) {
                        Button {
                            onGo(first)
                        } label: { Label("Читать с первого изменения", systemImage: "arrow.right.to.line") }
                    }
                    ForEach(diff.chapters.filter { $0.kind != .minor }) { chapter in
                        Button {
                            onGo(ReadingLocator(spineIndex: chapter.spine, characterOffset: chapter.paragraphs.first { !$0.isMinor }?.start ?? 0))
                        } label: {
                            HStack {
                                Text(chapter.title.isEmpty ? String(localized: "Глава \(chapter.spine + 1)") : chapter.title).lineLimit(1)
                                Spacer()
                                Text(Self.label(chapter)).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                } header: {
                    Text("Что изменилось в новой версии")
                }
            }
        }
        .task(id: record.contentHash) { changes = await store.versionChanges(for: record.id) }
        .onReceive(NotificationCenter.default.publisher(for: .bookVersionChangesUpdated)) { note in
            guard note.userInfo?["bookID"] as? UUID == record.id else { return }
            Task { changes = await store.versionChanges(for: record.id) }
        }
    }

    static func firstChange(_ diff: VersionDiff) -> ReadingLocator? {
        for chapter in diff.chapters.sorted(by: { $0.spine < $1.spine }) where chapter.kind != .minor {
            if chapter.kind == .added { return ReadingLocator(spineIndex: chapter.spine, characterOffset: 0) }
            if let change = chapter.paragraphs.first(where: { !$0.isMinor }) {
                return ReadingLocator(spineIndex: chapter.spine, characterOffset: change.start)
            }
        }
        return nil
    }

    static func label(_ chapter: VersionChapterChange) -> String {
        let percent = max(Int((chapter.share * 100).rounded()), 1)
        switch chapter.kind {
        case .added: return String(localized: "новая")
        case .rewritten: return String(localized: "переписана, \(percent)%")
        case .changed where chapter.share > 0: return String(localized: "правки, \(percent)%")
        case .changed: return chapter.moved ? String(localized: "переставлена") : String(localized: "переименована")
        case .minor: return String(localized: "мелкие правки")
        }
    }
}

/// Лист с тем же блоком — для Mac (из контекстного меню книги).
public struct VersionChangesBookSheet: View {
    let record: BookRecord
    let store: LibraryStore
    let onGo: (ReadingLocator) -> Void
    @Environment(\.dismiss) private var dismiss

    public init(record: BookRecord, store: LibraryStore, onGo: @escaping (ReadingLocator) -> Void) {
        self.record = record
        self.store = store
        self.onGo = onGo
    }

    public var body: some View {
        NavigationStack {
            Form {
                VersionChangesSection(record: record, store: store) { locator in
                    dismiss()
                    onGo(locator)
                }
                Section {
                    Text("Сводка появляется после обновления книги новой версией — по ссылке или файлом. В книге изменённые абзацы отмечены полосой на полях.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            .navigationTitle(record.title)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Готово") { dismiss() } } }
        }
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 420)
        #endif
    }
}


/// Пометка у цитаты в списке: в новой версии книги её текста нет (ADR-111).
public struct HighlightVersionLabel: View {
    let note: HighlightVersionNote?

    public init(_ note: HighlightVersionNote?) {
        self.note = note
    }

    public var body: some View {
        if let note {
            Label(note == .removed ? String(localized: "Текст удалён в новой версии") : String(localized: "Текст изменён в новой версии"),
                  systemImage: "exclamationmark.triangle")
                .font(.caption)
                .foregroundStyle(.orange)
        }
    }
}
