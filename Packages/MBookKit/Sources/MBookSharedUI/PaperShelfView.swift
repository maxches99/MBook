import MBookLibrary
import Observation
import SwiftUI

/// Бумажная полка (ADR-119) для интерфейса: книги, обложки, электронные копии.
/// Список меняется и без экрана — сессия записалась, пришло с другого устройства, —
/// поэтому модель слушает `paperBooksChanged`.
@MainActor
@Observable
public final class PaperShelfModel {
    public private(set) var books: [PaperBook] = []
    public private(set) var covers: [UUID: CGImage] = [:]
    /// Электронные книги полки по хешу файла — для связи «есть электронная копия».
    public private(set) var ebooks: [String: BookRecord] = [:]
    public var errorMessage: String?

    public let store: LibraryStore
    private var observer: (any NSObjectProtocol)?
    private var loading: Set<UUID> = []

    public init(store: LibraryStore) {
        self.store = store
        observer = NotificationCenter.default.addObserver(forName: .paperBooksChanged, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in await self?.refresh() }
        }
    }

    public func book(_ id: UUID) -> PaperBook? { books.first { $0.id == id } }

    public func ebook(for book: PaperBook) -> BookRecord? { book.ebookHash.flatMap { ebooks[$0] } }

    public func refresh() async {
        books = await store.paperBooks()
        let records = await store.books()
        ebooks = Dictionary(records.map { ($0.contentHash, $0) }, uniquingKeysWith: { first, _ in first })
        for book in books where covers[book.id] == nil && !loading.contains(book.id) {
            if let data = await store.paperCover(book.id), let image = WishlistModel.image(data) {
                covers[book.id] = image
            } else if let url = book.coverURL, url.scheme?.hasPrefix("http") == true {
                // Обложка с другого устройства или из каталога: адрес есть, картинки ещё нет.
                loading.insert(book.id)
                Task { await loadCover(book.id, from: url) }
            }
        }
    }

    @discardableResult
    public func save(_ book: PaperBook, cover: Data? = nil) async -> PaperBook? {
        do {
            if let cover {
                await store.setPaperCover(book.id, data: cover)
                covers[book.id] = WishlistModel.image(cover)
            }
            let saved = try await store.savePaperBook(book)
            await refresh()
            return saved
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }

    public func delete(_ ids: Set<UUID>) async {
        do {
            try await store.deletePaperBooks(ids)
        } catch {
            errorMessage = error.localizedDescription
        }
        for id in ids {
            covers[id] = nil
            if PaperReadingCenter.shared.isActive(id) { PaperReadingCenter.shared.discard() }
        }
        await refresh()
        await PaperLoanReminders.refresh(store)
    }

    /// Изменить книгу на месте: страница, отметка «прочитана», связь.
    public func update(_ id: UUID, _ change: @escaping @Sendable (inout PaperBook) -> Void) async {
        do {
            _ = try await store.updatePaperBook(id, change)
        } catch {
            errorMessage = error.localizedDescription
        }
        await refresh()
    }

    public func lend(_ id: UUID, to borrower: String, at date: Date, remindAfterWeeks weeks: Int?) async {
        guard let book = book(id) else { return }
        if weeks != nil { _ = await QuoteDigestNotifier.requestPermission() }
        let lent = PaperLoans.lend(book, to: borrower, at: date, remindAfterWeeks: weeks)
        await update(id) { $0.loans = lent.loans }
        await PaperLoanReminders.refresh(store)
    }

    public func markReturned(_ id: UUID) async {
        guard let book = book(id) else { return }
        let returned = PaperLoans.markReturned(book)
        await update(id) { $0.loans = returned.loans }
        await PaperLoanReminders.refresh(store)
    }

    public func setFinished(_ id: UUID, _ finished: Bool) async {
        let now = Date()
        await update(id) { book in
            book.finishedAt = finished ? now : nil
            if finished, let count = book.pageCount {
                book.currentPage = count
                book.pageUpdatedAt = now
            }
        }
    }

    /// Перенести закладку: «я на такой-то странице».
    public func setPage(_ id: UUID, page: Int?) async {
        let now = Date()
        await update(id) { book in
            book.currentPage = page
            book.pageUpdatedAt = now
            if book.startedAt == nil, (page ?? 0) > 0 { book.startedAt = now }
        }
    }

    public func unlink(_ id: UUID) async {
        guard let book = book(id) else { return }
        let unlinked = PaperBooks.unlink(book)
        await update(id) { book in
            book.ebookHash = nil
            book.unlinkedHashes = unlinked.unlinkedHashes
        }
    }

    public func record(_ session: ReadingSession, title: String) async {
        do {
            _ = try await store.recordPaperSession(session)
            PaperReadingCenter.announce(session, title: title, store: store)
        } catch {
            errorMessage = error.localizedDescription
        }
        await refresh()
    }

    public func sessions(_ id: UUID) async -> [ReadingSession] {
        await store.paperSessions(id).sorted { $0.startedAt > $1.startedAt }
    }

    public func deleteSession(_ id: UUID) async {
        await store.deletePaperSession(id)
        Task { await WidgetPublisher.publish(store) }
    }

    private func loadCover(_ id: UUID, from url: URL) async {
        defer { loading.remove(id) }
        guard let (data, _) = try? await URLSession.shared.data(from: url), let image = WishlistModel.image(data) else { return }
        await store.setPaperCover(id, data: data)
        covers[id] = image
    }
}

