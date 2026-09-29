import MBookLibrary
import MBookUpdates
import SwiftUI
import UniformTypeIdentifiers

/// «Ленты статей»: подписки на RSS/Atom, добавление по адресу сайта или ленты,
/// импорт и экспорт OPML, настройки выпуска (ADR-067).
public struct ArticleFeedsView: View {
    @Bindable var center: ArticleFeedCenter
    let onDone: () -> Void
    @State private var showsAdd = false
    @State private var editing: ArticleFeed?
    @State private var importing = false
    @State private var message: String?
    @State private var exportURL: URL?
    @Environment(\.dismiss) private var dismiss

    public init(center: ArticleFeedCenter, onDone: @escaping () -> Void) {
        self.center = center
        self.onDone = onDone
    }

    public var body: some View {
        NavigationStack {
            Form {
                if center.feeds.isEmpty {
                    Section {
                        Text("Подпишитесь на блог, новостной сайт или рассылку: новые записи станут статьями на полке. Вставьте адрес сайта — MBook сам найдёт ленту.")
                            .foregroundStyle(.secondary)
                        Button("Добавить ленту…", systemImage: "plus") { showsAdd = true }
                    }
                } else {
                    Section {
                        ForEach(center.feeds) { feed in
                            Button { editing = feed } label: { row(feed) }
                                .buttonStyle(.plain)
                        }
                        .onDelete { offsets in
                            let ids = offsets.map { center.feeds[$0].id }
                            Task { for id in ids { await center.remove(id) } }
                        }
                    } footer: {
                        Text("Статьи из лент попадают в коллекцию «Статьи». Устаревшие непрочитанные и прочитанные статьи чистятся по лимиту ленты; книги с цитатами, закладками, оценкой, начатые и лежащие в ваших коллекциях не удаляются.")
                    }
                }
                Section {
                    Picker("День выпуска", selection: Binding(get: { center.digestWeekday }, set: { center.digestWeekday = $0 })) {
                        ForEach(Self.weekdays, id: \.self) { weekday in Text(Self.weekdayName(weekday)).tag(weekday) }
                    }
                    Stepper(value: Binding(get: { center.storageCapMB }, set: { center.storageCapMB = $0 }), in: 50...4000, step: 50) {
                        LabeledContent("Потолок размера", value: String(localized: "\(center.storageCapMB) МБ"))
                    }
                } header: {
                    Text("Настройки")
                } footer: {
                    Text("Ленты в режиме «Выпуск» раз в неделю, в выбранный день, собираются в одну книгу с главами. Потолок — общий размер статей из лент: сверх него уходят самые старые, сначала прочитанные.")
                }
                Section {
                    Button("Импорт OPML…", systemImage: "square.and.arrow.down") { importing = true }
                    if let exportURL {
                        ShareLink(item: exportURL) { Label("Экспорт OPML…", systemImage: "square.and.arrow.up") }
                    }
                }
                if let message {
                    Section { Text(message).foregroundStyle(.secondary) }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Ленты статей")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Закрыть") { onDone(); dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    HStack {
                        if center.isRefreshing {
                            ProgressView().controlSize(.small)
                        } else {
                            Button { Task { await center.refresh(force: true) } } label: { Label("Обновить", systemImage: "arrow.clockwise") }
                                .disabled(center.feeds.isEmpty)
                        }
                        Button { showsAdd = true } label: { Label("Добавить ленту", systemImage: "plus") }
                    }
                }
            }
            .sheet(isPresented: $showsAdd) { AddFeedView(center: center) }
            .sheet(item: $editing) { feed in FeedSettingsView(center: center, feedID: feed.id) }
            .fileImporter(isPresented: $importing, allowedContentTypes: [.xml, .data]) { result in
                guard case .success(let url) = result else { return }
                Task {
                    let accessed = url.startAccessingSecurityScopedResource()
                    defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                    guard let data = try? Data(contentsOf: url) else { return }
                    let (added, skipped) = await center.importOPML(data)
                    message = added == 0 && skipped == 0
                        ? String(localized: "В файле не нашлось лент.")
                        : String(localized: "Добавлено лент: \(added), уже были: \(skipped).")
                }
            }
            .task(id: center.feeds.count) { await prepareExport() }
            .task { await center.reload() }
        }
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 480)
        #endif
    }

    private func row(_ feed: ArticleFeed) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(feed.title).lineLimit(1)
                Text(status(feed)).font(.caption).foregroundStyle(feed.lastError == nil ? Color.secondary : Color.orange).lineLimit(2)
            }
            Spacer()
            if let count = center.unread[feed.id], count > 0 {
                Text("\(count)").font(.caption.weight(.semibold)).foregroundStyle(.tint)
            }
            Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
        }
        .contentShape(Rectangle())
    }

    private func status(_ feed: ArticleFeed) -> String {
        if let error = feed.lastError { return error }
        if feed.isPaused { return String(localized: "Приостановлена") }
        let mode = feed.mode == .digest ? String(localized: "выпуск раз в неделю") : String(localized: "каждая статья — книга")
        if feed.mode == .digest, !feed.pending.isEmpty { return mode + " · " + String(localized: "ждут выпуска: \(feed.pending.count)") }
        return mode
    }

    private func prepareExport() async {
        guard !center.feeds.isEmpty else { exportURL = nil; return }
        let data = await center.service.exportOPML()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("MBook-feeds.opml")
        exportURL = (try? data.write(to: url, options: .atomic)) == nil ? nil : url
    }

    /// Начиная с понедельника — так привычнее.
    static let weekdays = [2, 3, 4, 5, 6, 7, 1]

    static func weekdayName(_ weekday: Int) -> String {
        Calendar.current.weekdaySymbols[(weekday - 1) % 7].capitalized
    }
}

