import CoreTransferable
import Foundation
import GroupActivities
import MBookDomain
import MBookLibrary
import MBookReader
import Observation
import UniformTypeIdentifiers
import os

/// Активность SharePlay «Читать вместе» (ADR-100): книга, которую открыл начавший.
/// Участники ищут свою копию по ней — файл в активность не кладётся.
public struct ReadTogetherActivity: GroupActivity, Sendable {
    public static let activityIdentifier = "com.maxchesnikov.mbook.read-together"

    public var book: ReadTogetherBook

    public init(book: ReadTogetherBook) {
        self.book = book
    }

    public var metadata: GroupActivityMetadata {
        var metadata = GroupActivityMetadata()
        metadata.title = String(localized: "Читать вместе")
        let authors = book.authors.joined(separator: ", ")
        metadata.subtitle = authors.isEmpty ? book.title : "\(book.title) — \(authors)"
        metadata.type = .generic
        metadata.supportsContinuationOnTV = false
        return metadata
    }
}

/// Приглашение для «Поделиться → SharePlay»: системный лист превращает его в активность.
public struct ReadTogetherInvite: Transferable, Sendable {
    public let book: ReadTogetherBook

    public init(book: ReadTogetherBook) {
        self.book = book
    }

    public static var transferRepresentation: some TransferRepresentation {
        GroupActivityTransferRepresentation { invite in
            // Начавший через «Поделиться» ведёт: у сессии нет другого способа сказать
            // на iOS 17 и macOS 14, что её начали здесь.
            await MainActor.run { ReadTogetherCenter.invitedAt = Date() }
            return ReadTogetherActivity(book: invite.book)
        }
    }
}

/// Файл книги во вложениях сессии — тому, у кого книги нет.
struct ReadTogetherFile: Transferable, Sendable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .data) { file in
            SentTransferredFile(file.url)
        } importing: { received in
            let folder = FileManager.default.temporaryDirectory
                .appendingPathComponent("ReadTogether-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let target = folder.appendingPathComponent(received.file.lastPathComponent)
            try FileManager.default.copyItem(at: received.file, to: target)
            return ReadTogetherFile(url: target)
        }
    }
}

/// Сведения о вложенном файле: какая книга и как назывался файл (по расширению
/// импорт узнаёт формат).
struct ReadTogetherFileInfo: Codable, Sendable {
    var book: ReadTogetherBook
    var fileName: String
}

/// Сессия «Читать вместе» на всё приложение: слушает SharePlay, находит книгу, держит
/// общее состояние (`ReadTogetherState`) и связывает его с открытой читалкой.
@MainActor
@Observable
public final class ReadTogetherCenter: ReadTogetherActions {
    public enum Phase: Equatable, Sendable {
        case idle
        /// Активность запущена, ждём сессию.
        case starting
        /// Сессия идёт, книга есть.
        case active
        /// Сессия идёт, а книги нет: попросить файл или выйти.
        case needsBook
    }

    public private(set) var phase: Phase = .idle
    public private(set) var book: ReadTogetherBook?
    public private(set) var match: ReadTogetherMatch = .missing
    public private(set) var state: ReadTogetherState?
    /// Кто в сессии сейчас (id участников SharePlay).
    public private(set) var activeIDs: Set<UUID> = []
    /// Следовать за ведущим или читать свободно, видя, где он.
    public var followsLeader = true {
        didSet {
            guard followsLeader != oldValue else { return }
            if followsLeader { followLeader(force: true) }
        }
    }
    /// Одноразовое сообщение: «нужна та же книга», ошибка SharePlay, файл получен.
    public var notice: String?
    /// Файл попросили и ждём.
    public private(set) var isAwaitingFile = false
    /// Файл уже отдали в этой сессии — второй раз не кладём.
    public private(set) var hasSentFile = false

    /// Когда отдали приглашение через «Поделиться» — значит, ведём мы.
    static var invitedAt: Date?

