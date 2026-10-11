import MBookDomain
import MBookLibrary
import MBookReader
import SwiftUI

/// Пункты меню читалки «Читать вместе» (ADR-100): начать или пригласить, а в сессии —
/// следовать, к ведущему, вести, «я здесь», выйти. Одинаковые на iOS и Mac.
public struct ReadTogetherMenu: View {
    let center: ReadTogetherCenter
    let model: ReaderViewModel

    public init(center: ReadTogetherCenter, model: ReaderViewModel) {
        self.center = center
        self.model = model
    }

    public var body: some View {
        if center.isActive(for: model) {
            sessionItems
        } else if ReadTogetherFilePolicy.isReadTogether(model.record.format) {
            Button {
                Task { await center.start(with: model.record) }
            } label: {
                Label("Читать вместе (SharePlay)", systemImage: "shareplay")
            }
            ShareLink(item: ReadTogetherInvite(book: ReadTogetherBook(record: model.record)),
                      preview: SharePreview(String(localized: "Читать вместе: «\(model.title)»"))) {
                Label("Пригласить читать вместе…", systemImage: "person.2.wave.2")
            }
        }
    }

    @ViewBuilder
    private var sessionItems: some View {
        Section(center.statusLine) {
            if !center.isLeader {
                Toggle("Следовать за ведущим", isOn: Binding(
                    get: { center.followsLeader }, set: { center.followsLeader = $0 }
                ))
                if !center.followsLeader || center.leaderIsElsewhere {
                    Button { center.goToLeader() } label: {
                        Label("К ведущему", systemImage: "arrow.uturn.forward")
                    }
                }
                Button { center.takeLead() } label: {
                    Label("Вести мне", systemImage: "hand.raised")
                }
            } else if !center.others.isEmpty {
                Menu {
                    ForEach(center.others, id: \.id) { other in
                        Button(center.name(of: other.id)) { center.passLead(to: other.id) }
                            .disabled(other.participant.availability == .missing)
                    }
                } label: {
                    Label("Передать ведущего", systemImage: "arrow.left.arrow.right")
                }
            }
            Toggle("«Я здесь» тапом по фразе", isOn: Binding(
                get: { model.together.isPointing }, set: { center.setPointing($0) }
            ))
            if model.together.marks.contains(where: { $0.kind == .shared && !$0.isMine && $0.spineIndex == model.position.spineIndex }) {
                Button {
                    let saved = center.saveAllShared()
                    center.notice = String(localized: "Сохранено цитат: \(saved)")
                } label: {
                    Label("Сохранить себе общие выделения главы", systemImage: "square.and.arrow.down")
                }
            }
        }
        if !center.others.isEmpty {
            Section("Участники") {
                ForEach(center.others, id: \.id) { other in
                    Label(participantLine(other.id, other.participant),
                          systemImage: other.id == center.leaderID ? "star.fill" : "person")
                }
            }
        }
        Button(role: .destructive) { center.leave() } label: {
            Label("Выйти из «Читать вместе»", systemImage: "xmark.circle")
        }
    }

    private func participantLine(_ id: UUID, _ participant: ReadTogetherParticipant) -> String {
        let name = center.name(of: id)
        switch participant.availability {
        case .same: return name
        case .similar: return String(localized: "\(name) · другая редакция")
        case .missing: return String(localized: "\(name) · нет книги")
        }
    }
}

/// Плашка сессии в читалке: кто ведёт и меню сессии; ведомый, ушедший читать сам, —
/// «К ведущему» одной кнопкой.
public struct ReadTogetherCapsule: View {
    let center: ReadTogetherCenter
    let model: ReaderViewModel

    public init(center: ReadTogetherCenter, model: ReaderViewModel) {
        self.center = center
        self.model = model
    }

