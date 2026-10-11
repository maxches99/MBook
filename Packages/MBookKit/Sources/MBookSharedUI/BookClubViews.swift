import MBookLibrary
import MBookReader
import Observation
import SwiftUI

// Асинхронный книжный клуб (ADR-098): ветка у значка на полях, список слоёв друзей
// в читалке и настройки клуба. Общие для iOS и Mac.

/// Кружок друга с инициалом; свой — цветом акцента и «Вы».
struct ClubAvatar: View {
    let initials: String
    let color: Int?
    var size: CGFloat = 24

    var body: some View {
        Circle()
            .fill(color.map { FamilyPalette.color($0) }.map { AnyShapeStyle($0.gradient) } ?? AnyShapeStyle(Color.accentColor.gradient))
            .frame(width: size, height: size)
            .overlay {
                Text(initials)
                    .font(.system(size: size * (initials.count > 1 ? 0.36 : 0.46), weight: .semibold))
                    .foregroundStyle(.white)
                    .minimumScaleFactor(0.5)
            }
            .accessibilityHidden(true)
    }
}

/// Ветка у значка друга: пометка, ответы, свой ответ и реакции.
public struct ClubThreadView: View {
    let club: BookClubReader
    let threadID: UUID
    @State private var reply = ""
    @FocusState private var editing: Bool

    public init(club: BookClubReader, threadID: UUID) {
        self.club = club
        self.threadID = threadID
    }

    public var body: some View {
        Group {
            if let thread = club.thread(threadID) {
                content(thread)
            } else {
                Text("Пометка больше не видна.")
                    .foregroundStyle(.secondary)
                    .padding()
            }
        }
        #if os(macOS)
        .frame(width: 380)
        .frame(minHeight: 220, maxHeight: 460)
        #endif
    }

