import MBookLibrary
import SwiftUI

/// Строка в настройках: сколько всего занято, по нажатию — подробности.
public struct StorageSettingsSection: View {
    let sync: SyncController
    @State private var total: Int64?

    public init(sync: SyncController) {
        self.sync = sync
    }

    public var body: some View {
        Section {
            NavigationLink {
                StorageSettingsView(sync: sync)
            } label: {
                LabeledContent("Хранилище") {
                    if let total { Text(total.formatted(.byteCount(style: .file))) } else { ProgressView().controlSize(.small) }
                }
            }
        }
        .task { total = await sync.store.storageUsage().totalBytes }
    }
}

/// Хранилище: что сколько весит, очистка кэшей и выгрузка книг в iCloud.
public struct StorageSettingsView: View {
    let sync: SyncController
    @State private var usage: StorageUsage?
    @State private var pendingUpload = 0
    @State private var isWorking = false
    @State private var failures: [String] = []
    @State private var confirmsOffloadRead = false
    @State private var autoOffloadDue = 0
    @State private var confirmsClearCaches = false
    @State private var confirmsRemoveRecordings = false

    public init(sync: SyncController) {
        self.sync = sync
    }

    public var body: some View {
        Form {
            if let usage {
                summary(usage)
                duplicates
                cloud(usage)
                books(usage)
                if usage.voiceNoteFiles > 0 { voiceRecordings(usage) }
                caches(usage)
            } else {
                ProgressView().frame(maxWidth: .infinity)
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Хранилище")
        .inlineNavigationTitle()
        .task { await reload() }
        .alert("Не всё получилось", isPresented: Binding(get: { !failures.isEmpty }, set: { if !$0 { failures = [] } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(failures.prefix(5).joined(separator: "\n"))
        }
    }

    // MARK: - Разделы

    private func summary(_ usage: StorageUsage) -> some View {
        Section {
            UsageBar(parts: [
                (String(localized: "Книги"), usage.bookBytes, Color.accentColor),
                (String(localized: "Кэш"), usage.cacheBytes, Color.orange),
                (String(localized: "Прочее"), usage.libraryBytes + usage.fontBytes, Color.gray),
            ])
            LabeledContent("Книги", value: format(usage.bookBytes))
            LabeledContent("Кэш", value: format(usage.cacheBytes))
            LabeledContent("Библиотека и статистика", value: format(usage.libraryBytes))
            if usage.fontBytes > 0 { LabeledContent("Шрифты", value: format(usage.fontBytes)) }
        } header: {
            Text("Занято: \(format(usage.totalBytes))")
        }
    }

    /// Дубликаты и старые версии (ADR-077): поиск по полке — отдельным экраном.
    private var duplicates: some View {
        Section {
            NavigationLink {
                DuplicatesView(store: sync.store, isSheet: false)
            } label: {
                Label("Дубликаты и старые версии", systemImage: "square.on.square")
            }
        } footer: {
            Text("Одинаковые файлы, одна книга в разных форматах и ранние версии фанфиков. Заметки и место чтения переезжают в оставленную книгу.")
        }
    }

    @ViewBuilder
    private func cloud(_ usage: StorageUsage) -> some View {
        let local = usage.books.filter { !$0.isOffloaded }
        let read = local.filter(\.isFinished)
        let offloaded = usage.books.filter(\.isOffloaded)
        Section {
            if sync.canOffload {
                Button {
                    confirmsOffloadRead = true
                } label: {
                    LabeledContent {
                        Text(format(read.reduce(0) { $0 + $1.fileBytes }))
                    } label: {
                        Label("Выгрузить прочитанные", systemImage: "icloud.and.arrow.up")
                    }
                }
                .disabled(read.isEmpty || isWorking)
                .confirmationDialog("Выгрузить прочитанные книги в iCloud?", isPresented: $confirmsOffloadRead, titleVisibility: .visible) {
                    Button("Выгрузить: \(read.count)") { offload(ids: read.map(\.id)) }
                } message: {
                    Text("Файлы уйдут в папку «\(sync.folderName ?? "")». Книги останутся на полке с местом чтения и заметками и скачаются обратно при открытии.")
                }
                autoOffload
                if !offloaded.isEmpty {
                    LabeledContent("В iCloud", value: String(localized: "\(offloaded.count) книг · \(format(usage.offloadedBytes))"))
                    if pendingUpload > 0 {
                        Label("Ждут отправки в iCloud: \(pendingUpload)", systemImage: "clock.arrow.circlepath")
                            .foregroundStyle(.secondary)
                    }
                    Button {
                        restore(ids: offloaded.map(\.id))
                    } label: {
                        Label("Вернуть все на устройство", systemImage: "icloud.and.arrow.down")
                    }
                    .disabled(isWorking)
                }
                if isWorking {
                    HStack { ProgressView().controlSize(.small); Text("Переношу файлы…").foregroundStyle(.secondary) }
                }
            } else {
                Text("Чтобы выгружать книги, выберите папку в iCloud Drive в разделе «Синхронизация».")
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("iCloud")
        } footer: {
            if sync.canOffload {
                Text("Выгруженная книга остаётся на полке с обложкой, местом чтения и заметками, а файл лежит в iCloud Drive и скачивается при открытии. Место на устройстве освобождается, когда iCloud отправит файл.")
            }
        }
    }

    /// Автовыгрузка (ADR-129): дочитанное уходит в облако само, когда полежит нетронутым.
    @ViewBuilder
    private var autoOffload: some View {
        Toggle(isOn: Binding(get: { sync.autoOffloadEnabled }, set: { enabled in
            sync.setAutoOffload(enabled: enabled)
            Task { await reloadAutoOffload() }
        })) {
            Label("Выгружать прочитанное само", systemImage: "arrow.triangle.2.circlepath.icloud")
        }
        if sync.autoOffloadEnabled {
            Picker("Когда", selection: Binding(get: { sync.autoOffload.delay }, set: { delay in
                var policy = sync.autoOffload
                policy.delay = delay
                sync.setAutoOffload(policy)
                Task { await reloadAutoOffload() }
            })) {
                ForEach(AutoOffload.Delay.allCases) { Text($0.title).tag($0) }
            }
            Picker("Какие файлы", selection: Binding(get: { sync.autoOffload.minimumSize }, set: { size in
                var policy = sync.autoOffload
                policy.minimumSize = size
                sync.setAutoOffload(policy)
                Task { await reloadAutoOffload() }
            })) {
                ForEach(AutoOffload.MinimumSize.allCases) { Text($0.title).tag($0) }
            }
            Text(autoOffloadStatus).font(.footnote).foregroundStyle(.secondary)
            if let failure = sync.autoOffloadFailure {
                Label(failure, systemImage: "exclamationmark.triangle").font(.footnote).foregroundStyle(.orange)
            }
        }
    }

    /// Что автовыгрузка сделала и что ей осталось: книга дочитана и лежит нетронутой
    /// выбранный срок — после него уходит при следующей проверке.
    private var autoOffloadStatus: String {
        var parts: [String] = []
        if autoOffloadDue > 0 { parts.append(String(localized: "Ждут выгрузки: \(autoOffloadDue).")) }
        if let last = sync.lastAutoOffload {
            parts.append(String(localized: "В последний раз — \(last.date.formatted(date: .abbreviated, time: .omitted)): \(last.count) книг, \(format(last.bytes))."))
        }
        parts.append(String(localized: "Книга уходит в облако, когда дочитана и её не открывали выбранный срок. Перечитываемые остаются."))
        return parts.joined(separator: " ")
    }

    private func reloadAutoOffload() async {
        autoOffloadDue = sync.autoOffloadEnabled ? await sync.autoOffloadCandidates().count : 0
    }

    private func books(_ usage: StorageUsage) -> some View {
        Section {
            ForEach(usage.books.sorted { $0.totalBytes > $1.totalBytes }) { book in
                BookUsageRow(book: book, canOffload: sync.canOffload, isWorking: isWorking,
                             offload: { offload(ids: [book.id]) }, restore: { restore(ids: [book.id]) })
            }
        } header: {
            Text("Книги")
        } footer: {
            if usage.books.isEmpty { Text("На полке пока пусто.") }
        }
    }

    /// Записи голосовых заметок (ADR-117): сколько их и стереть все — текст заметок остаётся.
    private func voiceRecordings(_ usage: StorageUsage) -> some View {
        Section {
            LabeledContent("Записи голоса", value: String(localized: "\(usage.voiceNoteFiles) · \(format(usage.voiceNoteBytes))"))
            Button("Удалить записи", role: .destructive) { confirmsRemoveRecordings = true }
                .confirmationDialog("Удалить записи голоса?", isPresented: $confirmsRemoveRecordings, titleVisibility: .visible) {
                    Button("Удалить \(format(usage.voiceNoteBytes))", role: .destructive) {
                        Task {
                            await sync.store.removeAllVoiceRecordings()
                            await reload()
                        }
                    }
                } message: {
                    Text("Записи сотрутся с этого устройства. Закладки и текст заметок останутся.")
                }
        } header: {
            Text("Заметки голосом")
        } footer: {
            Text("Записи хранятся рядом с заметками книги, если в настройках «Отметить момент» включено «Хранить запись голоса». Они входят в место книг выше и в резервную копию, но не синхронизируются.")
        }
    }

    private func caches(_ usage: StorageUsage) -> some View {
        Section {
            ForEach(StorageCache.allCases, id: \.self) { cache in
                if let bytes = usage.caches[cache], bytes > 0 {
                    LabeledContent(cache.title, value: format(bytes))
                }
            }
            Button("Очистить кэш", role: .destructive) { confirmsClearCaches = true }
                .disabled(usage.cacheBytes == 0)
                .confirmationDialog("Очистить кэш?", isPresented: $confirmsClearCaches, titleVisibility: .visible) {
                    Button("Очистить \(format(usage.cacheBytes))", role: .destructive) {
                        StorageCache.allCases.forEach { $0.clear() }
                        Task { await reload() }
                    }
                } message: {
                    Text("Книги, заметки и место чтения не пострадают. Страницы будут вёрстаться заново, индекс поиска по книгам соберётся снова.")
                }
        } header: {
            Text("Кэш")
        } footer: {
            Text("Всё это приложение пересоберёт само, когда понадобится.")
        }
    }

    // MARK: - Действия

    private func reload() async {
        let usage = await sync.store.storageUsage()
        self.usage = usage
        pendingUpload = await sync.settleOffloaded(await sync.store.books())
        await reloadAutoOffload()
    }

    private func offload(ids: [UUID]) {
        run { records in await sync.offload(records.filter { ids.contains($0.id) }) }
    }

    private func restore(ids: [UUID]) {
        run { records in await sync.restore(records.filter { ids.contains($0.id) }) }
    }

    private func run(_ work: @escaping @MainActor ([BookRecord]) async -> [String]) {
        isWorking = true
        Task {
            failures = await work(await sync.store.books())
            await reload()
            isWorking = false
        }
    }

    private func format(_ bytes: Int64) -> String {
        bytes.formatted(.byteCount(style: .file))
    }
}

/// Книга: сколько весит и где лежит файл.
private struct BookUsageRow: View {
    let book: StorageUsage.Book
    let canOffload: Bool
    let isWorking: Bool
    let offload: () -> Void
    let restore: () -> Void

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(book.title).lineLimit(1)
                Text(book.authorLine).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            if book.isOffloaded {
                Image(systemName: "icloud").foregroundStyle(.secondary)
                    .accessibilityLabel(Text("В iCloud"))
            }
            Text(book.totalBytes.formatted(.byteCount(style: .file)))
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
        .contextMenu { actions }
        #if os(iOS)
        .swipeActions { actions.tint(book.isOffloaded ? .green : .blue) }
        #endif
    }

    @ViewBuilder
    private var actions: some View {
        if book.isOffloaded {
            Button("Вернуть на устройство", systemImage: "icloud.and.arrow.down", action: restore)
                .disabled(isWorking)
        } else if canOffload {
            Button("Выгрузить в iCloud", systemImage: "icloud.and.arrow.up", action: offload)
                .disabled(isWorking)
        }
    }
}

/// Полоса «что занимает место», как в настройках iPhone.
private struct UsageBar: View {
    let parts: [(String, Int64, Color)]

    var body: some View {
        let total = max(1, parts.reduce(0) { $0 + $1.1 })
        VStack(alignment: .leading, spacing: 8) {
            GeometryReader { proxy in
                HStack(spacing: 2) {
                    ForEach(parts.indices.filter { parts[$0].1 > 0 }, id: \.self) { index in
                        parts[index].2
                            .frame(width: max(3, proxy.size.width * CGFloat(parts[index].1) / CGFloat(total)))
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 4))
            }
            .frame(height: 10)
            HStack(spacing: 12) {
                ForEach(parts.indices, id: \.self) { index in
                    HStack(spacing: 4) {
                        Circle().fill(parts[index].2).frame(width: 8, height: 8)
                        Text(parts[index].0)
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }
}