    public var body: some View {
        HStack(spacing: 12) {
            Menu {
                ReadTogetherMenu(center: center, model: model)
            } label: {
                Label(center.statusLine, systemImage: "shareplay")
                    .lineLimit(1)
            }
            .fixedSize()
            if !center.isLeader, center.leaderIsElsewhere {
                Button { center.goToLeader() } label: {
                    if let progression = center.leaderProgression {
                        Text("К ведущему · \(progression.formatted(.percent.precision(.fractionLength(0))))")
                    } else {
                        Text("К ведущему")
                    }
                }
            }
            if model.together.isPointing {
                Image(systemName: "hand.point.up.left")
                    .accessibilityLabel("Тап по фразе отмечает её у всех")
            }
        }
    }
}

/// Вопросы сессии: нет книги, просят файл, сообщения. Показывает открытая читалка, а
/// без неё — полка: лист нельзя показать из-под полноэкранной читалки.
public struct ReadTogetherPrompts: ViewModifier {
    public enum Place: Sendable { case library, reader }

    let center: ReadTogetherCenter?
    let place: Place

    public init(center: ReadTogetherCenter?, place: Place) {
        self.center = center
        self.place = place
    }

    private var presents: Bool {
        guard let center else { return false }
        return (place == .reader) == center.hasReader
    }

    public func body(content: Content) -> some View {
        content
            .alert(
                "Читать вместе",
                isPresented: Binding(
                    get: { presents && center?.notice != nil },
                    set: { if !$0 { center?.notice = nil } }
                ),
                actions: { Button("OK") { center?.notice = nil } },
                message: { Text(center?.notice ?? "") }
            )
            .alert(
                "Просят файл книги",
                isPresented: Binding(
                    get: { presents && center?.notice == nil && !(center?.fileRequests.isEmpty ?? true) && center?.match.availability == .same },
                    // Закрыли любой кнопкой — просьба разобрана: «Отправить» отдаёт файл сам.
                    set: { if !$0 { center?.declineFileRequests() } }
                ),
                actions: {
                    Button("Отправить") { Task { await center?.sendFile() } }
                    Button("Не отправлять", role: .cancel) { center?.declineFileRequests() }
                },
                message: { Text(fileRequestMessage) }
            )
            .sheet(isPresented: Binding(
                get: { presents && center?.phase == .needsBook },
                set: { _ in }
            )) {
                if let center { ReadTogetherNeedsBookView(center: center) }
            }
    }

    private var fileRequestMessage: String {
        guard let center else { return "" }
        let names = center.fileRequests.map(center.name(of:)).joined(separator: ", ")
        return String(localized: "\(names): у них нет этой книги. Отправить файл через SharePlay? Его получат участники, у которых книги нет.")
    }
}

/// Лист «У вас нет этой книги»: попросить файл у участников или выйти.
struct ReadTogetherNeedsBookView: View {
    let center: ReadTogetherCenter

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                Image(systemName: "book.closed")
                    .font(.system(size: 44))
                    .foregroundStyle(.secondary)
                Text("Нужна та же книга")
                    .font(.title3.weight(.semibold))
                if let book = center.book {
                    Text(bookLine(book))
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.secondary)
                }
                Text("Её нет на вашей полке — ни этим файлом, ни под этим названием. Участник может отправить файл через SharePlay, если книга в открытом формате и не больше 30 МБ; иначе — через «Поделиться книгой с заметками», AirDrop или Почту. Как только книга появится на полке, вы присоединитесь.")
                    .font(.callout)
                    .multilineTextAlignment(.center)
                if center.isAwaitingFile {
                    ProgressView("Ждём файл…")
                } else {
                    Button("Попросить файл") { center.requestFile() }
                        .buttonStyle(.borderedProminent)
                }
            }
            .padding(24)
            .frame(maxWidth: 460)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Выйти") { center.leave() }
                }
            }
        }
        .interactiveDismissDisabled()
        .task(id: center.phase) {
            // Книгу добавили сами (из «Файлов», по Wi-Fi) — проверить полку ещё раз.
            await center.recheckLibrary()
        }
    }

    private func bookLine(_ book: ReadTogetherBook) -> String {
        book.authors.isEmpty ? "«\(book.title)»" : "«\(book.title)» — \(book.authors.joined(separator: ", "))"
    }
}
