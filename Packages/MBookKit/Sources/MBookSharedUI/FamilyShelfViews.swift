import MBookLibrary
import MBookSync
import SwiftUI
import UniformTypeIdentifiers

/// Цвета кружков участников: номер из `FamilyMember.color`.
enum FamilyPalette {
    static let colors: [Color] = [.blue, .green, .orange, .pink, .purple, .teal, .red, .indigo]

    static func color(_ index: Int) -> Color {
        colors[((index % colors.count) + colors.count) % colors.count]
    }
}

/// Кружок участника с инициалами; с процентом — под ним.
public struct FamilyAvatar: View {
    let member: FamilyMember?
    var percent: Int?
    var size: CGFloat = 26

    public init(member: FamilyMember?, percent: Int? = nil, size: CGFloat = 26) {
        self.member = member
        self.percent = percent
        self.size = size
    }

    public var body: some View {
        VStack(spacing: 2) {
            Circle()
                .fill(FamilyPalette.color(member?.color ?? 0).gradient)
                .frame(width: size, height: size)
                .overlay {
                    Text(member?.initials ?? "?")
                        .font(.system(size: size * 0.4, weight: .semibold))
                        .foregroundStyle(.white)
                }
            if let percent {
                Text("\(percent)%").font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
    }

    private var accessibilityText: String {
        let name = member?.name ?? String(localized: "Участник")
        if let percent { return String(localized: "\(name): прочитано \(percent)%") }
        return name
    }
}

/// Раздел «Общая полка» (ADR-081): книги семьи, кто положил, кто читает и где.
/// Книга открывается из общей папки и ложится в библиотеку; убрать её может
/// положивший или кто угодно — «для всех», с подтверждением.
public struct FamilyShelfView: View {
    @Bindable var family: FamilyShelfController
    let query: String
    let onOpen: (BookRecord) -> Void
    /// «Новое» считается от прошлого просмотра — пока полка на экране, плашки не гаснут.
    @State private var baseline: Date?
    @State private var appeared = false
    @State private var opening: String?
    @State private var removing: FamilyShelfEntry?
    @State private var message: String?

    public init(family: FamilyShelfController, query: String = "", onOpen: @escaping (BookRecord) -> Void) {
        self.family = family
        self.query = query
        self.onOpen = onOpen
    }

    private var visible: [FamilyShelfEntry] {
        let query = query.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return family.entries }
        return family.entries.filter { entry in
            ([entry.book.title, family.member(entry.addedBy)?.name ?? ""] + entry.book.authors).contains { $0.localizedStandardContains(query) }
        }
    }

    public var body: some View {
        Group {
            if !family.isConfigured {
                ContentUnavailableView {
                    Label("Общая полка не настроена", systemImage: "person.2")
                } description: {
                    Text("Выберите общую папку в настройках — например, папку iCloud Drive, которой вы поделились с семьёй. Книги, которые туда положат, увидят все.")
                }
            } else if family.entries.isEmpty {
                ContentUnavailableView {
                    Label("На общей полке пусто", systemImage: "person.2")
                } description: {
                    Text("Положите книгу из её карточки или меню — «Положить на общую полку». Её увидят все, кто выбрал эту папку.")
                }
            } else if visible.isEmpty {
                ContentUnavailableView.search(text: query)
            } else {
                list
            }
        }
        .navigationTitle("Общая полка")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { family.syncNow() } label: { Label("Обновить", systemImage: "arrow.clockwise") }
                    .disabled(family.status == .syncing || !family.isConfigured)
                    .help("Обновить общую полку")
            }
        }
        .onAppear {
            guard !appeared else { return }
            appeared = true
            baseline = family.seenAt
            family.syncNow()
        }
        .onDisappear {
            appeared = false
            family.markSeen()
        }
        .confirmationDialog(
            removing.map { removeTitle($0) } ?? "",
            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
            titleVisibility: .visible
        ) {
            Button(removing.map { FamilyShelfMerge.needsConfirmation($0, me: family.me.id) } == true
                   ? String(localized: "Удалить для всех") : String(localized: "Убрать с общей полки"), role: .destructive) {
                guard let entry = removing else { return }
                removing = nil
                Task { message = await family.remove(entry) }
            }
        } message: {
            if let entry = removing { Text(removeMessage(entry)) }
        }
        .alert(String(localized: "Не получилось"), isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("Ладно", role: .cancel) { message = nil }
        } message: {
            Text(message ?? "")
        }
    }

    private var list: some View {
        List {
            if case .failed(let text) = family.status {
                Label(text, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            }
            ForEach(visible) { entry in
                Button { open(entry) } label: { row(entry) }
                    .buttonStyle(.plain)
                    .contextMenu { actions(entry) }
                    #if os(iOS)
                    .swipeActions {
                        Button(role: .destructive) { removing = entry } label: { Label("Убрать", systemImage: "trash") }
                    }
                    #endif
            }
        }
    }

    @ViewBuilder
    private func actions(_ entry: FamilyShelfEntry) -> some View {
        Button(family.snapshot.local[entry.book.hash] == nil ? String(localized: "Открыть и добавить в библиотеку") : String(localized: "Открыть"),
               systemImage: "book") { open(entry) }
        Button(FamilyShelfMerge.needsConfirmation(entry, me: family.me.id) ? String(localized: "Удалить для всех…") : String(localized: "Убрать с общей полки…"),
               systemImage: "trash", role: .destructive) { removing = entry }
    }

    private func row(_ entry: FamilyShelfEntry) -> some View {
        HStack(alignment: .top, spacing: 12) {
            FamilyCover(family: family, entry: entry)
                .frame(width: 44, height: 64)
                .clipShape(RoundedRectangle(cornerRadius: 4))
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline) {
                    Text(entry.book.title).font(.headline).lineLimit(2)
                    if family.isNew(entry, since: baseline) {
                        Text("Новое")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.accentColor, in: Capsule())
                            .foregroundStyle(.white)
                    }
                }
                if !entry.book.authors.isEmpty {
                    Text(entry.book.authors.joined(separator: ", ")).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                }
                HStack(spacing: 6) {
                    FamilyAvatar(member: family.member(entry.addedBy), size: 16)
                    Text(addedLine(entry)).font(.caption).foregroundStyle(.secondary)
                }
                let readers = family.readers(of: entry)
                if !readers.isEmpty {
                    HStack(spacing: 8) {
                        ForEach(readers, id: \.memberID) { reader in
                            FamilyAvatar(member: family.member(reader.memberID), percent: reader.percent)
                        }
                    }
                    .padding(.top, 2)
                }
            }
            Spacer(minLength: 0)
            if opening == entry.id {
                ProgressView()
            } else if family.snapshot.local[entry.book.hash] != nil {
                Image(systemName: "checkmark.circle").foregroundStyle(.secondary)
                    .help("Уже в вашей библиотеке")
                    .accessibilityLabel("Уже в вашей библиотеке")
            } else {
                Image(systemName: "icloud.and.arrow.down").foregroundStyle(.secondary)
                    .help("Откроется из общей папки")
                    .accessibilityLabel("Откроется из общей папки")
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }

    private func addedLine(_ entry: FamilyShelfEntry) -> String {
        let name = entry.addedBy == family.me.id ? String(localized: "вы") : (family.member(entry.addedBy)?.name ?? String(localized: "кто-то"))
        return String(localized: "Положил(а): \(name) · \(entry.book.addedAt.formatted(date: .abbreviated, time: .omitted))")
    }

    private func removeTitle(_ entry: FamilyShelfEntry) -> String {
        FamilyShelfMerge.needsConfirmation(entry, me: family.me.id)
            ? String(localized: "Удалить «\(entry.book.title)» для всех?")
            : String(localized: "Убрать «\(entry.book.title)» с общей полки?")
    }

    private func removeMessage(_ entry: FamilyShelfEntry) -> String {
        let name = family.member(entry.addedBy)?.name ?? String(localized: "другой участник")
        return FamilyShelfMerge.needsConfirmation(entry, me: family.me.id)
            ? String(localized: "Книгу положил(а) \(name). Она пропадёт с общей полки у всей семьи; копии в личных библиотеках останутся.")
            : String(localized: "Книга пропадёт с общей полки у всей семьи; копии в личных библиотеках останутся.")
    }

    private func open(_ entry: FamilyShelfEntry) {
        guard opening == nil else { return }
        opening = entry.id
        Task {
            defer { opening = nil }
            do {
                onOpen(try await family.open(entry))
            } catch {
                message = error.localizedDescription
            }
        }
    }
}

