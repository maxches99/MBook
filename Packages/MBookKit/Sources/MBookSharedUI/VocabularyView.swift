import MBookLibrary
import SwiftUI

/// «Словарик» всей библиотеки — отдельный экран, как «Статистика».
public struct VocabularyScreen: View {
    let store: LibraryStore
    var isEmbedded = false
    let onOpen: ((VocabularyController.Entry) -> Void)?
    @Environment(\.dismiss) private var dismiss

    public init(store: LibraryStore, isEmbedded: Bool = false, onOpen: ((VocabularyController.Entry) -> Void)? = nil) {
        self.store = store
        self.isEmbedded = isEmbedded
        self.onOpen = onOpen
    }

    public var body: some View {
        NavigationStack {
            VocabularyList(store: store, bookID: nil, onOpen: onOpen.map { open in
                { entry in
                    if !isEmbedded { dismiss() }
                    open(entry)
                }
            })
            .navigationTitle("Словарик")
            .inlineNavigationTitle()
            .toolbar {
                if !isEmbedded {
                    ToolbarItem(placement: .confirmationAction) { Button("Готово") { dismiss() } }
                }
            }
        }
    }
}

/// Список слов: поиск, «на сегодня» с повторением, экспорт в Anki, карточка
/// слова с переводом. Один и тот же в навигаторе книги (слова этой книги) и на
/// общем экране; навигации не требует — подробности открываются листом.
public struct VocabularyList: View {
    @State private var controller: VocabularyController
    let onOpen: ((VocabularyController.Entry) -> Void)?
    @State private var query = ""
    @State private var selected: VocabularyController.Entry?
    @State private var reviewing = false
    @State private var ankiFile: URL?

    public init(store: LibraryStore, bookID: UUID?, onOpen: ((VocabularyController.Entry) -> Void)? = nil) {
        _controller = State(wrappedValue: VocabularyController(store: store, bookID: bookID))
        self.onOpen = onOpen
    }

    private var isLibrary: Bool { controller.bookID == nil }

    public var body: some View {
        List {
            if controller.isLoaded, controller.entries.isEmpty {
                ContentUnavailableView(
                    String(localized: "Слов пока нет"),
                    systemImage: "character.book.closed",
                    description: Text("Посмотрите слово в словаре или переводе из меню выделения — оно попадёт сюда вместе с предложением. Или выберите «В словарик».")
                )
                .listRowBackground(Color.clear)
            } else if controller.isLoaded {
                header
                Section {
                    ForEach(controller.filtered(query)) { entry in
                        Button { selected = entry } label: { VocabularyRow(entry: entry, showsBook: isLibrary) }
                            .buttonStyle(.plain)
                            .contextMenu {
                                if let onOpen { Button("Открыть в книге", systemImage: "book") { onOpen(entry) } }
                                Button("Удалить", systemImage: "trash", role: .destructive) {
                                    Task { await controller.delete([entry.id]) }
                                }
                            }
                    }
                    .onDelete { offsets in
                        let list = controller.filtered(query)
                        let ids = Set(offsets.map { list[$0].id })
                        Task { await controller.delete(ids) }
                    }
                }
            }
        }
        .task { await controller.load() }
        // Слово добавили в читалке или пришло синхронизацией.
        .onReceive(NotificationCenter.default.publisher(for: .libraryBookStateChanged)) { note in reloadIfMine(note) }
        .onReceive(NotificationCenter.default.publisher(for: .syncDidUpdateBook)) { note in reloadIfMine(note) }
        .task(id: controller.entries.map(\.word)) { ankiFile = controller.ankiFile() }
        .sheet(item: $selected) { entry in
            VocabularyWordSheet(controller: controller, entryID: entry.id, onOpen: onOpen.map { open in
                { entry in
                    selected = nil
                    open(entry)
                }
            })
        }
        .sheet(isPresented: $reviewing) { VocabularyReviewSheet(controller: controller) }
    }

    private func reloadIfMine(_ note: Notification) {
        guard let bookID = controller.bookID else {
            Task { await controller.load() }
            return
        }
        if note.userInfo?["bookID"] as? UUID == bookID { Task { await controller.load() } }
    }

