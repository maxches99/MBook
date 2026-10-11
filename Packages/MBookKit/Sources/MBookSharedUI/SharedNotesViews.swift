import MBookLibrary
import MBookReader
import Observation
import SwiftUI
import UniformTypeIdentifiers

extension UTType {
    /// Файл «книга с заметками» — `.mbookshare` (ADR-063). Объявлен в Info.plist
    /// приложений iOS и Mac как экспортируемый тип.
    public static let mbookShare = UTType(exportedAs: SharePackage.typeIdentifier)
}

/// «Поделиться книгой с заметками»: файл строится, когда его действительно берут
/// (AirDrop, «Сохранить в Файлы», Почта), а не при показе кнопки. Книга — вместе с
/// вашими цитатами, закладками и рукописными заметками; `includeBook: false` —
/// только заметки, для того, у кого книга уже есть.
public struct SharedBookItem: Transferable, Sendable {
    public let bookID: UUID
    public let store: LibraryStore
    public let includeBook: Bool

    public init(bookID: UUID, store: LibraryStore, includeBook: Bool = true) {
        self.bookID = bookID
        self.store = store
        self.includeBook = includeBook
    }

    public static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .mbookShare) { item in
            SentTransferredFile(try await SharedNotesExporter(store: item.store).write(bookID: item.bookID, includeBook: item.includeBook))
        }
    }
}

/// Кнопки «Поделиться» для карточки книги и меню: книга с заметками и только заметки.
public struct ShareWithNotesMenu: View {
    let record: BookRecord
    let store: LibraryStore

    public init(record: BookRecord, store: LibraryStore) {
        self.record = record
        self.store = store
    }

    public var body: some View {
        if !record.format.isAudio {
            ShareLink(
                item: SharedBookItem(bookID: record.id, store: store),
                preview: SharePreview(String(localized: "\(record.title) — с заметками"))
            ) {
                Label("Поделиться книгой с заметками", systemImage: "square.and.arrow.up.on.square")
            }
            ShareLink(
                item: SharedBookItem(bookID: record.id, store: store, includeBook: false),
                preview: SharePreview(String(localized: "\(record.title) — заметки"))
            ) {
                Label("Поделиться только заметками", systemImage: "quote.bubble")
            }
        }
    }
}

/// Присланные файлы `.mbookshare`: разобрать, сверить с полкой и спросить, что
/// делать. Файл может прийти из «Открыть в…», AirDrop, «Поделиться → MBook» или
/// перетаскивания — все пути кончаются уведомлением `sharePackageReceived`, как
/// импорт книг кончается `libraryBookImported` (ADR-048).
@MainActor
@Observable
public final class SharedNotesCenter {
    public private(set) var offer: SharedNotesOffer?
    public private(set) var isWorking = false
    /// Что сделано — показать в том же окне.
    public private(set) var report: String?
    public private(set) var errorMessage: String?
    /// Растёт после каждого применения — полке пора перечитаться.
    public private(set) var revision = 0

    private let store: LibraryStore
    private var queue: [URL] = []
    private var isDraining = false
    private var observer: NSObjectProtocol?

    public init(store: LibraryStore) {
        self.store = store
        observer = NotificationCenter.default.addObserver(forName: .sharePackageReceived, object: nil, queue: .main) { [weak self] note in
            guard let url = note.userInfo?["url"] as? URL else { return }
            MainActor.assumeIsolated { self?.receive(url) }
        }
    }

    public var isPresenting: Bool { offer != nil || report != nil || errorMessage != nil }

    public func receive(_ url: URL) {
        // Копия — сразу: входящие «Поделиться» убираются, как только импорт вернулся.
        do {
            queue.append(try SharedNotesImporter.stage(url))
        } catch {
            errorMessage = "\(url.lastPathComponent): \(error.localizedDescription)"
            return
        }
        guard !isDraining else { return }
        isDraining = true
        Task { await drain() }
    }