/// Обложка книги общей полки — `books/<хеш>.cover`, если её положили.
struct FamilyCover: View {
    let family: FamilyShelfController
    let entry: FamilyShelfEntry
    @State private var image: Image?

    var body: some View {
        ZStack {
            if let image {
                Color.clear.overlay { image.resizable().aspectRatio(contentMode: .fill) }
            } else {
                LinearGradient(colors: [.indigo.opacity(0.8), .teal.opacity(0.7)], startPoint: .topLeading, endPoint: .bottomTrailing)
                    .overlay { Image(systemName: "book.closed").foregroundStyle(.white.opacity(0.85)) }
            }
        }
        .task(id: entry.id) {
            guard let data = await family.cover(for: entry) else { return }
            #if os(iOS)
            if let picture = UIImage(data: data) { image = Image(uiImage: picture) }
            #else
            if let picture = NSImage(data: data) { image = Image(nsImage: picture) }
            #endif
        }
    }
}

/// «Положить на общую полку» — в карточке книги (iOS) и в меню книги (Mac).
/// Книга уже на полке — строка о том, кто её положил.
public struct FamilyShelfPutButton: View {
    let record: BookRecord
    @Environment(FamilyShelfController.self) private var family: FamilyShelfController?
    @State private var working = false
    @State private var message: String?

