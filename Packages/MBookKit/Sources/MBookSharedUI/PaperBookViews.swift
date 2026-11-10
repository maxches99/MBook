import MBookLibrary
import SwiftUI

/// Карточка бумажной книги (ADR-119): прогресс по страницам, «Читаю бумагу»,
/// прошедшие сессии, кому дал почитать, электронная копия, оценка.
/// Тело разбито на секции: одной цепочкой компилятор не успевает вывести тип.
struct PaperBookDetailView: View {
    let model: PaperShelfModel
    let bookID: UUID
    var onOpenBook: ((String) -> Void)?

    @State private var center = PaperReadingCenter.shared
    @State private var sessions: [ReadingSession] = []
    @State private var editing = false
    @State private var lending = false
    @State private var addingSession = false
    @State private var showsTimer = false
    @State private var switchingTimer = false
    @State private var settingPage = false
    @State private var pageText = ""
    @State private var deleting = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Group {
            if let book = model.book(bookID) {
                content(book)
            } else {
                ContentUnavailableView("Книги больше нет", systemImage: "book.closed")
            }
        }
        .inlineNavigationTitle()
    }

    private func content(_ book: PaperBook) -> some View {
        List {
            header(book)
            readingSection(book)
            loanSection(book)
            ebookSection(book)
            ratingSection(book)
            sessionsSection(book)
        }
        .navigationTitle(book.title)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Button("Изменить…", systemImage: "pencil") { editing = true }
                    if let link = book.link {
                        Link(destination: link) { Label("Страница издания", systemImage: "safari") }
                    }
                    Button("Удалить", systemImage: "trash", role: .destructive) { deleting = true }
                } label: {
                    Label("Ещё", systemImage: "ellipsis.circle")
                }
            }
        }
        .task(id: book.updatedAt) { sessions = await model.sessions(book.id) }
        .sheet(isPresented: $editing) {
            PaperBookEditor(book: book, isNew: false) { edited in Task { await model.save(edited) } }
        }
        .sheet(isPresented: $lending) {
            PaperLendSheet(book: book) { borrower, date, weeks in
                Task { await model.lend(book.id, to: borrower, at: date, remindAfterWeeks: weeks) }
            }
        }
        .sheet(isPresented: $addingSession) {
            PaperManualSessionView(book: book) { session in
                Task {
                    await model.record(session, title: book.title)
                    sessions = await model.sessions(book.id)
                }
            }
        }
        .sheet(isPresented: $showsTimer) { PaperTimerView(store: model.store) }
        .alert("Сейчас идёт другой таймер", isPresented: $switchingTimer) {
            Button("Открыть идущий таймер") { showsTimer = true }
            Button("Сбросить его и начать эту", role: .destructive) {
                center.discard()
                center.start(book)
                showsTimer = true
            }
            Button("Отмена", role: .cancel) {}
        } message: {
            Text("Читается «\(center.active?.title ?? "")». Чтобы записать то время, закончите его в таймере.")
        }
        .alert("На какой вы странице?", isPresented: $settingPage) {
            TextField("Страница", text: $pageText).numberKeyboard()
            Button("Сохранить") {
                let page = Int(pageText.trimmingCharacters(in: .whitespaces))
                Task { await model.setPage(book.id, page: page) }
            }
            Button("Отмена", role: .cancel) {}
        } message: {
            Text("Закладка без сессии: время не запишется.")
        }
        .confirmationDialog("Удалить «\(book.title)»?", isPresented: $deleting, titleVisibility: .visible) {
            Button("Удалить", role: .destructive) {
                Task {
                    await model.delete([book.id])
                    dismiss()
                }
            }
        } message: {
            Text("Записанное время чтения останется в статистике.")
        }
    }

    // MARK: Секции

    private func header(_ book: PaperBook) -> some View {
        Section {
            HStack(alignment: .top, spacing: 14) {
                PaperCover(book: book, image: model.covers[book.id])
                    .frame(width: 72, height: 104)
                VStack(alignment: .leading, spacing: 4) {
                    Text(book.title).font(.headline)
                    Text(book.authorLine).font(.subheadline).foregroundStyle(.secondary)
                    if let series = book.series {
                        Text(book.seriesIndex.map { "\(series) · \(WishlistView.number($0))" } ?? series)
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if let edition = PaperBookRow.edition(book) {
                        Text(edition).font(.caption).foregroundStyle(.secondary)
                    }
                    if let isbn = book.isbn {
                        Text(verbatim: "ISBN \(isbn)").font(.caption.monospacedDigit()).foregroundStyle(.tertiary).textSelection(.enabled)
                    }
                }
            }
            .padding(.vertical, 4)
            if let note = book.note {
                Text(note).font(.callout)
            }
        }
    }

    private func readingSection(_ book: PaperBook) -> some View {
        Section {
            if let page = book.currentPage, page > 0 {
                VStack(alignment: .leading, spacing: 6) {
                    if let count = book.pageCount {
                        ProgressView(value: book.progression)
                        Text("Страница \(page) из \(count) · \(Int((book.progression * 100).rounded()))%")
                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    } else {
                        Text("Страница \(page)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                }
            }
            timerButton(book)
            Button { addingSession = true } label: { Label("Прошедшее чтение…", systemImage: "clock.arrow.circlepath") }
            Button {
                pageText = book.currentPage.map(String.init) ?? ""
                settingPage = true
            } label: {
                Label("Я на странице…", systemImage: "bookmark")
            }
            Button {
                Task { await model.setFinished(book.id, !book.isFinished) }
            } label: {
                Label(book.isFinished ? "Снять отметку «прочитана»" : "Отметить прочитанной",
                      systemImage: book.isFinished ? "checkmark.circle.fill" : "checkmark.circle")
            }
        } header: {
            Text("Чтение")
        } footer: {
            Text("Время бумажного чтения идёт в статистику, цель дня, серию дней и итоги года — с пометкой «на бумаге».")
        }
    }

    @ViewBuilder
    private func timerButton(_ book: PaperBook) -> some View {
        if center.isActive(book.id) {
            Button { showsTimer = true } label: { Label("Открыть таймер", systemImage: "timer") }
        } else {
            Button {
                if center.active != nil {
                    switchingTimer = true
                } else {
                    center.start(book)
                    showsTimer = true
                }
            } label: {
                Label("Читаю бумагу", systemImage: "timer")
            }
        }
    }

    private func loanSection(_ book: PaperBook) -> some View {
        Section {
            if let loan = book.openLoan {
                HStack {
                    PaperLoanRow(item: PaperLoans.Lent(book: book, loan: loan))
                    Spacer()
                    Button("Вернули") { Task { await model.markReturned(book.id) } }
                        .buttonStyle(.borderless)
                }
                if let date = PaperLoans.reminderDate(loan) {
                    Text("Напомнить: \(date.formatted(date: .abbreviated, time: .omitted))")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else {
                Button { lending = true } label: { Label("Дать почитать…", systemImage: "person.badge.plus") }
            }
            let past = (book.loans ?? []).filter { !$0.isOpen }.sorted { $0.lentAt > $1.lentAt }
            ForEach(past.prefix(5)) { loan in
                Text("\(loan.borrower) · \(loan.lentAt.formatted(date: .abbreviated, time: .omitted)) – \((loan.returnedAt ?? loan.lentAt).formatted(date: .abbreviated, time: .omitted))")
                    .font(.caption).foregroundStyle(.secondary)
            }
        } header: {
            Text("Кому дал почитать")
        }
    }

    @ViewBuilder
    private func ebookSection(_ book: PaperBook) -> some View {
        if let record = model.ebook(for: book) {
            Section {
                VStack(alignment: .leading, spacing: 2) {
                    Text(record.title).font(.subheadline)
                    Text("Прочитано \(Int((record.progression * 100).rounded()))%").font(.caption).foregroundStyle(.secondary)
                }
                if let onOpenBook {
                    Button { onOpenBook(record.contentHash) } label: { Label("Открыть электронную копию", systemImage: "book") }
                }
                // Отметки бумажного издания (ADR-097): где в электронной копии — та же страница бумаги.
                if let estimate = record.paperEdition?.estimate(at: record.progression), estimate.page != book.currentPage {
                    Button {
                        Task { await model.setPage(book.id, page: estimate.page) }
                    } label: {
                        Label("Перенести закладку: \(estimate.text)", systemImage: "arrow.left.arrow.right")
                    }
                }
                Button("Это другая книга", role: .destructive) { Task { await model.unlink(book.id) } }
            } header: {
                Text("Электронная копия")
            } footer: {
                Text("Отметьте в электронной копии пару страниц по бумажной книге («По бумажной странице») — и закладка будет переноситься с номером страницы этого издания.")
            }
        }
    }

    private func ratingSection(_ book: PaperBook) -> some View {
        Section("Оценка") {
            HStack(spacing: 6) {
                ForEach(1...5, id: \.self) { value in
                    Button {
                        let rating = book.rating == value ? nil : value
                        Task { await model.update(book.id) { $0.rating = rating } }
                    } label: {
                        Image(systemName: value <= (book.rating ?? 0) ? "star.fill" : "star")
                            .foregroundStyle(value <= (book.rating ?? 0) ? Color.orange : Color.secondary)
                            .font(.title3)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(Text("Оценка \(value)"))
                }
            }
        }
    }

    @ViewBuilder
    private func sessionsSection(_ book: PaperBook) -> some View {
        if !sessions.isEmpty {
            Section {
                ForEach(sessions.prefix(30)) { session in
                    PaperSessionRow(session: session)
                        .swipeActions(edge: .trailing) {
                            Button("Удалить", systemImage: "trash", role: .destructive) {
                                Task {
                                    await model.deleteSession(session.id)
                                    sessions.removeAll { $0.id == session.id }
                                }
                            }
                        }
                }
            } header: {
                Text("Сессии")
            } footer: {
                let total = sessions.reduce(0) { $0 + $1.activeSeconds }
                Text("Всего: \(ReadingStats.duration(total))")
            }
        }
    }
}

/// Сессия бумажного чтения: когда, сколько, какие страницы.
struct PaperSessionRow: View {
    let session: ReadingSession

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(session.startedAt.formatted(date: .abbreviated, time: .shortened)).font(.subheadline)
                if let pages = session.paper, pages.to > pages.from {
                    Text("стр. \(pages.from)–\(pages.to)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            Spacer()
            Text(ReadingStats.duration(session.activeSeconds)).font(.callout.monospacedDigit()).foregroundStyle(.secondary)
        }
    }
}

/// Карточка бумажной книги: название, авторы, издание, страницы, заметка.
struct PaperBookEditor: View {
    @State private var book: PaperBook
    @State private var authors: String
    @State private var seriesIndex: String
    @State private var year: String
    @State private var pageCount: String
    private let isNew: Bool
    private let onSave: (PaperBook) -> Void
    @Environment(\.dismiss) private var dismiss

    init(book: PaperBook, isNew: Bool, onSave: @escaping (PaperBook) -> Void) {
        _book = State(wrappedValue: book)
        _authors = State(wrappedValue: book.authors.joined(separator: ", "))
        _seriesIndex = State(wrappedValue: book.seriesIndex.map(WishlistView.number) ?? "")
        _year = State(wrappedValue: book.year.map(String.init) ?? "")
        _pageCount = State(wrappedValue: book.pageCount.map(String.init) ?? "")
        self.isNew = isNew
        self.onSave = onSave
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Название", text: $book.title)
                    TextField("Авторы через запятую", text: $authors)
                }
                Section {
                    TextField("Серия", text: optional(\.series))
                    TextField("Номер в серии", text: $seriesIndex)
                }
                Section {
                    TextField("Издательство", text: optional(\.publisher))
                    TextField("Год", text: $year).numberKeyboard()
                    TextField("Страниц в книге", text: $pageCount).numberKeyboard()
                    TextField(text: optional(\.isbn), prompt: Text(verbatim: "978…")) { Text(verbatim: "ISBN") }
                        .autocorrectionDisabled()
                }
                Section {
                    TextField("Заметка: где стоит, чья книга", text: optional(\.note), axis: .vertical)
                        .lineLimit(2...6)
                } footer: {
                    Text("Если на полке есть электронная копия с тем же названием и автором, они свяжутся сами.")
                }
            }
            .formStyle(.grouped)
            .navigationTitle(isNew ? String(localized: "Бумажная книга") : book.title)
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Отмена") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isNew ? String(localized: "Добавить") : String(localized: "Сохранить")) { save() }
                        .disabled(book.title.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 440, minHeight: 460)
        #endif
    }

    private func optional(_ keyPath: WritableKeyPath<PaperBook, String?>) -> Binding<String> {
        Binding(get: { book[keyPath: keyPath] ?? "" }, set: { book[keyPath: keyPath] = $0 })
    }

    private func save() {
        func cleaned(_ text: String?) -> String? {
            let text = text?.trimmingCharacters(in: .whitespacesAndNewlines)
            return (text?.isEmpty ?? true) ? nil : text
        }
        var result = book
        result.title = book.title.trimmingCharacters(in: .whitespacesAndNewlines)
        result.authors = authors.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        result.series = cleaned(book.series)
        result.seriesIndex = Double(seriesIndex.replacingOccurrences(of: ",", with: "."))
        result.publisher = cleaned(book.publisher)
        result.year = Int(year.trimmingCharacters(in: .whitespaces))
        result.pageCount = Int(pageCount.trimmingCharacters(in: .whitespaces)).flatMap { $0 > 0 ? $0 : nil }
        result.isbn = cleaned(book.isbn).map { ISBN.parse($0) ?? $0 }
        result.note = cleaned(book.note)
        result.updatedAt = Date()
        onSave(result)
        dismiss()
    }
}