    private func content(_ thread: BookClubReader.Thread) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if let quote = thread.quote {
                        Text("«\(quote)»")
                            .font(.callout)
                            .italic()
                            .foregroundStyle(.secondary)
                            .lineLimit(6)
                            .textSelection(.enabled)
                    }
                    row(thread.root, deletable: false)
                    ForEach(thread.replies) { item in
                        row(item, deletable: item.isMine)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
            }
            Divider()
            VStack(spacing: 8) {
                HStack(spacing: 6) {
                    let chosen = club.myReactions(in: threadID)
                    ForEach(BookClubReader.reactions, id: \.self) { emoji in
                        Button {
                            Task { await club.react(to: threadID, with: emoji) }
                        } label: {
                            Text(emoji)
                                .font(.title3)
                                .padding(4)
                                .background(chosen.contains(emoji) ? Color.accentColor.opacity(0.2) : .clear, in: Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(String(localized: "Реакция \(emoji)"))
                    }
                    Spacer()
                }
                HStack(alignment: .bottom) {
                    TextField("Ответить…", text: $reply, axis: .vertical)
                        .lineLimit(1...4)
                        .textFieldStyle(.roundedBorder)
                        .focused($editing)
                        .onSubmit(send)
                    Button("Отправить", action: send)
                        .disabled(reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding(12)
        }
    }

    private func send() {
        let text = reply
        reply = ""
        Task { await club.reply(to: threadID, text: text) }
    }

    @ViewBuilder
    private func row(_ item: BookClubReader.Item, deletable: Bool) -> some View {
        HStack(alignment: .top, spacing: 8) {
            ClubAvatar(initials: item.initials, color: item.color)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(item.author).font(.subheadline.weight(.semibold))
                    Text(item.date.formatted(date: .abbreviated, time: .omitted)).font(.caption).foregroundStyle(.secondary)
                }
                if let reaction = item.reaction {
                    Text(reaction).font(.title2)
                }
                if let text = item.text {
                    Text(text).font(.body).textSelection(.enabled)
                } else if item.reaction == nil {
                    Text("Цитата без заметки").font(.footnote).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
            if deletable {
                Button(role: .destructive) { club.deleteMine(item.id) } label: { Image(systemName: "trash") }
                    .buttonStyle(.borderless)
                    .font(.footnote)
                    .help("Удалить ответ")
                    .accessibilityLabel(String(localized: "Удалить ответ"))
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// «Пометки друзей» в читалке: слои по одному, что уже видно и сколько впереди —
/// без содержания; «Я уже прочитал(а) до этого места»; переход к пометке.
public struct FriendLayersView: View {
    let club: BookClubReader
    /// Конец текущего экрана — открыть пометки до него.
    let screenEnd: ReadPoint?
    let onGo: (FriendNote) -> Void
    @Environment(\.dismiss) private var dismiss

    public init(club: BookClubReader, screenEnd: ReadPoint?, onGo: @escaping (FriendNote) -> Void) {
        self.club = club
        self.screenEnd = screenEnd
        self.onGo = onGo
    }

    public var body: some View {
        NavigationStack {
            Form {
                if club.layers.isEmpty {
                    Section {
                        Text(club.isConfigured
                             ? String(localized: "У этой книги пока нет пометок друзей. Они появятся, когда кто-то из клуба откроет её у себя.")
                             : String(localized: "Пометок друзей у этой книги нет. Вступите в клуб в настройках («Книжный клуб») или откройте присланный файл «книга с заметками» и выберите «по мере чтения»."))
                            .foregroundStyle(.secondary)
                    }
                }
                ForEach(club.layers) { layer in
                    section(layer)
                }
                Section {
                    if let screenEnd, club.layers.contains(where: { club.aheadCount($0) > 0 }),
                       club.furthest.map({ screenEnd > $0 }) ?? true {
                        Button("Я уже прочитал(а) до этого места") { club.reveal(upTo: screenEnd) }
                    }
                    if club.isConfigured {
                        HStack {
                            if club.isRefreshing {
                                Label("Обновляю…", systemImage: "arrow.triangle.2.circlepath")
                            } else if let error = club.lastError {
                                Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                            } else if let last = club.lastRefresh {
                                Text("Обновлено в \(last.formatted(date: .omitted, time: .shortened))").foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("Обновить") { club.refresh() }.disabled(club.isRefreshing)
                        }
                    }
                } footer: {
                    Text("Пометка друга видна, только когда вы дочитали до её места — сами, страница за страницей. Отлистали назад — увиденное остаётся. Впереди — только число, без текста.")
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Пометки друзей")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Готово") { dismiss() } }
            }
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 420)
        #endif
    }

    private func section(_ layer: FriendLayer) -> some View {
        let visible = club.visibleNotes(layer).filter { $0.note.replyTo == nil || $0.note.kind != .reaction }
        let ahead = club.aheadCount(layer)
        return Section {
            Toggle("Показывать на полях", isOn: Binding(
                get: { !layer.isHidden },
                set: { club.setHidden(layer.id, hidden: !$0) }
            ))
            if !layer.isHidden {
                ForEach(visible.prefix(50)) { note in
                    Button {
                        onGo(note)
                        dismiss()
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            if note.note.kind == .quote {
                                Text("«\(note.note.anchor.text)»").lineLimit(2).foregroundStyle(.secondary)
                            }
                            if let reaction = note.note.reaction { Text(reaction) }
                            if let text = note.note.text { Text(text).lineLimit(3) }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(.plain)
                }
            }
        } header: {
            HStack(spacing: 8) {
                ClubAvatar(initials: layer.initials, color: layer.color, size: 20)
                Text(layer.name)
            }
        } footer: {
            Text(Self.summary(layer, visible: visible.count, ahead: ahead))
        }
    }

    static func summary(_ layer: FriendLayer, visible: Int, ahead: Int) -> String {
        var parts: [String] = []
        parts.append(String(localized: "Видно: \(visible)"))
        if ahead > 0 { parts.append(String(localized: "впереди пометок от \(layer.name): \(ahead)")) }
        if layer.lost > 0 { parts.append(String(localized: "не нашлось места в вашей копии: \(layer.lost)")) }
        switch layer.match {
        case .sameWork?, .sameText?: parts.append(String(localized: "другое издание — места найдены по тексту"))
        default: break
        }
        if layer.source == .file { parts.append(String(localized: "из присланного файла")) }
        return parts.joined(separator: " · ")
    }
}

// MARK: - Настройки

/// Настройки клуба на этом устройстве: папка, имя и цвет, делиться ли цитатами.
@MainActor
@Observable
final class BookClubSettingsModel {
    enum Status: Equatable {
        case idle
        case working
        case done(Int)
        case failed(String)
    }

    private(set) var folderName: String?
    private(set) var me: ClubMember
    private(set) var members: [ClubMember] = []
    private(set) var status: Status = .idle
    var shareMine: Bool {
        didSet { if shareMine != oldValue { BookClubSettings.setShareMine(shareMine) } }
    }

    let store: LibraryStore

    init(store: LibraryStore) {
        self.store = store
        me = BookClubSettings.me(fallbackName: FamilyShelfController.defaultName)
        shareMine = BookClubSettings.shareMine()
        folderName = BookClubSettings.folderURL()?.lastPathComponent
    }

    var isConfigured: Bool { folderName != nil }

    func chooseFolder(_ url: URL) {
        guard BookClubSettings.setFolder(url) else {
            status = .failed(String(localized: "Не получилось запомнить папку — выберите её ещё раз."))
            return
        }
        folderName = url.lastPathComponent
        passAll()
    }

    func leave() {
        BookClubSettings.leave()
        folderName = nil
        members = []
        status = .idle
    }

    func rename(_ name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != me.name else { return }
        me.name = trimmed
        me.updatedAt = Date()
        BookClubSettings.setMe(me)
    }

    func setColor(_ color: Int) {
        guard color != me.color else { return }
        me.color = color
        me.updatedAt = Date()
        BookClubSettings.setMe(me)
    }

    /// «Это я на другом устройстве»: пишем в тот же `members/<id>/`.
    func claim(_ member: ClubMember) {
        me = member
        BookClubSettings.setMe(member)
    }

    var otherMembers: [ClubMember] { members.filter { $0.id != me.id } }

    func loadMembers() {
        guard let folder = BookClubSettings.folderURL() else { return }
        Task {
            members = await Task.detached {
                let accessed = folder.startAccessingSecurityScopedResource()
                defer { if accessed { folder.stopAccessingSecurityScopedResource() } }
                return await FolderBookClubTransport(root: folder).members()
            }.value
        }
    }

    /// Все книги с цитатами или пометками клуба — опубликовать и забрать.
    func passAll() {
        guard status != .working else { return }
        status = .working
        let store = store
        Task {
            do {
                let result = try await BookClubSettings.withEngine(store: store) { engine in await engine.passAll() }
                if let failure = result?.failures.first {
                    status = .failed(failure)
                } else {
                    status = .done(result?.books ?? 0)
                }
            } catch {
                status = .failed(error.localizedDescription)
            }
            loadMembers()
        }
    }
}

public struct BookClubSettingsSection: View {
    @State private var model: BookClubSettingsModel
    @State private var isPicking = false
    @State private var name = ""
    @State private var confirmsLeave = false

    public init(store: LibraryStore) {
        _model = State(wrappedValue: BookClubSettingsModel(store: store))
    }

    public var body: some View {
        Section {
            LabeledContent("Папка") {
                HStack {
                    Text(model.folderName ?? String(localized: "Не выбрана")).foregroundStyle(.secondary)
                    Button(model.folderName == nil ? String(localized: "Выбрать…") : String(localized: "Сменить…")) { isPicking = true }
                }
            }
            if model.isConfigured {
                TextField("Ваше имя в клубе", text: $name)
                    .onSubmit { model.rename(name) }
                    .onChange(of: name) { _, value in model.rename(value) }
                HStack(spacing: 10) {
                    Text("Цвет")
                    Spacer()
                    ForEach(0..<ClubMember.paletteSize, id: \.self) { index in
                        Button { model.setColor(index) } label: {
                            Circle().fill(FamilyPalette.color(index))
                                .frame(width: 22, height: 22)
                                .overlay { if model.me.color == index { Circle().strokeBorder(.primary, lineWidth: 2) } }
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(String(localized: "Цвет \(index + 1)"))
                    }
                }
                if !model.otherMembers.isEmpty {
                    Menu("Это я на другом устройстве…") {
                        ForEach(model.otherMembers) { member in
                            Button(member.name) {
                                model.claim(member)
                                name = member.name
                            }
                        }
                    }
                }
                Toggle("Делиться моими цитатами и заметками", isOn: $model.shareMine)
                HStack {
                    statusLabel
                    Spacer()
                    Button("Сейчас") { model.passAll() }
                        .disabled(model.status == .working)
                }
                Button("Уйти из клуба", role: .destructive) { confirmsLeave = true }
            }
        } header: {
            Text("Книжный клуб")
        } footer: {
            Text("Общая папка — например, папка iCloud Drive, которой вы поделились с друзьями, или Dropbox. Цитаты и заметки друзей появляются у вас на полях книги, только когда вы дочитали до этого места, — спойлеров нет. Каждый пишет только свой файл. Если у вас несколько устройств, на втором выберите ту же папку и «Это я на другом устройстве».")
        }
        .onAppear {
            name = model.me.name
            model.loadMembers()
        }
        .fileImporter(isPresented: $isPicking, allowedContentTypes: [.folder]) { result in
            if case .success(let url) = result { model.chooseFolder(url) }
        }
        .confirmationDialog(String(localized: "Уйти из клуба на этом устройстве?"), isPresented: $confirmsLeave, titleVisibility: .visible) {
            Button("Уйти", role: .destructive) { model.leave() }
        } message: {
            Text("Папка и файлы в ней останутся. Пометки друзей, которые уже пришли, останутся в книгах, новые приходить перестанут.")
        }
    }

    @ViewBuilder
    private var statusLabel: some View {
        switch model.status {
        case .working:
            Label("Обновляю…", systemImage: "arrow.triangle.2.circlepath")
        case .failed(let message):
            Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
        case .done(let books):
            Label("Книг: \(books), участников: \(model.members.count)", systemImage: "checkmark.icloud").foregroundStyle(.secondary)
        case .idle:
            Text("Участников: \(model.members.count)").foregroundStyle(.secondary)
        }
    }
}