    public init(record: BookRecord) {
        self.record = record
    }

    public var body: some View {
        if let family, family.isConfigured, !record.format.isAudio {
            if let entry = family.entry(hash: record.contentHash) {
                let name = entry.addedBy == family.me.id ? String(localized: "вы") : (family.member(entry.addedBy)?.name ?? "")
                Label(String(localized: "На общей полке — положил(а) \(name)"), systemImage: "person.2.fill")
                    .foregroundStyle(.secondary)
            } else {
                Button(working ? String(localized: "Кладу на общую полку…") : String(localized: "Положить на общую полку"),
                       systemImage: "person.2") {
                    working = true
                    Task {
                        message = await family.put(record)
                        working = false
                    }
                }
                .disabled(working)
                .alert(String(localized: "Не получилось"), isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
                    Button("Ладно", role: .cancel) { message = nil }
                } message: {
                    Text(message ?? "")
                }
            }
        }
    }
}

/// Настройки общей полки: папка, кто я, чем делюсь.
public struct FamilyShelfSettingsSection: View {
    @Bindable var family: FamilyShelfController
    @State private var isPicking = false
    @State private var name = ""
    @State private var confirmsLeave = false

    public init(family: FamilyShelfController) {
        self.family = family
    }

    public var body: some View {
        Section {
            LabeledContent("Папка") {
                HStack {
                    Text(family.folderName ?? String(localized: "Не выбрана")).foregroundStyle(.secondary)
                    Button(family.folderName == nil ? String(localized: "Выбрать…") : String(localized: "Сменить…")) { isPicking = true }
                }
            }
            if family.isConfigured {
                TextField("Ваше имя на полке", text: $name)
                    .onSubmit { family.rename(name) }
                    .onChange(of: name) { _, value in family.rename(value) }
                HStack(spacing: 10) {
                    Text("Цвет")
                    Spacer()
                    ForEach(0..<FamilyMember.paletteSize, id: \.self) { index in
                        Button { family.setColor(index) } label: {
                            Circle().fill(FamilyPalette.color(index))
                                .frame(width: 22, height: 22)
                                .overlay { if family.me.color == index { Circle().strokeBorder(.primary, lineWidth: 2) } }
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(String(localized: "Цвет \(index + 1)"))
                    }
                }
                if !family.otherMembers.isEmpty {
                    Menu("Это я на другом устройстве…") {
                        ForEach(family.otherMembers) { member in
                            Button(member.name) {
                                family.claim(member)
                                name = member.name
                            }
                        }
                    }
                }
                Toggle("Делиться местом чтения", isOn: $family.privacy.shareProgress)
                Toggle("Делиться моими цитатами с семьёй", isOn: $family.privacy.shareQuotes)
                Toggle("Показывать цитаты семьи", isOn: $family.privacy.showFamilyQuotes)
                HStack {
                    statusLabel
                    Spacer()
                    Button("Сейчас") { family.syncNow() }
                        .disabled(family.status == .syncing)
                }
                Button("Уйти с общей полки", role: .destructive) { confirmsLeave = true }
            }
        } header: {
            Text("Общая полка")
        } footer: {
            Text("Вторая библиотека в общей папке — например, в папке iCloud Drive, которой вы поделились с семьёй, или в Dropbox. Книги, положенные на полку, видят все; у каждого — свои места чтения и цитаты. Цитаты семьи показываются отдельным слоем с подписью, не вперемешку с вашими. Если у вас несколько устройств, на втором выберите ту же папку и «Это я на другом устройстве».")
        }
        .onAppear { name = family.me.name }
        .fileImporter(isPresented: $isPicking, allowedContentTypes: [.folder]) { result in
            if case .success(let url) = result { family.chooseFolder(url) }
        }
        .confirmationDialog(String(localized: "Уйти с общей полки на этом устройстве?"), isPresented: $confirmsLeave, titleVisibility: .visible) {
            Button("Уйти", role: .destructive) { family.leave() }
        } message: {
            Text("Папка и книги в ней останутся, книги в вашей библиотеке — тоже. Цитаты семьи пропадут из книг.")
        }
    }

    @ViewBuilder
    private var statusLabel: some View {
        switch family.status {
        case .syncing:
            Label("Обновляю…", systemImage: "arrow.triangle.2.circlepath")
        case .failed(let message):
            Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
        case .idle:
            if let last = family.lastSync {
                Label("\(last.formatted(date: .omitted, time: .shortened)) · книг: \(family.entries.count), участников: \(family.snapshot.members.count)",
                      systemImage: "checkmark.icloud")
                    .foregroundStyle(.secondary)
            } else {
                Text("Ещё не обновлялась").foregroundStyle(.secondary)
            }
        }
    }
}