/// Бумажная полка: читаю, выданы, не начатые, прочитанные. Без своего стека
/// навигации: на iPhone живёт внутри полки (отбор), на iPad и Mac — в разделе
/// боковой панели.
public struct PaperShelfView: View {
    @State private var model: PaperShelfModel
    @State private var center = PaperReadingCenter.shared
    @State private var adding: PaperAddKind?
    @State private var showsTimer = false
    @State private var deleting: PaperBook?
    private let query: String
    private let onOpenBook: ((String) -> Void)?

    public init(store: LibraryStore, query: String = "", onOpenBook: ((String) -> Void)? = nil) {
        _model = State(wrappedValue: PaperShelfModel(store: store))
        self.query = query
        self.onOpenBook = onOpenBook
    }

    public var body: some View {
        Group {
            if model.books.isEmpty {
                empty
            } else {
                list
            }
        }
        .navigationTitle("На бумаге")
        .toolbar {
            ToolbarItem(placement: .primaryAction) { addMenu }
        }
        .paperAddSheet($adding, store: model.store) { Task { await model.refresh() } }
        .sheet(isPresented: $showsTimer) { PaperTimerView(store: model.store) }
        .confirmationDialog("Удалить бумажную книгу?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            titleVisibility: .visible, presenting: deleting) { book in
            Button("Удалить «\(book.title)»", role: .destructive) { Task { await model.delete([book.id]) } }
        } message: { _ in
            Text("Записанное время чтения останется в статистике.")
        }
        .alert("Не получилось", isPresented: Binding(get: { model.errorMessage != nil }, set: { if !$0 { model.errorMessage = nil } })) {
            Button("Ладно", role: .cancel) {}
        } message: {
            Text(model.errorMessage ?? "")
        }
        .task { await model.refresh() }
    }

    private var addMenu: some View {
        Menu {
            PaperAddButtons(adding: $adding)
        } label: {
            Label("Добавить бумажную книгу", systemImage: "plus")
        }
        .help("Добавить бумажную книгу")
    }

    private var empty: some View {
        ContentUnavailableView {
            Label("Бумажных книг нет", systemImage: "books.vertical")
        } description: {
            Text("Сфотографируйте шкаф — MBook прочитает корешки и найдёт книги, или отсканируйте штрихкод ISBN на обороте. Время чтения бумажных книг идёт в статистику и итоги года.")
        } actions: {
            Button("Снимок шкафа") { adding = .shelfPhoto }
                .buttonStyle(.borderedProminent)
            Button("Штрихкод ISBN") { adding = .barcode }
            Button("Вручную") { adding = .manual }
        }
    }