    private var header: some View {
        Section {
            let due = controller.dueToday().count
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("На сегодня: \(due)").font(.headline)
                    Text("Всего слов: \(controller.entries.count)").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Повторить слова") { reviewing = true }
                    .buttonStyle(.borderedProminent)
                    .disabled(due == 0)
            }
            TextField("Найти слово", text: $query)
                .textFieldStyle(.roundedBorder)
            if let ankiFile {
                ShareLink(item: ankiFile) {
                    Label("Экспорт в Anki", systemImage: "square.and.arrow.up")
                }
            }
        } footer: {
            Text("Файл для Anki: слово, предложение с выделенным словом, перевод, книга. В Anki — «Файл → Импорт».")
        }
    }
}

struct VocabularyRow: View {
    let entry: VocabularyController.Entry
    let showsBook: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Text(entry.word.term).font(.headline)
                if let translation = entry.word.translation {
                    Text("— \(translation)").foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                if entry.word.card.isDue(on: Date()) {
                    Circle().fill(.orange).frame(width: 7, height: 7).accessibilityLabel("На сегодня")
                }
            }
            Text(VocabularyText.context(entry.word, lead: 50)).font(.callout).lineLimit(3)
            if showsBook {
                Text(entry.book.title).font(.caption).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }
}

enum VocabularyText {
    /// Предложение с выделенным словом. С `lead` — начало обрезается так, чтобы
    /// перед словом было не больше `lead` знаков: в списке в три строки слово
    /// из конца длинного предложения иначе не видно.
    static func context(_ word: VocabularyWord, lead: Int? = nil) -> AttributedString {
        var context = word.context
        var range = word.termRangeInContext
        if let lead, let found = range, found.location > lead {
            let string = context as NSString
            var start = found.location - lead
            while start < found.location, string.character(at: start - 1) != 0x20 { start += 1 }
            context = "…" + string.substring(from: start)
            range = NSRange(location: found.location - start + 1, length: found.length)
        }
        var text = AttributedString(context)
        guard let range, let bounds = Range(range, in: context),
              let lower = AttributedString.Index(bounds.lowerBound, within: text),
              let upper = AttributedString.Index(bounds.upperBound, within: text) else { return text }
        text[lower..<upper].inlinePresentationIntent = .stronglyEmphasized
        return text
    }
}

// MARK: - Карточка слова

struct VocabularyWordSheet: View {
    let controller: VocabularyController
    let entryID: UUID
    let onOpen: ((VocabularyController.Entry) -> Void)?
    @State private var translation = ""
    @State private var translating: String?
    @State private var dictionaryTerm: DictionaryTerm?
    /// Офлайн-словари (ADR-086): статья — переводом по «В словарик».
    @State private var offlineTerm: DictionaryTerm?
    @Environment(\.dismiss) private var dismiss

    struct DictionaryTerm: Identifiable {
        let term: String
        var id: String { term }
    }