    private func drain() async {
        while !queue.isEmpty {
            // Пока окно занято предыдущим файлом, следующий ждёт.
            while isPresenting { try? await Task.sleep(for: .milliseconds(300)) }
            let url = queue.removeFirst()
            do {
                offer = try await SharedNotesImporter(store: store).inspect(url, staged: true)
            } catch {
                errorMessage = "\(url.lastPathComponent): \(error.localizedDescription)"
            }
        }
        isDraining = false
    }

    /// `asFriend` — заметки слоем друга: видны по мере чтения, без спойлеров (ADR-098).
    public func apply(_ choice: SharedNotesChoice, asFriend: Bool = false) async {
        guard let offer, !isWorking else { return }
        isWorking = true
        defer { isWorking = false }
        do {
            let result = try await SharedNotesImporter(store: store).apply(offer, choice: choice, asFriend: asFriend)
            self.offer = nil
            revision += 1
            report = Self.report(result, offer: offer)
        } catch {
            self.offer = nil
            SharedNotesImporter(store: store).discard(offer)
            errorMessage = error.localizedDescription
        }
    }

    /// «Не добавлять»: файл убирается, ничего не меняется.
    public func dismiss() {
        if let offer { SharedNotesImporter(store: store).discard(offer) }
        offer = nil
        report = nil
        errorMessage = nil
    }

    public func clearReport() {
        report = nil
        errorMessage = nil
    }

    static func report(_ result: SharedNotesResult, offer: SharedNotesOffer) -> String {
        var lines: [String] = []
        if result.addedBook { lines.append(String(localized: "Книга «\(result.book.title)» добавлена на полку")) }
        if result.layerID != nil {
            let name = offer.senderName.map { String(localized: "от \($0)") } ?? String(localized: "чужие")
            lines.append(String(localized: "Заметки (\(name)) в отдельном слое: \(result.added)"))
        }
        if result.friendLayerID != nil {
            let name = offer.senderName.map { String(localized: "от \($0)") } ?? String(localized: "чужие")
            lines.append(String(localized: "Пометки (\(name)) — по мере чтения, без спойлеров: \(result.added)"))
        }
        if result.lost > 0 {
            lines.append(String(localized: "Не нашлось места в тексте вашей копии: \(result.lost)"))
        }
        if lines.isEmpty { lines.append(String(localized: "Готово")) }
        return lines.joined(separator: "\n")
    }
}

extension View {
    /// Окно «Пришла книга с заметками». `suspended` — на экране другой лист или
    /// открыта книга: окно подождёт, пока читатель вернётся на полку.
    public func sharedNotesOffer(_ center: SharedNotesCenter?, suspended: Bool) -> some View {
        sheet(isPresented: Binding(
            get: { (center?.isPresenting ?? false) && !suspended },
            set: { if !$0, let center, !center.isWorking { center.dismiss() } }
        )) {
            if let center { SharedNotesSheet(center: center) }
        }
    }
}

struct SharedNotesSheet: View {
    let center: SharedNotesCenter
    /// Заметки — слоем друга с гейтом спойлеров (ADR-098).
    @State private var asFriend = false