    private var list: some View {
        let sections = PaperBooks.sections(model.books, query: query)
        return List {
            if let active = center.active {
                PaperTimerBanner(active: active) { showsTimer = true }
                    .listRowInsets(EdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12))
                    .listRowSeparator(.hidden)
            }
            let lentCount = PaperLoans.lent(model.books).count
            if lentCount > 0 {
                NavigationLink {
                    PaperLentListView(model: model, onOpenBook: onOpenBook)
                } label: {
                    Label("Выданные книги", systemImage: "person.badge.clock").badge(lentCount)
                }
            }
            section("Читаю", sections.reading)
            section("Выданы", sections.lent)
            section("Не начатые", sections.unread)
            section("Прочитанные", sections.finished)
            if !query.isEmpty, sections.reading.isEmpty, sections.lent.isEmpty, sections.unread.isEmpty, sections.finished.isEmpty {
                ContentUnavailableView.search(text: query)
            }
        }
    }

    @ViewBuilder
    private func section(_ title: LocalizedStringKey, _ books: [PaperBook]) -> some View {
        if !books.isEmpty {
            Section(title) {
                ForEach(books) { book in
                    NavigationLink {
                        PaperBookDetailView(model: model, bookID: book.id, onOpenBook: onOpenBook)
                    } label: {
                        PaperBookRow(book: book, cover: model.covers[book.id], hasEbook: model.ebook(for: book) != nil)
                    }
                    .contextMenu { actions(book) }
                    .swipeActions(edge: .trailing) {
                        Button("Удалить", systemImage: "trash", role: .destructive) { deleting = book }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func actions(_ book: PaperBook) -> some View {
        if !center.isActive(book.id) {
            Button("Читаю бумагу", systemImage: "timer") {
                if center.active == nil {
                    center.start(book)
                }
                showsTimer = true
            }
        }
        if book.openLoan != nil {
            Button("Вернули", systemImage: "arrow.uturn.backward") { Task { await model.markReturned(book.id) } }
        }
        if let hash = book.ebookHash, model.ebooks[hash] != nil, let onOpenBook {
            Button("Открыть электронную копию", systemImage: "book") { onOpenBook(hash) }
        }
        Button(book.isFinished ? "Снять отметку «прочитана»" : "Отметить прочитанной", systemImage: "checkmark.circle") {
            Task { await model.setFinished(book.id, !book.isFinished) }
        }
        Button("Удалить", systemImage: "trash", role: .destructive) { deleting = book }
    }
}

/// Строка бумажной книги: обложка, название, автор и где она сейчас — страница, у кого, когда прочитана.
struct PaperBookRow: View {
    let book: PaperBook
    let cover: CGImage?
    let hasEbook: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            PaperCover(book: book, image: cover)
                .frame(width: 44, height: 64)
            VStack(alignment: .leading, spacing: 3) {
                Text(book.title).font(.subheadline.weight(.medium)).lineLimit(2)
                Text(book.authorLine).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                status
                if hasEbook {
                    Label("Есть электронная копия", systemImage: "link").font(.caption2).foregroundStyle(.tertiary)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private var status: some View {
        if let loan = book.openLoan {
            let overdue = PaperLoans.isOverdue(loan)
            Label("\(loan.borrower) · с \(loan.lentAt.formatted(date: .abbreviated, time: .omitted))",
                  systemImage: overdue ? "exclamationmark.circle" : "person")
                .font(.caption).foregroundStyle(overdue ? .orange : .secondary).lineLimit(1)
        } else if let finished = book.finishedAt {
            Text("Прочитана \(finished.formatted(date: .abbreviated, time: .omitted))").font(.caption).foregroundStyle(.secondary)
        } else if let page = book.currentPage, page > 0 {
            HStack(spacing: 6) {
                if let count = book.pageCount {
                    ProgressView(value: book.progression).frame(maxWidth: 80)
                    Text("стр. \(page) из \(count)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                } else {
                    Text("стр. \(page)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
        } else if let line = PaperBookRow.edition(book) {
            Text(line).font(.caption).foregroundStyle(.tertiary).lineLimit(1)
        }
    }

    /// «АСТ, 2015 · 384 с.»
    static func edition(_ book: PaperBook) -> String? {
        var parts: [String] = []
        let head = [book.publisher, book.year.map(String.init)].compactMap { $0 }.joined(separator: ", ")
        if !head.isEmpty { parts.append(head) }
        if let pages = book.pageCount { parts.append(String(localized: "\(pages) с.")) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

/// Бумажные книги под условиями умной полки (ADR-119) — отдельным блоком под обложками
/// электронных: у них нет файла, и открываются они карточкой, а не читалкой.
public struct SmartPaperBlock: View {
    let books: [PaperBook]
    var onOpenBook: ((String) -> Void)?
    @State private var model: PaperShelfModel
    @State private var opened: PaperBook?

    public init(store: LibraryStore, books: [PaperBook], onOpenBook: ((String) -> Void)? = nil) {
        _model = State(wrappedValue: PaperShelfModel(store: store))
        self.books = books
        self.onOpenBook = onOpenBook
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("На бумаге · \(books.count)", systemImage: "book.closed")
                .font(.headline)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 220), spacing: 12)], alignment: .leading, spacing: 10) {
                ForEach(books) { book in
                    Button { opened = book } label: {
                        PaperBookRow(book: book, cover: model.covers[book.id], hasEbook: book.ebookHash != nil)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .task { await model.refresh() }
        .sheet(item: $opened) { book in
            NavigationStack {
                PaperBookDetailView(model: model, bookID: book.id, onOpenBook: onOpenBook.map { open in
                    { hash in
                        opened = nil
                        open(hash)
                    }
                })
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Готово") { opened = nil } }
                }
            }
            #if os(macOS)
            .frame(minWidth: 480, minHeight: 560)
            #endif
        }
    }
}

/// Обложка бумажной книги или заглушка.
struct PaperCover: View {
    let book: PaperBook
    let image: CGImage?

    var body: some View {
        ZStack {
            if let image {
                Color.clear.overlay { Image(decorative: image, scale: 1).resizable().aspectRatio(contentMode: .fill) }
            } else {
                LinearGradient(colors: [Color.brown.opacity(0.55), Color.orange.opacity(0.35)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                    .overlay(Image(systemName: "book.closed").foregroundStyle(.white.opacity(0.9)))
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 4))
        .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(.quaternary))
        .accessibilityHidden(true)
    }
}

// MARK: - Добавить

/// Как добавить бумажную книгу.
public enum PaperAddKind: String, Identifiable, Sendable {
    case shelfPhoto, barcode, manual
    public var id: String { rawValue }
}

/// Пункты меню «Добавить»: для бумажной полки и для общего меню «+».
public struct PaperAddButtons: View {
    @Binding var adding: PaperAddKind?

    public init(adding: Binding<PaperAddKind?>) {
        _adding = adding
    }

    public var body: some View {
        Button("Полку по фотографии…", systemImage: "camera.viewfinder") { adding = .shelfPhoto }
        Button("Бумажную книгу по штрихкоду…", systemImage: "barcode.viewfinder") { adding = .barcode }
        Button("Бумажную книгу вручную…", systemImage: "square.and.pencil") { adding = .manual }
    }
}

extension View {
    /// Листы добавления бумажных книг: снимок шкафа, штрихкод, вручную.
    public func paperAddSheet(_ kind: Binding<PaperAddKind?>, store: LibraryStore, onAdded: @escaping () -> Void) -> some View {
        sheet(item: kind) { kind in
            switch kind {
            case .shelfPhoto:
                ShelfScanView(store: store, onAdded: onAdded)
            case .barcode:
                ISBNScanView(store: store, onAdded: onAdded)
            case .manual:
                PaperBookEditor(book: PaperBook(title: ""), isNew: true) { book in
                    Task {
                        _ = try? await store.savePaperBook(book)
                        onAdded()
                    }
                }
            }
        }
    }

    /// Таймер бумажного чтения идёт — полоса внизу экрана с переходом к таймеру.
    public func paperTimerInset(store: LibraryStore, hidden: Bool = false) -> some View {
        modifier(PaperTimerInset(store: store, hidden: hidden))
    }
}

struct PaperTimerInset: ViewModifier {
    let store: LibraryStore
    let hidden: Bool
    @State private var center = PaperReadingCenter.shared
    @State private var showsTimer = false

    func body(content: Content) -> some View {
        content
            .safeAreaInset(edge: .bottom) {
                if !hidden, let active = center.active {
                    PaperTimerBanner(active: active) { showsTimer = true }
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                        .padding(.horizontal, 16)
                        .padding(.bottom, 8)
                        .frame(maxWidth: 480)
                }
            }
            .sheet(isPresented: $showsTimer) { PaperTimerView(store: store) }
    }
}