    private let store: LibraryStore
    private weak var reader: ReaderViewModel?
    private var session: GroupSession<ReadTogetherActivity>?
    private var messenger: GroupSessionMessenger?
    private var journal: GroupSessionJournal?
    private var sessionTasks: [Task<Void, Never>] = []
    private var listenTask: Task<Void, Never>?
    private var placeTask: Task<Void, Never>?
    private var followTask: Task<Void, Never>?
    private var claimTask: Task<Void, Never>?
    /// Сами запустили активность — ведём.
    private var startedHere = false
    /// Листаем за ведущим: это не своё листание.
    private var applyingRemote = false
    /// Ведомый уже стоит у ведущего: дальше своё листание переключает на «свободно».
    private var followReady = false
    private var handledAttachments: Set<UUID> = []
    private let log = Logger(subsystem: "com.maxchesnikov.mbook", category: "ReadTogether")

    private var importObserver: (any NSObjectProtocol)?

    public init(store: LibraryStore) {
        self.store = store
        // Книгу, которой не было, добавили сами (из «Файлов», по Wi-Fi, присланной
        // `.mbookshare`) — присоединиться, не выходя из сессии.
        importObserver = NotificationCenter.default.addObserver(forName: .libraryBookImported, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                Task { await self.recheckLibrary() }
            }
        }
    }

    /// Есть открытая читалка — вопросы сессии показывает она, а не полка.
    public var hasReader: Bool { reader != nil }

    /// Книги не было: посмотреть на полку ещё раз.
    public func recheckLibrary() async {
        guard phase == .needsBook, let book else { return }
        if let record = ReadTogetherMatch.find(book, in: await store.books()).record { bookArrived(record) }
    }

    // MARK: - Что показать

    public var isLeader: Bool { state?.isLeader(active: activeIDs) ?? false }
    public var leaderID: UUID? { state?.leaderID(active: activeIDs) }

    /// Идёт сессия по книге, открытой в этой читалке.
    public func isActive(for model: ReaderViewModel) -> Bool {
        phase == .active && match.record?.id == model.record.id
    }

    public func name(of id: UUID) -> String {
        if id == state?.me { return String(localized: "Вы") }
        return state?.participants[id]?.value.name ?? String(localized: "Участник")
    }

    /// Остальные участники: имя и есть ли у них книга.
    public var others: [(id: UUID, participant: ReadTogetherParticipant)] {
        guard let state else { return [] }
        return state.others
            .filter { activeIDs.isEmpty || activeIDs.contains($0.key) }
            .sorted { $0.key.uuidString < $1.key.uuidString }
            .map { ($0.key, $0.value) }
    }

    /// Строка состояния: «Ведёте вы» или «Ведёт Анна».
    public var statusLine: String {
        guard let leader = leaderID else { return String(localized: "Читаем вместе") }
        if leader == state?.me { return String(localized: "Ведёте вы") }
        return String(localized: "Ведёт \(name(of: leader))")
    }

    /// Ведомый читает свободно, и ведущий не на его экране — показать «К ведущему».
    public var leaderIsElsewhere: Bool {
        guard !isLeader, let reader, let place = state?.leaderPlace(active: activeIDs) else { return false }
        return ReadTogetherPaging.step(for: place, mine: match.availability, screen: reader.togetherScreen) != .stay
    }

    /// Где ведущий — долей книги: «Анна — 42 %».
    public var leaderProgression: Double? { state?.leaderPlace(active: activeIDs)?.locator.progression }

    /// Кто просит файл книги.
    public var fileRequests: [UUID] { state.map { Array($0.fileRequests).sorted { $0.uuidString < $1.uuidString } } ?? [] }

    // MARK: - Начать

    /// Слушать сессии с запуска приложения: присоединиться можно и с закрытой книгой.
    public func listen() {
        guard listenTask == nil else { return }
        listenTask = Task { [weak self] in
            for await session in ReadTogetherActivity.sessions() {
                guard let self else { return }
                await self.configure(session)
            }
        }
    }

    /// «Читать вместе»: начать SharePlay с этой книгой — в звонке FaceTime сразу, без
    /// звонка система предложит, с кем.
    public func start(with record: BookRecord) async {
        guard ReadTogetherFilePolicy.isReadTogether(record.format) else {
            notice = String(localized: "Вместе читаются книги с текстом: EPUB, FB2, TXT и похожие. Сканы, комиксы и аудиокниги — нет.")
            return
        }
        if session != nil { leave() }
        let activity = ReadTogetherActivity(book: ReadTogetherBook(record: record))
        switch await activity.prepareForActivation() {
        case .activationPreferred:
            startedHere = true
            phase = .starting
            do {
                if try await activity.activate() == false {
                    phase = .idle
                    startedHere = false
                }
            } catch {
                log.error("SharePlay не запустился: \(error.localizedDescription, privacy: .public)")
                phase = .idle
                startedHere = false
                notice = String(localized: "SharePlay не запустился: \(error.localizedDescription)")
            }
        case .activationDisabled:
            notice = String(localized: "SharePlay выключен. Начните звонок FaceTime или включите SharePlay в настройках.")
        case .cancelled:
            break
        @unknown default:
            break
        }
    }

    private func configure(_ session: GroupSession<ReadTogetherActivity>) async {
        cleanUp()
        self.session = session
        let book = session.activity.book
        self.book = book
        var state = ReadTogetherState(me: session.localParticipant.id)
        match = ReadTogetherMatch.find(book, in: await store.books())

        let messenger = GroupSessionMessenger(session: session, deliveryMode: .reliable)
        self.messenger = messenger
        let journal = GroupSessionJournal(session: session)
        self.journal = journal

        sessionTasks.append(Task { [weak self] in
            for await (data, _) in messenger.messages(of: Data.self) {
                self?.receive(data)
            }
        })
        sessionTasks.append(Task { [weak self] in
            for await participants in session.$activeParticipants.values {
                self?.participantsChanged(Set(participants.map(\.id)))
            }
        })
        sessionTasks.append(Task { [weak self] in
            for await value in session.$state.values {
                if case .invalidated = value { self?.sessionEnded() }
            }
        })
        sessionTasks.append(Task { [weak self] in
            for await attachments in journal.attachments {
                await self?.received(attachments)
            }
        })
        session.join()

        let hello = state.hello(name: SharingProfile.senderName(), availability: match.availability)
        let leads = startedHere || (Self.invitedAt.map { Date().timeIntervalSince($0) < 600 } ?? false) || locallyInitiated(session)
        var lead: ReadTogetherMessage?
        if leads { lead = state.setLeader(state.me) }
        self.state = state
        startedHere = false
        Self.invitedAt = nil
        send(hello)
        if let lead { send(lead) }
        // Ведущего никто не назначил (начавший на старой версии, сообщение потерялось) —
        // через пару секунд его возьмёт участник с наименьшим id: у всех он один.
        claimTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            self?.claimIfLeaderless()
        }

        phase = match.record == nil ? .needsBook : .active
        if let record = match.record {
            if reader?.record.id == record.id {
                bind()
            } else {
                IntentRouter.shared.openBook = record.id
            }
        }
        if case .similar = match {
            notice = String(localized: "У вас другая редакция этой книги — место будет по доле книги, без общих выделений.")
        }
    }

    private func locallyInitiated(_ session: GroupSession<ReadTogetherActivity>) -> Bool {
        if #available(iOS 18.0, macOS 15.0, *) { return session.isLocallyInitiated }
        return false
    }

    private func claimIfLeaderless() {
        guard var state, state.leader == nil else { return }
        let candidates = activeIDs.union([state.me])
        guard candidates.min(by: { $0.uuidString < $1.uuidString }) == state.me else { return }
        let message = state.setLeader(state.me)
        self.state = state
        send(message)
        refreshMarks()
    }

    // MARK: - Читалка

    /// Читалка открылась: если это книга сессии — связать.
    public func attach(_ model: ReaderViewModel) {
        reader = model
        if phase == .active, match.record?.id == model.record.id { bind() }
    }

    /// Читалка закрылась.
    public func detach(_ model: ReaderViewModel) {
        guard reader === model else { return }
        unbind(model)
        reader = nil
    }

    private func bind() {
        guard let reader else { return }
        followReady = false
        reader.together.isActive = true
        reader.together.actions = self
        reader.onPageMoved = { [weak self] in self?.pageMoved() }
        reader.onSpeechMoved = { [weak self] in self?.speechMoved() }
        refreshMarks()
        if isLeader { pageMoved() } else { followLeader(force: true) }
    }

    private func unbind(_ model: ReaderViewModel) {
        model.together.isActive = false
        model.together.isPointing = false
        model.together.marks = []
        model.together.actions = nil
        model.onPageMoved = nil
        model.onSpeechMoved = nil
    }

    /// Своя страница сдвинулась: ведущий шлёт место, ведомый, листая сам, уходит в
    /// «свободно».
    private func pageMoved() {
        guard phase == .active, reader != nil else { return }
        if isLeader {
            // Листают быстро — шлём последнее место, а не каждую мелькнувшую страницу.
            placeTask?.cancel()
            placeTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(150))
                guard !Task.isCancelled else { return }
                self?.sendPlace()
            }
        } else if followsLeader, followReady, !applyingRemote, leaderIsElsewhere {
            followsLeader = false
            notice = String(localized: "Вы листаете сами. «К ведущему» вернёт к его странице.")
        }
        refreshMarks()
    }

    private func sendPlace() {
        guard var state, let reader, var locator = reader.pageStartLocator else { return }
        locator.progression = reader.progression
        let message = state.move(to: ReadTogetherPlace(locator: locator, exact: match.availability == .same))
        self.state = state
        send(message)
    }

    /// Сменилось читаемое вслух предложение: у ведущего — указка всем.
    private func speechMoved() {
        guard phase == .active, isLeader, var state, let reader else { return }
        if let span = reader.speechSpan {
            let pointer = ReadTogetherPointer(kind: .reading, spineIndex: span.spineIndex, start: span.start, end: span.end,
                                              exact: match.availability == .same)
            guard state.currentPointer != pointer else { return }
            let message = state.point(pointer)
            self.state = state
            send(message)
        } else if state.currentPointer?.kind == .reading {
            let message = state.point(nil)
            self.state = state
            send(message)
        }
        refreshMarks()
    }

    /// Пойти за ведущим, если он не на экране. `force` — сразу, не дожидаясь своего листания.
    private func followLeader(force: Bool = false) {
        guard phase == .active, followsLeader, !isLeader, let reader, reader.chapter != nil,
              let place = state?.leaderPlace(active: activeIDs) else { return }
        let step = ReadTogetherPaging.step(for: place, mine: match.availability, screen: reader.togetherScreen)
        guard step != .stay else {
            followReady = true
            return
        }
        followTask?.cancel()
        followTask = Task { [weak self, weak reader] in
            guard let self, let reader else { return }
            self.applyingRemote = true
            defer { self.applyingRemote = false }
            switch step {
            case .stay: break
            case .reveal(let spine, let offset): await reader.follow(spineIndex: spine, offset: offset)
            case .progression(let value): await reader.follow(progression: value)
            }
            self.followReady = true
            self.refreshMarks()
        }
    }

    /// Отметки на странице: общие выделения, указка, строка ведущего.
    private func refreshMarks() {
        guard let reader, let state, reader.together.isActive else { return }
        // Смещения верны только между копиями того же файла.
        let exactHere = match.availability == .same
        var marks: [ReadTogetherOverlay.Mark] = []
        if exactHere {
            for highlight in state.visibleHighlights where highlight.exact {
                marks.append(.init(
                    id: highlight.id, kind: .shared, spineIndex: highlight.spineIndex, start: highlight.start, end: highlight.end,
                    colorIndex: state.colorIndex(of: highlight.author), isMine: highlight.author == state.me,
                    author: name(of: highlight.author), text: highlight.text
                ))
            }
            if let pointer = state.pointer, let value = pointer.value, value.exact {
                marks.append(.init(kind: .pointer, spineIndex: value.spineIndex, start: value.start, end: value.end,
                                   colorIndex: state.colorIndex(of: pointer.stamp.author), isMine: pointer.stamp.author == state.me))
            }
        }
        if !isLeader, let leader = leaderID, let place = state.leaderPlace(active: activeIDs),
           ReadTogetherPaging.showsMark(for: place, mine: match.availability) {
            marks.append(.init(kind: .leaderLine, spineIndex: place.locator.spineIndex, start: place.locator.characterOffset,
                               end: place.locator.characterOffset + 1, colorIndex: state.colorIndex(of: leader), isMine: false))
        }
        if reader.together.marks != marks { reader.together.marks = marks }
    }

    // MARK: - Действия участника

    /// «К ведущему»: снова следовать и сразу встать на его страницу.
    public func goToLeader() {
        followsLeader = true
        followLeader(force: true)
    }

    /// «Вести мне».
    public func takeLead() { passLead(to: state?.me) }

    /// Передать ведущего участнику.
    public func passLead(to id: UUID?) {
        guard var state, let id else { return }
        let message = state.setLeader(id)
        self.state = state
        send(message)
        if id == state.me { sendPlace() } else { followLeader(force: true) }
        refreshMarks()
    }

    /// «Я здесь» тапом: включить или выключить.
    public func setPointing(_ on: Bool) {
        reader?.together.isPointing = on
        if !on, var state, let pointer = state.pointer, pointer.stamp.author == state.me, pointer.value?.kind == .here {
            let message = state.point(nil)
            self.state = state
            send(message)
            refreshMarks()
        }
    }

    public func share(spineIndex: Int, start: Int, end: Int, text: String) {
        guard var state else { return }
        let highlight = ReadTogetherHighlight(author: state.me, spineIndex: spineIndex, start: start, end: end, text: text,
                                              exact: match.availability == .same)
        let message = state.share(highlight)
        self.state = state
        send(message)
        refreshMarks()
    }

    public func point(spineIndex: Int, start: Int, end: Int) {
        guard var state else { return }
        let message = state.point(ReadTogetherPointer(kind: .here, spineIndex: spineIndex, start: start, end: end,
                                                      exact: match.availability == .same))
        self.state = state
        send(message)
        refreshMarks()
    }

    public func unshare(_ id: UUID) {
        guard var state else { return }
        let message = state.unshare(id)
        self.state = state
        send(message)
        refreshMarks()
    }

    /// «Сохранить себе» все общие выделения этой главы — цитатами.
    public func saveAllShared() -> Int {
        guard let reader else { return 0 }
        let marks = reader.together.marks.filter { $0.kind == .shared && !$0.isMine && $0.spineIndex == reader.position.spineIndex }
        return marks.compactMap { reader.saveTogetherHighlight($0) }.count
    }

    /// Выйти из сессии: остальные продолжат, ведущего выберут из оставшихся.
    public func leave() {
        if var state {
            let message = state.leave()
            self.state = state
            if let messenger, let data = try? message.encoded() {
                messenger.send(data) { _ in }
            }
        }
        session?.leave()
        cleanUp()
    }

    // MARK: - Файл книги

    /// «Попросить файл»: у кого книга есть, тот увидит просьбу и решит сам.
    public func requestFile() {
        guard let state else { return }
        isAwaitingFile = true
        send(state.requestFile())
    }

    /// Отдать файл всем, у кого книги нет. Только с согласия того, чей файл.
    public func sendFile() async {
        guard var state, let journal, let book, let record = match.record, match.availability == .same else { return }
        for id in state.fileRequests { state.dismissFileRequest(from: id) }
        self.state = state
        switch ReadTogetherFilePolicy.verdict(for: record) {
        case .allowed:
            break
        case .tooLarge:
            notice = String(localized: "Файл слишком большой для SharePlay. Отправьте книгу через «Поделиться книгой с заметками», AirDrop или Почту.")
            return
        case .unsupported:
            notice = String(localized: "Такую книгу через SharePlay не отправить.")
            return
        }
        guard !hasSentFile else { return }
        let url = await store.fileURL(for: record)
        do {
            _ = try await journal.add(ReadTogetherFile(url: url), metadata: ReadTogetherFileInfo(book: book, fileName: url.lastPathComponent))
            hasSentFile = true
        } catch {
            notice = String(localized: "Файл не отправился: \(error.localizedDescription)")
        }
    }

    /// Не отдавать файл.
    public func declineFileRequests() {
        guard var state else { return }
        for id in state.fileRequests { state.dismissFileRequest(from: id) }
        self.state = state
    }

    /// Вложения сессии изменились: если это наша книга и мы её ждём — взять.
    private func received(_ attachments: [GroupSessionJournal.Attachment]) async {
        for attachment in attachments where !handledAttachments.contains(attachment.id) {
            handledAttachments.insert(attachment.id)
            guard match.record == nil, let book,
                  let info = try? await attachment.loadMetadata(of: ReadTogetherFileInfo.self),
                  info.book.contentHash == book.contentHash else { continue }
            do {
                let file = try await attachment.load(ReadTogetherFile.self)
                let named = file.url.deletingLastPathComponent().appendingPathComponent(info.fileName)
                if named != file.url {
                    try? FileManager.default.removeItem(at: named)
                    try FileManager.default.moveItem(at: file.url, to: named)
                }
                defer { try? FileManager.default.removeItem(at: named.deletingLastPathComponent()) }
                let record: BookRecord
                switch try await store.importBook(from: named) {
                case .imported(let value), .duplicate(let value): record = value
                }
                bookArrived(record)
            } catch {
                notice = String(localized: "Файл книги не принят: \(error.localizedDescription)")
            }
        }
    }

    private func bookArrived(_ record: BookRecord) {
        guard let book else { return }
        isAwaitingFile = false
        match = record.contentHash == book.contentHash ? .same(record) : .similar(record)
        phase = .active
        if var state {
            let hello = state.hello(name: SharingProfile.senderName(), availability: match.availability)
            self.state = state
            send(hello)
        }
        IntentRouter.shared.openBook = record.id
    }

    // MARK: - Сообщения

    private func send(_ message: ReadTogetherMessage, to participants: Set<UUID>? = nil) {
        guard let messenger, let session, let data = try? message.encoded() else { return }
        let targets: Participants
        if let participants {
            let chosen = session.activeParticipants.filter { participants.contains($0.id) }
            guard !chosen.isEmpty else { return }
            targets = .only(chosen)
        } else {
            targets = .all
        }
        let log = log
        messenger.send(data, to: targets) { error in
            if let error { log.error("Сообщение не ушло: \(error.localizedDescription, privacy: .public)") }
        }
    }

    private func receive(_ data: Data) {
        guard var state, let message = ReadTogetherMessage.decode(data) else { return }
        let changes = state.apply(message)
        self.state = state
        guard !changes.isEmpty else { return }
        if changes.contains(.leader) || changes.contains(.place) { followLeader() }
        if !changes.isDisjoint(with: [.leader, .place, .highlights, .pointer, .participants]) { refreshMarks() }
        // Сами стали ведущим (передали нам) — участникам нужна наша страница.
        if changes.contains(.leader), isLeader { sendPlace() }
    }

    private func participantsChanged(_ ids: Set<UUID>) {
        let wasLeader = isLeader
        let newcomers = ids.subtracting(activeIDs).subtracting(state.map { [$0.me] } ?? [])
        activeIDs = ids
        // Новичку — всё состояние разом: место, ведущего, выделения.
        if !newcomers.isEmpty, let state { send(state.snapshot, to: newcomers) }
        if !wasLeader, isLeader { sendPlace() }
        followLeader()
        refreshMarks()
    }

    private func sessionEnded() {
        guard session != nil else { return }
        cleanUp()
    }

    private func cleanUp() {
        for task in sessionTasks { task.cancel() }
        sessionTasks = []
        placeTask?.cancel()
        followTask?.cancel()
        claimTask?.cancel()
        if let reader { unbind(reader) }
        session = nil
        messenger = nil
        journal = nil
        state = nil
        book = nil
        match = .missing
        activeIDs = []
        phase = .idle
        followsLeader = true
        followReady = false
        isAwaitingFile = false
        hasSentFile = false
        handledAttachments = []
    }
}