    var body: some View {
        NavigationStack {
            Group {
                if let error = center.errorMessage {
                    Form { Section { Text(error) } }.formStyle(.grouped)
                } else if let report = center.report {
                    Form { Section { Text(report) } }.formStyle(.grouped)
                } else if let offer = center.offer {
                    question(offer)
                }
            }
            .navigationTitle(title)
            .inlineNavigationTitle()
            .toolbar {
                if center.report != nil || center.errorMessage != nil {
                    ToolbarItem(placement: .confirmationAction) { Button("Готово") { center.dismiss() } }
                } else {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Не добавлять") { center.dismiss() }.disabled(center.isWorking)
                    }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 340)
        #else
        .presentationDetents([.medium, .large])
        #endif
        .interactiveDismissDisabled(center.isWorking)
    }

    private var title: String {
        if center.errorMessage != nil { return String(localized: "Не получилось") }
        if center.report != nil { return String(localized: "Готово") }
        return String(localized: "Книга с заметками")
    }

    private func question(_ offer: SharedNotesOffer) -> some View {
        Form {
            Section {
                VStack(alignment: .leading, spacing: 4) {
                    Text(offer.title).font(.headline)
                    if !offer.authors.isEmpty { Text(offer.authors.joined(separator: ", ")).foregroundStyle(.secondary) }
                    Text(Self.summary(offer)).font(.footnote).foregroundStyle(.secondary)
                }
                if let existing = offer.existing {
                    Text(Self.existing(offer, existing))
                }
            } footer: {
                if offer.noteCount > 0 {
                    Text("Заметки лягут отдельным слоем: их можно скрыть, удалить или перенести в свои — ваши цитаты и закладки при этом не меняются.")
                }
            }
            if offer.highlights + offer.bookmarks > 0 {
                Section {
                    Toggle("По мере чтения, без спойлеров", isOn: $asFriend)
                } footer: {
                    Text("Цитаты и заметки появятся на полях, только когда вы дочитаете до их места, — как пометки друга в книжном клубе. Рукописные заметки так не переносятся.")
                }
            }
            Section {
                ForEach(offer.choices) { choice in
                    Button {
                        Task { await center.apply(choice, asFriend: asFriend) }
                    } label: {
                        Text(Self.title(choice, offer))
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .fontWeight(choice == offer.choices.first ? .semibold : .regular)
                    .disabled(center.isWorking)
                }
                if offer.choices.isEmpty {
                    Text("Книги нет ни в файле, ни на полке — добавьте её и откройте файл ещё раз.")
                        .foregroundStyle(.secondary)
                }
            } footer: {
                if center.isWorking { ProgressView() }
            }
        }
        .formStyle(.grouped)
    }

    static func summary(_ offer: SharedNotesOffer) -> String {
        var parts: [String] = []
        if let name = offer.senderName { parts.append(String(localized: "от \(name)")) }
        if offer.highlights > 0 { parts.append(String(localized: "цитат: \(offer.highlights)")) }
        if offer.bookmarks > 0 { parts.append(String(localized: "закладок: \(offer.bookmarks)")) }
        if offer.inks > 0 { parts.append(String(localized: "рукописных: \(offer.inks)")) }
        if offer.noteCount == 0 { parts.append(String(localized: "без заметок")) }
        return parts.joined(separator: " · ")
    }

    static func existing(_ offer: SharedNotesOffer, _ existing: BookRecord) -> String {
        switch offer.relation {
        case .same?:
            return String(localized: "Эта книга уже есть на полке — копия не нужна, можно добавить только заметки.")
        case let relation?:
            return String(localized: "На полке уже есть «\(existing.title)» — файл другой (\(relation.summary)). Заметки ищутся по тексту; что не найдётся, будет в отчёте.")
        case nil:
            return String(localized: "На полке уже есть «\(existing.title)». Заметки ищутся по тексту вашей копии.")
        }
    }

    static func title(_ choice: SharedNotesChoice, _ offer: SharedNotesOffer) -> String {
        switch choice {
        case .notesOnExisting: String(localized: "Добавить только заметки")
        case .bookWithNotes: offer.existing == nil
            ? String(localized: "Добавить книгу и заметки")
            : String(localized: "Добавить ещё и как отдельную книгу")
        case .bookOnly: String(localized: "Только книга, без заметок")
        }
    }
}

/// Слои чужих заметок одной книги: показать или скрыть, перенести в свои, удалить.
public struct NotesLayersView: View {
    let record: BookRecord
    let store: LibraryStore
    var onChange: () -> Void = {}

    @State private var layers: [NotesLayer] = []
    @State private var outline: BookOutline?
    @State private var message: String?
    @State private var deleting: NotesLayer?
    @Environment(\.dismiss) private var dismiss

    public init(record: BookRecord, store: LibraryStore, onChange: @escaping () -> Void = {}) {
        self.record = record
        self.store = store
        self.onChange = onChange
    }

    public var body: some View {
        List {
            if layers.isEmpty {
                ContentUnavailableView(
                    String(localized: "Чужих заметок нет"),
                    systemImage: "quote.bubble",
                    description: Text("Когда вам пришлёт книгу с заметками, они появятся здесь отдельным слоем.")
                )
            }
            ForEach(layers) { layer in
                Section {
                    Toggle("Показывать в книге", isOn: Binding(
                        get: { !layer.isHidden },
                        set: { shown in
                            Task {
                                try? await store.setLayer(layer.id, hidden: !shown, for: record.id)
                                await reload()
                            }
                        }
                    ))
                    Button("Перенести в мои заметки", systemImage: "square.and.arrow.down") {
                        Task {
                            let added = (try? await store.adoptLayer(layer.id, for: record.id)) ?? 0
                            message = added > 0
                                ? String(localized: "В ваши заметки добавлено: \(added)")
                                : String(localized: "Всё это у вас уже есть")
                            onChange()
                        }
                    }
                    Button("Удалить слой", systemImage: "trash", role: .destructive) { deleting = layer }
                    ForEach(layer.sortedHighlights) { highlight in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(chapter(highlight.spineIndex)).font(.caption).foregroundStyle(.secondary)
                            Text(highlight.text).font(.callout).lineLimit(4)
                            if let note = highlight.note, !note.isEmpty {
                                Label(note, systemImage: "square.and.pencil").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    ForEach(layer.sortedBookmarks) { bookmark in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(chapter(bookmark.spineIndex)).font(.caption).foregroundStyle(.secondary)
                            Label(bookmark.preview, systemImage: "bookmark").font(.callout).lineLimit(3)
                            if let note = bookmark.note, !note.isEmpty {
                                Label(note, systemImage: "square.and.pencil").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    ForEach(layer.sortedInks) { ink in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(chapter(ink.spineIndex)).font(.caption).foregroundStyle(.secondary)
                            Label("«\(ink.text)»", systemImage: "pencil.tip").font(.callout).lineLimit(3)
                        }
                    }
                } header: {
                    Text(layer.title)
                } footer: {
                    Text("\(layer.importedAt.formatted(date: .abbreviated, time: .omitted)) · \(layer.count)")
                }
            }
            if let message { Section { Text(message).font(.footnote) } }
        }
        .navigationTitle("Заметки других")
        .inlineNavigationTitle()
        .confirmationDialog(
            "Удалить слой?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
            titleVisibility: .visible, presenting: deleting
        ) { layer in
            Button("Удалить «\(layer.title)»", role: .destructive) {
                Task {
                    try? await store.removeLayer(layer.id, for: record.id)
                    await reload()
                    onChange()
                }
            }
        } message: { _ in
            Text("Ваши собственные заметки не тронутся.")
        }
        .task { await reload() }
    }

    private func reload() async {
        layers = await store.layers(for: record.id)
        if outline == nil { outline = await store.outline(for: record.id) }
    }

    private func chapter(_ spine: Int) -> String {
        outline?.chapters.last { $0.spineIndex <= spine }?.title ?? String(localized: "Глава \(spine + 1)")
    }
}

/// Имя, которое подпишет ваши заметки в присланном файле.
public struct SharingSettingsSection: View {
    @State private var name = SharingProfile.senderName() ?? ""

    public init() {}

    public var body: some View {
        Section {
            TextField("Ваше имя", text: $name)
                .onChange(of: name) { _, value in SharingProfile.setSenderName(value) }
        } header: {
            Text("Обмен заметками")
        } footer: {
            Text("Необязательно. Когда вы делитесь книгой с заметками, получатель увидит ваши цитаты и закладки отдельным слоем «от вашего имени».")
        }
    }
}