    var body: some View {
        NavigationStack {
            if let entry = controller.entry(entryID) {
                form(entry)
            } else {
                ContentUnavailableView(String(localized: "Слово удалено"), systemImage: "trash")
            }
        }
        .modifier(SystemTranslation(text: $translating) { text in
            translation = text
            save()
        })
        #if canImport(UIKit)
        .sheet(item: $dictionaryTerm) { item in DictionarySheet(term: item.term) }
        #endif
        .sheet(item: $offlineTerm) { item in
            DictionaryLookupView(
                term: item.term, language: controller.entry(entryID)?.word.language,
                onAddWord: { summary, _ in
                    translation = summary
                    save()
                }
            )
            #if os(macOS)
            .frame(minWidth: 420, minHeight: 460)
            #else
            .presentationDetents([.medium, .large])
            #endif
        }
        .onAppear { translation = controller.entry(entryID)?.word.translation ?? "" }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 440)
        #endif
    }

    private func form(_ entry: VocabularyController.Entry) -> some View {
        Form {
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    Text(entry.word.term).font(.title.bold())
                    Text(VocabularyText.context(entry.word)).font(.body)
                    Text(entry.book.title).font(.caption).foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)
            }
            Section {
                TextField("Перевод или определение", text: $translation, axis: .vertical)
                    .onSubmit(save)
                HStack {
                    Button("Словарь", systemImage: "character.book.closed") { lookUp(entry.word.term) }
                    Spacer()
                    if SystemTranslation.isAvailable {
                        Button("Перевести", systemImage: "translate") { translating = entry.word.term }
                    }
                }
                .buttonStyle(.borderless)
            } header: {
                Text("Перевод")
            } footer: {
                Text("В листе перевода «Заменить переводом» впишет его сюда.")
            }
            Section {
                LabeledContent("Добавлено", value: entry.word.createdAt.formatted(date: .abbreviated, time: .omitted))
                if let due = entry.word.card.due, !entry.word.card.isNew {
                    LabeledContent("Следующее повторение", value: due.formatted(date: .abbreviated, time: .omitted))
                    LabeledContent("Вспомнили подряд", value: "\(entry.word.card.repetitions)")
                }
                if let language = entry.word.language {
                    LabeledContent("Язык книги", value: Locale.current.localizedString(forIdentifier: language) ?? language)
                }
            }
            Section {
                if let onOpen {
                    Button("Открыть в книге", systemImage: "book") {
                        save()
                        onOpen(entry)
                    }
                }
                Button("Удалить из словарика", systemImage: "trash", role: .destructive) {
                    Task {
                        await controller.delete([entry.id])
                        dismiss()
                    }
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Слово")
        .inlineNavigationTitle()
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Готово") {
                    save()
                    dismiss()
                }
            }
        }
    }

    private func save() {
        guard let entry = controller.entry(entryID), (entry.word.translation ?? "") != translation.trimmingCharacters(in: .whitespacesAndNewlines) else { return }
        Task { await controller.setTranslation(translation, for: entry) }
    }

    private func lookUp(_ term: String) {
        if DictionaryCenter.shared.hasEnabled {
            offlineTerm = DictionaryTerm(term: term)
            return
        }
        #if os(macOS)
        SystemDictionary.open(term)
        #else
        dictionaryTerm = DictionaryTerm(term: term)
        #endif
    }
}

// MARK: - Повторение

/// Карточки: слово → «Показать» → предложение и перевод → «Помню» / «Не помню».
/// Забытое возвращается в конец очереди этого захода.
struct VocabularyReviewSheet: View {
    let controller: VocabularyController
    @State private var queue: [UUID] = []
    @State private var revealed = false
    @State private var done = 0
    @State private var started = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(spacing: 20) {
                if let id = queue.first, let entry = controller.entry(id) {
                    Text("Осталось: \(queue.count)").font(.caption).foregroundStyle(.secondary)
                    card(entry)
                    Spacer(minLength: 0)
                    buttons(entry)
                } else if started {
                    ContentUnavailableView(
                        String(localized: "На сегодня всё"),
                        systemImage: "checkmark.circle",
                        description: Text("Повторено слов: \(done). Следующие карточки появятся, когда подойдёт их срок.")
                    )
                }
            }
            .padding()
            .navigationTitle("Повторение")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Готово") { dismiss() } }
            }
        }
        .onAppear {
            guard !started else { return }
            queue = controller.dueToday().map(\.id)
            started = true
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 420)
        #endif
    }

    private func card(_ entry: VocabularyController.Entry) -> some View {
        VStack(spacing: 14) {
            Text(entry.word.term).font(.largeTitle.bold()).multilineTextAlignment(.center)
            if revealed {
                if let translation = entry.word.translation {
                    Text(translation).font(.title3).multilineTextAlignment(.center)
                }
                Text(VocabularyText.context(entry.word)).font(.body).multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
                Text(entry.book.title).font(.caption).foregroundStyle(.tertiary)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(24)
        .background(RoundedRectangle(cornerRadius: 16).fill(Color.platformSecondaryBackground))
        .contentShape(Rectangle())
        .onTapGesture { withAnimation { revealed = true } }
    }

    @ViewBuilder
    private func buttons(_ entry: VocabularyController.Entry) -> some View {
        if revealed {
            HStack(spacing: 12) {
                Button {
                    answer(entry, .forgot)
                } label: {
                    Text("Не помню").frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .tint(.red)
                Button {
                    answer(entry, .remembered)
                } label: {
                    Text("Помню").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(.green)
            }
            .controlSize(.large)
        } else {
            Button {
                withAnimation { revealed = true }
            } label: {
                Text("Показать").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .keyboardShortcut(.space, modifiers: [])
        }
    }

    private func answer(_ entry: VocabularyController.Entry, _ grade: ReviewGrade) {
        revealed = false
        queue.removeFirst()
        if grade == .forgot { queue.append(entry.id) } else { done += 1 }
        Task { await controller.review(entry, grade) }
    }
}