// MARK: - Добавление

struct AddFeedView: View {
    @Bindable var center: ArticleFeedCenter
    @State private var address = ""
    @State private var found: ArticleFeedService.Discovered?
    @State private var mode = ArticleFeed.Mode.perArticle
    @State private var isWorking = false
    @State private var message: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Адрес сайта или ленты", text: $address)
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .keyboardType(.URL)
                        #endif
                        .autocorrectionDisabled()
                        .onSubmit { Task { await find() } }
                } footer: {
                    Text("Например, example.com или адрес ленты RSS/Atom. Ленту на странице сайта MBook найдёт сам.")
                }
                if let found {
                    Section("Найдено") {
                        Text(found.feed.title.isEmpty ? found.feedURL.absoluteString : found.feed.title)
                        Text("Записей в ленте: \(found.feed.items.count)").font(.caption).foregroundStyle(.secondary)
                        if !found.alternatives.isEmpty {
                            ForEach(found.alternatives, id: \.url) { alternative in
                                Button(alternative.title ?? alternative.url.absoluteString) { address = alternative.url.absoluteString; Task { await find() } }
                                    .font(.caption)
                            }
                        }
                    }
                    Section {
                        Picker("Как собирать", selection: $mode) {
                            Text("Каждая статья — книга").tag(ArticleFeed.Mode.perArticle)
                            Text("Выпуск раз в неделю").tag(ArticleFeed.Mode.digest)
                        }
                        .pickerStyle(.inline)
                        .labelsHidden()
                    } footer: {
                        Text(mode == .digest
                             ? "Статьи ленты за неделю соберутся в одну книгу с главами в день выпуска."
                             : "Новые записи становятся отдельными книгами. Сначала добавятся три последние.")
                    }
                }
                if let message { Section { Text(message).foregroundStyle(.secondary) } }
            }
            .formStyle(.grouped)
            .navigationTitle("Новая лента")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Отмена") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    if isWorking {
                        ProgressView()
                    } else if found != nil {
                        Button("Подписаться") { Task { await subscribe() } }
                    } else {
                        Button("Найти") { Task { await find() } }
                            .disabled(address.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 360)
        #endif
    }

    private func find() async {
        isWorking = true
        defer { isWorking = false }
        message = nil
        found = nil
        do {
            found = try await center.service.discover(address)
        } catch {
            message = error.localizedDescription
        }
    }

    private func subscribe() async {
        guard let found else { return }
        isWorking = true
        defer { isWorking = false }
        do {
            try await center.subscribe(found, mode: mode)
            dismiss()
        } catch {
            message = error.localizedDescription
        }
    }
}

// MARK: - Одна лента

