import MBookDomain
import MBookLibrary
import MBookOPDS
import Observation
import SwiftUI

/// Книга по ссылке: вставить адрес, скачать, выбрать книгу со страницы.
@MainActor
@Observable
public final class LinkImportModel {
    public enum State: Equatable {
        case idle
        case working
        /// Серия AO3: сколько работ готово из скольких и какая сейчас.
        case progress(done: Int, total: Int, current: String)
        case choices([LinkImporter.Candidate])
        case done(String)
        case failed(String)
    }

    public var text = ""
    public private(set) var state = State.idle
    /// Карточка «Хочу прочитать» по этой ссылке — ждёт проверки читателем.
    public var wishDraft: WishlistItem?
    public private(set) var isReadingPage = false
    /// Работа AO3 закрыта для незарегистрированных — предложить войти.
    public private(set) var needsAO3Login = false
    let store: LibraryStore
    private let importer = LinkImporter()
    private var task: Task<Void, Never>?
    private var lastURL: URL?

    public init(store: LibraryStore, text: String = "") {
        self.store = store
        self.text = text
    }

    public var canStart: Bool { (ScholarlyID.parse(text) != nil || LinkImporter.normalize(text) != nil) && !isBusy }

    /// Вставили DOI или номер arXiv (ADR-118) — не адрес страницы.
    public var scholarlyID: ScholarlyID? { ScholarlyID.parse(text) }

    var isBusy: Bool {
        switch state {
        case .working, .progress: true
        default: false
        }
    }

    /// После входа на AO3 — ещё раз ту же ссылку.
    public func retry() {
        if let lastURL { fetch(lastURL) }
    }

    public func cancel() {
        task?.cancel()
        task = nil
    }

    public func start() {
        if let id = scholarlyID {
            importScholarly(id)
            return
        }
        guard let url = LinkImporter.normalize(text) else {
            state = .failed(String(localized: "Это не похоже на адрес страницы."))
            return
        }
        fetch(url)
    }

    /// Не скачивать, а записать в «Хочу прочитать»: название и автора — со страницы.
    public func wish() {
        if let id = scholarlyID {
            isReadingPage = true
            Task {
                let work = try? await ScholarlyClient().work(for: id)
                wishDraft = work.map { ScholarlyImporter.wishlistItem(for: id, work: $0, landing: nil) }
                    ?? WishlistItem(title: id.description, link: id.url)
                isReadingPage = false
            }
            return
        }
        guard let url = LinkImporter.normalize(text) else {
            state = .failed(String(localized: "Это не похоже на адрес страницы."))
            return
        }
        isReadingPage = true
        Task {
            wishDraft = await WishlistLink.draft(for: url)
            isReadingPage = false
        }
    }

    public func saveWish(_ item: WishlistItem) {
        Task {
            guard let saved = await WishlistLink.save(item, to: store) else { return }
            state = .done(saved.isShelved
                ? String(localized: "«\(saved.title)» уже на полке.")
                : String(localized: "«\(saved.title)» — в «Хочу прочитать»."))
        }
    }

    public func pick(_ candidate: LinkImporter.Candidate) {
        fetch(candidate.url)
    }

    private func fetch(_ url: URL) {
        lastURL = url
        needsAO3Login = false
        state = .working
        if let link = AO3.link(url) {
            task = Task { await importAO3(link) }
            return
        }
        task = Task {
            do {
                switch try await importer.inspect(url) {
                case .page(let data, let pageURL):
                    // Не книга и не каталог — обычная страница: сохранить статьёй.
                    switch try await ArticleImporter().save(page: data, url: pageURL, to: store) {
                    case .added(let title):
                        state = .done(String(localized: "Статья «\(title)» — на полке, в «Статьях»."))
                    case .duplicate(let title):
                        state = .done(String(localized: "«\(title)» уже была на полке."))
                    }
                case .book(.file(let file, let source)):
                    defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
                    switch try await store.importBook(from: file) {
                    case .imported(let record):
                        await store.setSource(bookID: record.id, url: source)
                        state = .done(String(localized: "«\(record.title)» — на полке. Если книгу допишут, MBook заметит."))
                    case .duplicate(let record):
                        if record.sourceURL == nil { await store.setSource(bookID: record.id, url: source) }
                        state = .done(String(localized: "«\(record.title)» уже была на полке."))
                    }
                case .book(.choices(let candidates)):
                    state = .choices(candidates)
                }
            } catch {
                state = .failed(error.localizedDescription)
            }
        }
    }

    /// DOI или arXiv (ADR-118): сведения — у Crossref или arXiv, PDF — у arXiv или открытая
    /// версия; открытого PDF нет — в «Хочу прочитать» с DOI и ссылкой.
    private func importScholarly(_ id: ScholarlyID) {
        lastURL = nil
        needsAO3Login = false
        state = .working
        task = Task {
            do {
                state = .done(Self.message(for: try await ScholarlyImporter(store: store).importWork(id)))
            } catch is CancellationError {
                state = .idle
            } catch {
                state = .failed(error.localizedDescription)
            }
            task = nil
        }
    }

    nonisolated static func message(for outcome: ScholarlyImporter.Outcome) -> String {
        switch outcome {
        case .added(let record):
            return String(localized: "«\(record.title)» — на полке, с DOI и сведениями о публикации.")
        case .duplicate(let record):
            return String(localized: "«\(record.title)» уже была на полке.")
        case .wishlisted(let item, .unpaywallOff):
            return String(localized: "Свободного PDF у работы не нашлось. «\(item.title)» — в «Хочу прочитать» со ссылкой на DOI. Открытые версии статей ищет Unpaywall — его можно включить в настройках, в разделе «Научный режим».")
        case .wishlisted(let item, .noOpenVersion):
            return String(localized: "Открытой версии нет. «\(item.title)» — в «Хочу прочитать» со ссылкой на DOI.")
        case .wishlisted(let item, .downloadFailed(let reason)):
            return String(localized: "PDF скачать не вышло: \(reason) «\(item.title)» — в «Хочу прочитать» со ссылкой.")
        }
    }

    /// AO3: работа — одной книгой, серия — всеми работами по порядку.
    private func importAO3(_ link: AO3.Link) async {
        let ao3 = AO3Importer(store: store)
        do {
            switch link {
            case .work(let id):
                switch try await ao3.importWork(id) {
                case .added(let title):
                    state = .done(String(localized: "«\(title)» — на полке. Выйдут новые главы — MBook заметит."))
                case .duplicate(let title), .known(let title):
                    state = .done(String(localized: "«\(title)» уже была на полке."))
                }
            case .series(let id):
                let (title, report) = try await ao3.importSeries(id) { [weak self] done, total, current in
                    self?.state = .progress(done: done, total: total, current: current)
                }
                needsAO3Login = report.needsLogin
                var lines = [String(localized: "Серия «\(title)»: добавлено \(report.added.count), уже были \(report.skipped).")]
                lines += report.failures.prefix(3)
                state = report.added.isEmpty && report.skipped == 0 ? .failed(lines.joined(separator: "\n")) : .done(lines.joined(separator: "\n"))
            }
        } catch is CancellationError {
            state = .idle
        } catch let failure as AO3Client.Failure {
            needsAO3Login = failure == .restricted
            state = .failed(failure.localizedDescription)
        } catch {
            state = .failed(error.localizedDescription)
        }
        task = nil
    }
}

public struct LinkImportView: View {
    @State private var model: LinkImportModel
    @State private var showsAO3Login = false
    @State private var showsArXivSearch = false
    private let autoStart: Bool
    private let onDone: () -> Void
    @Environment(\.dismiss) private var dismiss