struct FeedSettingsView: View {
    @Bindable var center: ArticleFeedCenter
    let feedID: UUID
    @State private var feed: ArticleFeed?
    @State private var message: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                if let binding = Binding($feed) {
                    Section {
                        Text(binding.wrappedValue.url.absoluteString).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                        Picker("Как собирать", selection: binding.mode) {
                            Text("Каждая статья — книга").tag(ArticleFeed.Mode.perArticle)
                            Text("Выпуск раз в неделю").tag(ArticleFeed.Mode.digest)
                        }
                        Picker("Полный текст", selection: binding.fullText) {
                            Text("Из ленты, а если коротко — со страницы").tag(ArticleFeed.FullText.auto)
                            Text("Только из ленты").tag(ArticleFeed.FullText.feedOnly)
                            Text("Всегда со страницы").tag(ArticleFeed.FullText.page)
                        }
                        Toggle("Приостановить", isOn: binding.isPaused)
                    }
                    Section {
                        Picker("Хранить", selection: Binding(
                            get: { RetentionKind(binding.wrappedValue.retention) },
                            set: { binding.wrappedValue.retention = $0.retention(count: Self.count(binding.wrappedValue.retention)) }
                        )) {
                            Text("Последние статьи").tag(RetentionKind.last)
                            Text("Статьи за последние дни").tag(RetentionKind.days)
                        }
                        Stepper(value: Binding(
                            get: { Self.count(binding.wrappedValue.retention) },
                            set: { binding.wrappedValue.retention = RetentionKind(binding.wrappedValue.retention).retention(count: $0) }
                        ), in: 1...365) {
                            switch binding.wrappedValue.retention {
                            case .keepLast(let count): LabeledContent("Последних статей", value: "\(count)")
                            case .keepDays(let days): LabeledContent("Дней", value: "\(days)")
                            }
                        }
                    } header: {
                        Text("Устаревшее")
                    } footer: {
                        Text("Что не влезло в лимит, удаляется при обновлении. Статьи с цитатами и закладками, с оценкой, начатые и лежащие в ваших коллекциях остаются.")
                    }
                    Section {
                        Button("Отметить всё прочитанным") { Task { await center.markAllRead(feedID); message = String(localized: "Готово.") } }
                        if binding.wrappedValue.mode == .digest {
                            Button("Собрать выпуск сейчас") {
                                Task {
                                    let built = await center.buildDigestNow(feedID)
                                    message = built ? String(localized: "Выпуск — на полке.") : String(localized: "Пока нечего собирать.")
                                    feed = center.feeds.first { $0.id == feedID }
                                }
                            }
                        }
                        Button("Отписаться", role: .destructive) {
                            Task { await center.remove(feedID); dismiss() }
                        }
                    } footer: {
                        Text("Отписка не удаляет уже добавленные статьи.")
                    }
                    if let error = binding.wrappedValue.lastError {
                        Section("Последняя ошибка") { Text(error).foregroundStyle(.orange) }
                    }
                }
                if let message { Section { Text(message).foregroundStyle(.secondary) } }
            }
            .formStyle(.grouped)
            .navigationTitle(feed?.title ?? "")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Готово") { Task { await save(); dismiss() } }
                }
            }
            .task { feed = center.feeds.first { $0.id == feedID } }
        }
        #if os(macOS)
        .frame(minWidth: 440, minHeight: 480)
        #endif
    }

    private func save() async {
        guard let feed else { return }
        // Настройки, а не состояние: чтобы не затереть ход проверки, что шла за это время.
        guard var current = await center.service.feeds.feed(id: feedID) else { return }
        current.mode = feed.mode
        current.fullText = feed.fullText
        current.retention = feed.retention
        current.isPaused = feed.isPaused
        await center.update(current)
    }

    enum RetentionKind: Hashable {
        case last, days

        init(_ retention: ArticleFeed.Retention) {
            switch retention {
            case .keepLast: self = .last
            case .keepDays: self = .days
            }
        }

        func retention(count: Int) -> ArticleFeed.Retention {
            self == .last ? .keepLast(count) : .keepDays(count)
        }
    }

    static func count(_ retention: ArticleFeed.Retention) -> Int {
        switch retention {
        case .keepLast(let count): count
        case .keepDays(let days): days
        }
    }
}

// MARK: - Подключение к экрану

extension View {
    /// Лист «Ленты статей» и перечитывание полки, когда ленты что-то добавили или убрали.
    public func articleFeedsSheet(isPresented: Binding<Bool>, updates: UpdateCenter?, onChange: @escaping () -> Void) -> some View {
        sheet(isPresented: isPresented) {
            if let updates { ArticleFeedsView(center: updates.articleFeeds, onDone: onChange) }
        }
        .onChange(of: updates?.articleFeeds.revision) { onChange() }
    }
}

/// Кнопка панели инструментов Mac со своим листом «Ленты статей».
public struct ArticleFeedsButton: View {
    @Environment(UpdateCenter.self) private var updates: UpdateCenter?
    @State private var isPresented = false
    let onChange: () -> Void

    public init(onChange: @escaping () -> Void) {
        self.onChange = onChange
    }

    public var body: some View {
        Button { isPresented = true } label: { Label("Ленты статей", systemImage: "dot.radiowaves.up.forward") }
            .help("Подписки на RSS и Atom: новые записи сайтов — статьями на полке")
            .disabled(updates == nil)
            .articleFeedsSheet(isPresented: $isPresented, updates: updates, onChange: onChange)
    }
}