    public init(store: LibraryStore, text: String = "", autoStart: Bool = false, onDone: @escaping () -> Void = {}) {
        _model = State(wrappedValue: LinkImportModel(store: store, text: text))
        self.autoStart = autoStart
        self.onDone = onDone
    }

    public var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField(text: $model.text, prompt: Text(verbatim: "https://…")) { Text("Адрес") }
                        .urlKeyboard()
                        .autocorrectionDisabled()
                        .onSubmit { model.start() }
                    #if os(iOS)
                    PasteButton(payloadType: String.self) { strings in
                        if let first = strings.first { model.text = first }
                    }
                    #endif
                } footer: {
                    Text("Прямая ссылка на EPUB или FB2, страница книги в библиотеке — ссылки на файлы найдутся сами. Работа или серия с AO3 — тоже. Любая другая страница сохранится статьёй — прочитать позже.")
                    + Text(verbatim: " ")
                    + Text("Научная статья — по DOI (10.1000/…) или номеру arXiv (2401.01234).")
                }
                switch model.state {
                case .idle:
                    EmptyView()
                case .working:
                    Section { HStack { ProgressView(); Text("Скачиваю…").foregroundStyle(.secondary) } }
                case .progress(let done, let total, let current):
                    Section {
                        ProgressView(value: Double(done), total: Double(max(total, 1))) {
                            Text("Серия: \(done) из \(total)")
                        } currentValueLabel: {
                            Text(current).lineLimit(1)
                        }
                    } footer: {
                        Text("Работы качаются по одной, с паузой в несколько секунд, — так просит сайт.")
                    }
                case .choices(let candidates):
                    Section("Книги на странице") {
                        ForEach(candidates) { candidate in
                            Button { model.pick(candidate) } label: {
                                HStack {
                                    Text(candidate.title).lineLimit(2)
                                    Spacer()
                                    Text(candidate.format.title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                case .done(let message):
                    Section { Label(message, systemImage: "checkmark.circle.fill").foregroundStyle(.green) }
                case .failed(let message):
                    Section { Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
                }
                Section {
                    Button {
                        model.wish()
                    } label: {
                        HStack {
                            Label("В «Хочу прочитать»", systemImage: "bookmark")
                            if model.isReadingPage { Spacer(); ProgressView() }
                        }
                    }
                    .disabled(!model.canStart || model.isReadingPage)
                } footer: {
                    Text("Не скачивать, а запомнить книгу: название и автор возьмутся со страницы.")
                }
                Section {
                    Button("Найти статью на arXiv…", systemImage: "magnifyingglass") { showsArXivSearch = true }
                } footer: {
                    Text("По словам, рубрике или автору — если номера статьи под рукой нет.")
                }
                if model.needsAO3Login {
                    Section {
                        Button("Войти на AO3…", systemImage: "person.crop.circle") { showsAO3Login = true }
                    } footer: {
                        Text("Вы входите сами на странице сайта, пароль MBook не видит. После входа ссылка скачается ещё раз.")
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Книга по ссылке")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(isDone ? String(localized: "Готово") : String(localized: "Отмена")) { close() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Скачать") { model.start() }.disabled(!model.canStart)
                }
            }
            .task { if autoStart, model.canStart { model.start() } }
            .sheet(isPresented: $showsAO3Login) {
                AO3LoginView { model.retry() }
            }
            .sheet(isPresented: $showsArXivSearch) {
                // Вставленный текст — не адрес и не номер: это, скорее всего, слова для поиска.
                ArXivSearchView(store: model.store, text: model.canStart ? "" : model.text.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            .sheet(item: $model.wishDraft) { draft in
                WishlistItemEditor(item: draft, isNew: true) { model.saveWish($0) }
            }
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 320)
        #endif
    }

    private var isDone: Bool {
        if case .done = model.state { return true }
        return false
    }

    private func close() {
        model.cancel()
        onDone()
        dismiss()
    }
}
